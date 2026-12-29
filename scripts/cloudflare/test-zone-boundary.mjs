// In-memory PostgreSQL test: no connection to the project's live database.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { PGlite } from "@electric-sql/pglite";

const dummy = "postgresql://local:local@127.0.0.1:5432/postgres";
const schema = execFileSync(process.execPath, ["node_modules/prisma/build/index.js", "migrate", "diff", "--from-empty", "--to-schema", "prisma/schema.prisma", "--script"], {
  encoding: "utf8", env: { ...process.env, DIRECT_URL: dummy, DATABASE_URL: dummy },
});
const db = await PGlite.create();
const rpc = "SELECT public.resident_create_zone($1) AS result";
const ids = Object.fromEntries(["manager", "viewer", "inactive", "reset", "noRole", "inactiveRole", "permission"].map((key) => [key, randomUUID()]));
const auth = Object.fromEntries(["manager", "viewer", "inactive", "reset", "noRole", "inactiveRole", "unknown"].map((key) => [key, randomUUID()]));
let passed = 0;
function proof(name) { passed++; console.log(`PASS ${name}`); }

try {
  await db.exec(schema);
  // Mock Supabase's auth helpers with the same request-scoped claim mechanism.
  // Only local fixtures simulate claims; never mint/modify real user tokens.
  await db.exec(`CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
    CREATE SCHEMA auth;
    CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(auth.jwt()->>'sub','')::uuid $$;
    GRANT USAGE ON SCHEMA auth TO authenticated;
    ALTER TABLE public.employees ENABLE ROW LEVEL SECURITY;`);
  await db.exec(readFileSync(new URL("zone-create-boundary.sql", import.meta.url), "utf8"));
  // Hosted Supabase doesn't let postgres grant auth schema access to this role.
  await db.exec("REVOKE USAGE ON SCHEMA auth FROM resident_zone_executor;");
  await db.exec(readFileSync(new URL("zone-create-claims-compat.sql", import.meta.url), "utf8"));
  await db.exec(readFileSync(new URL("zone-update-boundary.sql", import.meta.url), "utf8"));
  await db.exec(readFileSync(new URL("booking-lifecycle-boundary.sql", import.meta.url), "utf8"));
  assert.equal((await db.query("SELECT has_schema_privilege('resident_zone_executor','auth','USAGE') AS allowed")).rows[0].allowed, false);
  proof("executor remains unable to access auth schema");
  await db.query("INSERT INTO public.roles(id,code,display_name,is_active,updated_at) VALUES ($1,'MANAGER_TEST','Manager test',true,now()),($2,'VIEWER_TEST','Viewer test',true,now()),($3,'INACTIVE_TEST','Inactive test',false,now())", [ids.manager, ids.viewer, ids.inactiveRole]);
  await db.query("INSERT INTO public.permissions(id,code,updated_at) VALUES ($1,'settings.manage',now())", [ids.permission]);
  await db.query("INSERT INTO public.role_permissions(role_id,permission_id) VALUES ($1,$3),($2,$3)", [ids.manager, ids.inactiveRole, ids.permission]);
  for (const [key, roleId, active, reset] of [
    ["manager", ids.manager, true, false], ["viewer", ids.viewer, true, false],
    ["inactive", ids.manager, false, false], ["reset", ids.manager, true, true],
    ["noRole", null, true, false], ["inactiveRole", ids.inactiveRole, true, false],
  ]) {
    await db.query(`INSERT INTO public.employees (id,auth_user_id,name,role_id,is_active,must_reset_password,session_epoch,updated_at)
      VALUES ($1,$2,$3,$4,$5,$6,5,now())`, [randomUUID(), auth[key], key, roleId, active, reset]);
  }

  async function asRole(role, claims, callback) {
    await db.exec(`SET ROLE ${role}`); // only literal local test roles below
    try {
      await db.query("SELECT set_config('request.jwt.claims',$1,false)", [JSON.stringify(claims)]);
      return await callback();
    } finally { await db.exec("RESET ROLE"); }
  }
  const claims = (sub, epoch = 5) => ({ sub, role: "authenticated", app_metadata: { session_epoch: epoch }, is_anonymous: false });
  async function deny(label, role, jwt, sql = rpc, args = ["Denied zone"], code = "42501") {
    await assert.rejects(asRole(role, jwt, () => db.query(sql, args)), { code });
    proof(label);
  }

  await deny("anonymous RPC denied", "anon", {});
  await deny("unmapped user denied", "authenticated", claims(auth.unknown));
  await deny("viewer denied", "authenticated", claims(auth.viewer));
  await deny("inactive employee denied", "authenticated", claims(auth.inactive));
  await deny("password reset required denied", "authenticated", claims(auth.reset));
  await deny("no role denied", "authenticated", claims(auth.noRole));
  await deny("inactive role denied", "authenticated", claims(auth.inactiveRole));
  await deny("stale epoch denied", "authenticated", claims(auth.manager, 4));
  await deny("invalid epoch denied", "authenticated", claims(auth.manager, "garbage"));
  await deny("untrusted user_metadata cannot confer permission", "authenticated", { ...claims(auth.viewer), user_metadata: { role: "ADMIN", permissions: ["settings.manage"] } });
  await deny("anonymous authenticated user denied", "authenticated", { ...claims(auth.manager), is_anonymous: true });
  await deny("direct table INSERT denied", "authenticated", claims(auth.manager), "INSERT INTO public.zones(id,name,updated_at) VALUES (gen_random_uuid(),$1,now())");
  await deny("executor UPDATE denied", "resident_zone_executor", claims(auth.manager), "UPDATE public.zones SET name=$1", ["No"]);
  await deny("executor DELETE denied", "resident_zone_executor", claims(auth.manager), "DELETE FROM public.zones", []);
  await deny("executor employee UPDATE denied", "resident_zone_executor", claims(auth.manager), "UPDATE public.employees SET is_active=false", []);
  await deny("empty name denied", "authenticated", claims(auth.manager), rpc, ["   "], "22023");

  const inserted = await asRole("authenticated", claims(auth.manager), () => db.query(rpc, ["  Synthetic zone  "]));
  const record = inserted.rows[0].result;
  assert.deepEqual(record, { id: record.id, name: "Synthetic zone", isActive: true, roomCount: 0 });
  proof("authorized create returns existing API contract");
  await deny("duplicate name denied", "authenticated", claims(auth.manager), rpc, ["Synthetic zone"], "23505");
  const zones = await db.query("SELECT id,name,is_active FROM public.zones");
  assert.deepEqual(zones.rows, [{ id: record.id, name: record.name, is_active: true }]);
  const audit = await db.query("SELECT actor_auth_user_id,action,entity_id,metadata FROM public.audit_logs");
  assert.deepEqual(audit.rows, [{ actor_auth_user_id: auth.manager, action: "ZONE_CREATED", entity_id: record.id, metadata: { name: record.name, isActive: true } }]);
  proof("denied requests did not change tables; exact actor audit committed");

  // Test transaction atomicity if the audit write fails. The zone must not survive.
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_audit_failure CHECK (action <> 'ZONE_CREATED') NOT VALID;");
  await deny("audit failure rolls back zone", "authenticated", claims(auth.manager), rpc, ["Must not persist"], "23514");
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.zones")).rows[0].count, 1);
  proof("zone count unchanged after audit failure");
  const updateRpc = "SELECT public.resident_update_zone($1,$2,$3) AS result";
  const args = [record.id,"Renamed zone",false];
  await deny("anonymous update denied", "anon", {}, updateRpc, args);
  await deny("viewer update denied", "authenticated", claims(auth.viewer), updateRpc, args);
  await deny("stale update session denied", "authenticated", claims(auth.manager,4), updateRpc, args);
  await deny("disabled user update denied", "authenticated", claims(auth.inactive), updateRpc, args);
  await deny("reset user update denied", "authenticated", claims(auth.reset), updateRpc, args);
  await deny("direct authenticated zone UPDATE denied", "authenticated", claims(auth.manager), "UPDATE public.zones SET name=$1", ["No"]);
  await deny("update executor cannot insert zone", "resident_zone_update_executor", claims(auth.manager), "INSERT INTO public.zones(id,name,updated_at) VALUES(gen_random_uuid(),$1,now())", ["No"]);
  await deny("update executor cannot delete zone", "resident_zone_update_executor", claims(auth.manager), "DELETE FROM public.zones", []);
  await deny("update executor cannot write room", "resident_zone_update_executor", claims(auth.manager), "UPDATE public.rooms SET status='CLEANING'", []);
  await deny("unknown zone rejected", "authenticated", claims(auth.manager), updateRpc, [randomUUID(),"No",null], "P0002");
  await deny("empty update rejected", "authenticated", claims(auth.manager), updateRpc, [record.id,null,null], "22023");
  await deny("blank update name rejected", "authenticated", claims(auth.manager), updateRpc, [record.id,"  ",null], "22023");
  const type = randomUUID(), room = randomUUID();
  await db.query("INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES($1,'Fixture type',500,now())",[type]);
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,'FIXTURE-1',$2,$3,now())",[room,record.id,type]);
  const updated = (await asRole("authenticated", claims(auth.manager), () => db.query(updateRpc,args))).rows[0].result;
  assert.deepEqual(updated,{ id:record.id,name:"Renamed zone",isActive:false,roomCount:1 });
  const logs = (await db.query("SELECT action,actor_auth_user_id,metadata FROM public.audit_logs WHERE entity_id=$1 AND action IN ('ZONE_UPDATED','ZONE_DEACTIVATE_WITH_ROOMS') ORDER BY action",[record.id])).rows;
  assert.deepEqual(logs,[
    { action:"ZONE_DEACTIVATE_WITH_ROOMS",actor_auth_user_id:auth.manager,metadata:{name:"Synthetic zone",roomCount:1}},
    { action:"ZONE_UPDATED",actor_auth_user_id:auth.manager,metadata:{name:"Renamed zone",isActive:false,roomCount:1}},
  ]);
  proof("update preserves room count and both exact audit events");
  const reactivated = (await asRole("authenticated",claims(auth.manager),()=>db.query(updateRpc,[record.id,null,true]))).rows[0].result;
  assert.deepEqual(reactivated,{...updated,isActive:true});
  proof("partial update preserves name");
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_update_audit_failure CHECK (action <> 'ZONE_UPDATED') NOT VALID;");
  await deny("failed update audit rolls back zone", "authenticated", claims(auth.manager), updateRpc, [record.id,"Must not persist",false], "23514");
  assert.deepEqual((await db.query("SELECT id,name,is_active FROM public.zones WHERE id=$1",[record.id])).rows,[{id:record.id,name:"Renamed zone",is_active:true}]);
  proof("zone unchanged after update audit failure");
  // Booking lifecycle fixtures and privilege isolation (no real data).
  const lifecyclePermission = randomUUID();
  await db.query("INSERT INTO public.permissions(id,code,updated_at) VALUES($1,'booking.lifecycle',now())",[lifecyclePermission]);
  await db.query("INSERT INTO public.role_permissions(role_id,permission_id) VALUES($1,$2)",[ids.manager,lifecyclePermission]);
  const bookingRpc="SELECT public.resident_change_booking_status($1,$2) AS result";
  const guest = randomUUID();
  await db.query("INSERT INTO public.guests(id,first_name,last_name,updated_at) VALUES($1,'Fixture','Guest',now())",[guest]);
  async function bookingFixture(status,number){
    const booking=randomUUID(), fixtureRoom=randomUUID(), link=randomUUID();
    await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,$2,$3,$4,now())",[fixtureRoom,number,record.id,type]);
    await db.query("INSERT INTO public.bookings(id,reference,status,check_in,check_out,guest_id,updated_at) VALUES($1,$2,$3,'2099-01-01','2099-01-02',$4,now())",[booking,number,status,guest]);
    await db.query("INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES($1,$2,$3,500)",[link,booking,fixtureRoom]);
    return {booking,room:fixtureRoom,link};
  }
  const b=await bookingFixture("PENDING","FIXTURE-BOOKING-1");
  const cancelledBooking=await bookingFixture("CONFIRMED","FIXTURE-BOOKING-2");
  await deny("anonymous booking lifecycle denied","anon",{},bookingRpc,[b.booking,"CHECKED_IN"]);
  await deny("missing lifecycle permission denied","authenticated",claims(auth.viewer),bookingRpc,[b.booking,"CHECKED_IN"]);
  await deny("stale booking lifecycle denied","authenticated",claims(auth.manager,4),bookingRpc,[b.booking,"CHECKED_IN"]);
  await deny("direct booking UPDATE denied","authenticated",claims(auth.manager),"UPDATE public.bookings SET status='CANCELLED'",[]);
  await deny("booking executor cannot change prices","resident_booking_lifecycle_executor",claims(auth.manager),"UPDATE public.bookings SET price_per_person=0",[]);
  await deny("booking executor cannot write payment","resident_booking_lifecycle_executor",claims(auth.manager),"UPDATE public.payments SET amount=0",[]);
  await deny("booking executor cannot delete booking","resident_booking_lifecycle_executor",claims(auth.manager),"DELETE FROM public.bookings",[]);
  await deny("booking executor cannot update employee","resident_booking_lifecycle_executor",claims(auth.manager),"UPDATE public.employees SET is_active=false",[]);
  await deny("missing booking rejected","authenticated",claims(auth.manager),bookingRpc,[randomUUID(),"CHECKED_IN"],"P0002");
  await deny("pending checkout rejected","authenticated",claims(auth.manager),bookingRpc,[b.booking,"CHECKED_OUT"],"22023");
  await deny("skip-confirm rule preserved","authenticated",claims(auth.manager),bookingRpc,[b.booking,"CONFIRMED"],"22023");
  async function transition(id,status){return (await asRole("authenticated",claims(auth.manager),()=>db.query(bookingRpc,[id,status]))).rows[0].result;}
  assert.deepEqual(await transition(b.booking,"CHECKED_IN"),{id:b.booking,status:"CHECKED_IN",cancelledUnfinishedOrders:0});
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[b.room])).rows[0].status,"OCCUPIED");
  proof("check-in changes associated room occupancy");
  await deny("duplicate check-in rejected","authenticated",claims(auth.manager),bookingRpc,[b.booking,"CHECKED_IN"],"22023");
  for(const status of ["PENDING","PREPARING","READY","DELIVERED","CANCELLED"]){await db.query("INSERT INTO public.orders(id,number,status,booking_id,updated_at) VALUES($1,$2,$3,$4,now())",[randomUUID(),`FIXTURE-${status}`,status,b.booking]);}
  await db.query("INSERT INTO public.room_inspections(id,booking_room_id,status,updated_at) VALUES($1,$2,'IN_PROGRESS',now())",[randomUUID(),b.link]);
  const room2=randomUUID(),link2=randomUUID();
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,'FIXTURE-EXTRA-ROOM',$2,$3,now())",[room2,record.id,type]);
  await db.query("INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES($1,$2,$3,500)",[link2,b.booking,room2]);
  assert.deepEqual(await transition(b.booking,"CHECKED_OUT"),{id:b.booking,status:"CHECKED_OUT",cancelledUnfinishedOrders:3});
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.rooms WHERE id IN ($1,$2) AND status='CLEANING'",[b.room,room2])).rows[0].count,2);
  assert.deepEqual((await db.query("SELECT status FROM public.room_inspections WHERE booking_room_id=$1",[b.link])).rows,[{status:"IN_PROGRESS"}]);
  assert.deepEqual((await db.query("SELECT status FROM public.room_inspections WHERE booking_room_id=$1",[link2])).rows,[{status:"PENDING"}]);
  assert.deepEqual((await db.query("SELECT status,count(*)::int AS count FROM public.orders WHERE booking_id=$1 GROUP BY status ORDER BY status",[b.booking])).rows,[{status:"DELIVERED",count:1},{status:"CANCELLED",count:4}]);
  proof("checkout preserves existing inspection, creates missing inspection, cancels only unfinished kitchen orders");
  await deny("closed booking cannot check in again","authenticated",claims(auth.manager),bookingRpc,[b.booking,"CHECKED_IN"],"22023");
  assert.deepEqual(await transition(cancelledBooking.booking,"CANCELLED"),{id:cancelledBooking.booking,status:"CANCELLED",cancelledUnfinishedOrders:0});
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[cancelledBooking.room])).rows[0].status,"AVAILABLE");
  proof("cancellation follows existing room release rule");
  const lifecycleAudits=(await db.query("SELECT actor_auth_user_id,metadata FROM public.audit_logs WHERE entity_id=$1 AND action='BOOKING_STATUS_CHANGED' ORDER BY metadata->>'status'",[b.booking])).rows;
  assert.deepEqual(lifecycleAudits,[
    {actor_auth_user_id:auth.manager,metadata:{bookingId:b.booking,previousStatus:"PENDING",status:"CHECKED_IN",cancelledUnfinishedOrders:0}},
    {actor_auth_user_id:auth.manager,metadata:{bookingId:b.booking,previousStatus:"CHECKED_IN",status:"CHECKED_OUT",cancelledUnfinishedOrders:3}},
  ]);
  proof("booking audit identifies original status, exact actor and cancelled order count");
  const failedBooking=await bookingFixture("PENDING","FIXTURE-BOOKING-3");
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_booking_audit_failure CHECK (action <> 'BOOKING_STATUS_CHANGED') NOT VALID;");
  await deny("booking audit failure rolls back all changes","authenticated",claims(auth.manager),bookingRpc,[failedBooking.booking,"CHECKED_IN"],"23514");
  assert.equal((await db.query("SELECT status FROM public.bookings WHERE id=$1",[failedBooking.booking])).rows[0].status,"PENDING");
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[failedBooking.room])).rows[0].status,"AVAILABLE");
  proof("failed lifecycle transaction preserves booking and room state");
  console.log(`${passed} checks passed against isolated PostgreSQL-compatible database`);
} finally { await db.close(); }
