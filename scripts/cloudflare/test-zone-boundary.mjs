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
  await db.exec(readFileSync(new URL("booking-resource-boundary.sql", import.meta.url), "utf8"));
  await db.exec(readFileSync(new URL("booking-resource-replace-boundary.sql", import.meta.url), "utf8"));
  await db.exec(readFileSync(new URL("booking-create-boundary.sql", import.meta.url), "utf8"));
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
  // Add-only resource operation: preserve rate snapshots, exclusive checkout,
  // both resource locks, group extra pricing, and atomic audit/inspection writes.
  const resourcePermission=randomUUID();
  await db.query("INSERT INTO public.permissions(id,code,updated_at) VALUES($1,'resource.manage',now())",[resourcePermission]);
  await db.query("INSERT INTO public.role_permissions(role_id,permission_id) VALUES($1,$2)",[ids.manager,resourcePermission]);
  const resourceBooking=await bookingFixture("CHECKED_IN","FIXTURE-BOOKING-RESOURCE");
  await db.query("UPDATE public.bookings SET check_out='2099-01-04' WHERE id=$1",[resourceBooking.booking]);
  const addRoom=randomUUID(),addRaft=randomUUID(),blockedRoom=randomUUID(),blockedRaft=randomUUID(),conflictRoom=randomUUID(),conflictRaft=randomUUID();
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES($1,'FIXTURE-ROOM-ADD',$4,$5,'CLEANING',now()),($2,'FIXTURE-ROOM-MAINT',$4,$5,'MAINTENANCE',now()),($3,'FIXTURE-ROOM-CONFLICT',$4,$5,'AVAILABLE',now())",[addRoom,blockedRoom,conflictRoom,record.id,type]);
  await db.query("INSERT INTO public.rafts(id,number,name,base_price,status,updated_at) VALUES($1,'FIXTURE-RAFT-ADD','Fixture add',250.25,'AVAILABLE',now()),($2,'FIXTURE-RAFT-MAINT','Fixture blocked',250,'MAINTENANCE',now()),($3,'FIXTURE-RAFT-CONFLICT','Fixture conflict',250,'AVAILABLE',now())",[addRaft,blockedRaft,conflictRaft]);
  const conflictBooking=await bookingFixture("CONFIRMED","FIXTURE-RESOURCE-CONFLICT");
  await db.query("INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(gen_random_uuid(),$1,$2,500)",[conflictBooking.booking,conflictRoom]);
  await db.query("INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate) VALUES(gen_random_uuid(),$1,$2,250)",[conflictBooking.booking,conflictRaft]);
  const resourceRpc="SELECT public.resident_add_booking_resources($1,$2,$3) AS result";
  const resourceArgs=[resourceBooking.booking,[addRoom],[addRaft]];
  await deny("anonymous resource addition denied","anon",{},resourceRpc,resourceArgs);
  await deny("resource permission required","authenticated",claims(auth.viewer),resourceRpc,resourceArgs);
  await deny("stale resource session denied","authenticated",claims(auth.manager,4),resourceRpc,resourceArgs);
  await deny("direct booking room insert denied","authenticated",claims(auth.manager),"INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(gen_random_uuid(),$1,$2,0)",[resourceBooking.booking,addRoom]);
  await deny("resource executor cannot change booking status","resident_booking_resource_executor",claims(auth.manager),"UPDATE public.bookings SET status='CANCELLED'",[]);
  await deny("resource executor cannot delete booking association","resident_booking_resource_executor",claims(auth.manager),"DELETE FROM public.booking_rooms",[]);
  await deny("resource executor cannot update existing charge","resident_booking_resource_executor",claims(auth.manager),"UPDATE public.charges SET amount=0",[]);
  await deny("resource executor cannot change payment","resident_booking_resource_executor",claims(auth.manager),"UPDATE public.payments SET amount=0",[]);
  await deny("unknown booking rejected","authenticated",claims(auth.manager),resourceRpc,[randomUUID(),[addRoom],[]],"P0002");
  await deny("empty resource selection rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[],[]],"22023");
  await deny("duplicate room request rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[addRoom,addRoom],[]],"22023");
  await deny("already linked room rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[resourceBooking.room],[]],"22023");
  await deny("closed booking rejects addition","authenticated",claims(auth.manager),resourceRpc,[b.booking,[addRoom],[]],"22023");
  await deny("maintenance room rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[blockedRoom],[]],"22023");
  await deny("maintenance raft rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[],[blockedRaft]],"22023");
  await deny("overlapping room rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[conflictRoom],[]],"22023");
  await deny("overlapping raft rejected","authenticated",claims(auth.manager),resourceRpc,[resourceBooking.booking,[addRoom],[conflictRaft]],"22023");
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.charges WHERE booking_id=$1",[resourceBooking.booking])).rows[0].count,0);
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.booking_rooms WHERE booking_id=$1",[resourceBooking.booking])).rows[0].count,1);
  proof("failed two-resource request left no partial changes");
  const added=(await asRole("authenticated",claims(auth.manager),()=>db.query(resourceRpc,resourceArgs))).rows[0].result;
  assert.deepEqual(added,{roomCount:1,raftCount:1,nights:3});
  const actualCharges=(await db.query("SELECT type,amount::text,description FROM public.charges WHERE booking_id=$1 ORDER BY type",[resourceBooking.booking])).rows;
  assert.deepEqual(actualCharges,[{type:"ROOM",amount:"1500.00",description:"เพิ่มห้องพัก 1 ห้อง · 3 คืน"},{type:"RAFT",amount:"750.75",description:"เพิ่มแพ 1 หลัง · 3 คืน"}]);
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[addRoom])).rows[0].status,"OCCUPIED");
  assert.deepEqual((await db.query("SELECT br.rate::text,br.is_extra,ri.status FROM public.booking_rooms br JOIN public.room_inspections ri ON ri.booking_room_id=br.id WHERE br.booking_id=$1 AND br.room_id=$2",[resourceBooking.booking,addRoom])).rows,[{rate:"500.00",is_extra:true,status:"PENDING"}]);
  assert.deepEqual((await db.query("SELECT rate::text,is_extra FROM public.booking_rafts WHERE booking_id=$1 AND raft_id=$2",[resourceBooking.booking,addRaft])).rows,[{rate:"250.25",is_extra:true}]);
  assert.deepEqual((await db.query("SELECT actor_auth_user_id,metadata FROM public.audit_logs WHERE entity_id=$1 AND action='BOOKING_RESOURCES_ADDED'",[resourceBooking.booking])).rows,[{actor_auth_user_id:auth.manager,metadata:added}]);
  proof("checked-in room and raft added with exact decimal rates, charge, inspection and actor audit");
  await deny("repeat add does not charge twice","authenticated",claims(auth.manager),resourceRpc,resourceArgs,"22023");
  const nextBooking=await bookingFixture("PENDING","FIXTURE-RESOURCE-NEXT-DAY");
  await db.query("UPDATE public.bookings SET check_in='2099-01-04',check_out='2099-01-05' WHERE id=$1",[nextBooking.booking]);
  assert.deepEqual((await asRole("authenticated",claims(auth.manager),()=>db.query(resourceRpc,[nextBooking.booking,[addRoom],[addRaft]]))).rows[0].result,{roomCount:1,raftCount:1,nights:1});
  proof("exclusive checkout allows next-day booking without altering current occupancy");
  const failedResource=await bookingFixture("PENDING","FIXTURE-RESOURCE-FAILED");
  const failRoom=randomUUID();
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,'FIXTURE-ROOM-FAIL',$2,$3,now())",[failRoom,record.id,type]);
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_resource_audit_failure CHECK (action <> 'BOOKING_RESOURCES_ADDED') NOT VALID;");
  await deny("resource audit failure rolls back links and charge","authenticated",claims(auth.manager),resourceRpc,[failedResource.booking,[failRoom],[]],"23514");
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.booking_rooms WHERE booking_id=$1",[failedResource.booking])).rows[0].count,1);
  assert.equal((await db.query("SELECT count(*)::int AS count FROM public.charges WHERE booking_id=$1",[failedResource.booking])).rows[0].count,0);
  proof("no partial link or charge remains after audit failure");
  const replaceRpc="SELECT public.resident_replace_booking_resources($1,$2,$3) AS result";
  const payload=(booking,rooms,rafts=[])=>[booking,JSON.stringify(rooms),JSON.stringify(rafts)];
  const choice=(id,isExtra=true)=>({id,isExtra});
  const edit=(booking,rooms,rafts=[])=>asRole("authenticated",claims(auth.manager),()=>db.query(replaceRpc,payload(booking,rooms,rafts)));
  const argsReplace=payload(resourceBooking.booking,[choice(resourceBooking.room),choice(addRoom)],[choice(addRaft)]);
  await deny("anonymous replacement denied","anon",{},replaceRpc,argsReplace);
  await deny("unauthorized replacement denied","authenticated",claims(auth.viewer),replaceRpc,argsReplace);
  await deny("stale replacement denied","authenticated",claims(auth.manager,4),replaceRpc,argsReplace);
  await deny("direct assignment deletion denied","authenticated",claims(auth.manager),"DELETE FROM public.booking_rooms WHERE booking_id=$1",[resourceBooking.booking]);
  await deny("replace executor cannot delete booking","resident_resource_replace_executor",claims(auth.manager),"DELETE FROM public.bookings WHERE id=$1",[resourceBooking.booking]);
  await deny("replace executor cannot delete rooms","resident_resource_replace_executor",claims(auth.manager),"DELETE FROM public.rooms WHERE id=$1",[addRoom]);
  await deny("replace executor cannot delete charges","resident_resource_replace_executor",claims(auth.manager),"DELETE FROM public.charges WHERE booking_id=$1",[resourceBooking.booking]);
  await deny("replace executor cannot edit charge","resident_resource_replace_executor",claims(auth.manager),"UPDATE public.charges SET amount=0",[]);
  await deny("replace executor cannot edit payments","resident_resource_replace_executor",claims(auth.manager),"UPDATE public.payments SET amount=0",[]);
  await deny("replace executor cannot edit inspection status","resident_resource_replace_executor",claims(auth.manager),"UPDATE public.room_inspections SET status='COMPLETED'",[]);
  await deny("empty replacement rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[]),"22023");
  await deny("duplicate resource rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(addRoom),choice(addRoom)]),"22023");
  await deny("invalid extra flag rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[{id:addRoom,isExtra:"true"}]),"22023");
  await deny("closed booking replacement rejected","authenticated",claims(auth.manager),replaceRpc,payload(b.booking,[choice(addRoom)]),"22023");
  await deny("maintenance resource replacement rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(blockedRoom)]),"22023");
  await deny("overlap replacement rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(conflictRoom)]),"22023");
  await deny("unknown resource replacement rejected","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(randomUUID())]),"22023");
  assert.deepEqual((await edit(resourceBooking.booking,[choice(resourceBooking.room),choice(addRoom)],[choice(addRaft)])).rows[0].result,{removedRooms:0,addedRooms:0,removedRafts:0,addedRafts:0,pricingFlagChanges:0});
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.charges WHERE booking_id=$1",[resourceBooking.booking])).rows[0].n,2);
  proof("solo retained room with false extra flag does not bill twice");
  const replacementRoom=randomUUID(),replacementRaft=randomUUID(),replacementType=randomUUID();
  await db.query("INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES($1,'Fixture replacement',800.50,now())",[replacementType]);
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,'FIXTURE-ROOM-REPLACE',$2,$3,now())",[replacementRoom,record.id,replacementType]);
  await db.query("INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES($1,'FIXTURE-RAFT-REPLACE','Fixture replacement',400.50,now())",[replacementRaft]);
  const changed=(await edit(resourceBooking.booking,[choice(resourceBooking.room),choice(replacementRoom)],[choice(replacementRaft)])).rows[0].result;
  assert.deepEqual(changed,{removedRooms:1,addedRooms:1,removedRafts:1,addedRafts:1,pricingFlagChanges:0});
  const changes=(await db.query("SELECT type,amount::text FROM public.charges WHERE booking_id=$1 ORDER BY charges.amount",[resourceBooking.booking])).rows;
  assert.deepEqual(changes,[{type:"ROOM",amount:"-1500.00"},{type:"RAFT",amount:"-750.75"},{type:"RAFT",amount:"750.75"},{type:"RAFT",amount:"1201.50"},{type:"ROOM",amount:"1500.00"},{type:"ROOM",amount:"2401.50"}]);
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[addRoom])).rows[0].status,"AVAILABLE");
  assert.equal((await db.query("SELECT status FROM public.rooms WHERE id=$1",[replacementRoom])).rows[0].status,"OCCUPIED");
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id WHERE br.booking_id=$1 AND br.room_id=$2 AND ri.status='PENDING'",[resourceBooking.booking,replacementRoom])).rows[0].n,1);
  proof("checked-in swap uses saved rate minus old price plus current rate; occupancy and empty inspections follow room");
  const savedAudit=(await db.query("SELECT actor_auth_user_id,metadata FROM public.audit_logs WHERE entity_id=$1 AND action='BOOKING_RESOURCES_UPDATED' AND metadata->>'addedRooms'='1'",[resourceBooking.booking])).rows;
  assert.deepEqual(savedAudit,[{actor_auth_user_id:auth.manager,metadata:changed}]);
  proof("replacement audits exact actor and counts");
  assert.deepEqual((await edit(resourceBooking.booking,[choice(resourceBooking.room),choice(replacementRoom)],[choice(replacementRaft)])).rows[0].result,{removedRooms:0,addedRooms:0,removedRafts:0,addedRafts:0,pricingFlagChanges:0});
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.charges WHERE booking_id=$1",[resourceBooking.booking])).rows[0].n,6);
  proof("repeat replacement does not create charges");
  const ri=(await db.query("SELECT ri.id FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id WHERE br.booking_id=$1 AND br.room_id=$2",[resourceBooking.booking,replacementRoom])).rows[0].id;
  await db.query("UPDATE public.room_inspections SET status='IN_PROGRESS',notes='fixture notes' WHERE id=$1",[ri]);
  await deny("nonempty inspection cannot be cascaded away","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(resourceBooking.room)],[choice(replacementRaft)]),"22023");
  assert.equal((await db.query("SELECT notes FROM public.room_inspections WHERE id=$1",[ri])).rows[0].notes,"fixture notes");
  await db.query("UPDATE public.room_inspections SET status='PENDING',notes=NULL WHERE id=$1",[ri]);
  await db.query("INSERT INTO public.inspection_items(id,inspection_id,type,description,unit_price) VALUES(gen_random_uuid(),$1,'DAMAGE','fixture',50)",[ri]);
  await deny("pending inspection with items cannot be removed","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(resourceBooking.room)],[choice(replacementRaft)]),"22023");
  await db.query("DELETE FROM public.inspection_items WHERE inspection_id=$1",[ri]);
  await db.query("INSERT INTO public.charges(id,booking_id,inspection_id,type,description,amount) VALUES(gen_random_uuid(),$1,$2,'DAMAGE','fixture',50)",[resourceBooking.booking,ri]);
  await deny("pending inspection with linked charge cannot be removed","authenticated",claims(auth.manager),replaceRpc,payload(resourceBooking.booking,[choice(resourceBooking.room)],[choice(replacementRaft)]),"22023");
  proof("inspection-related money and records remain intact");
  const group=randomUUID(),g=await bookingFixture("PENDING","FIXTURE-GROUP-REPLACE"),gRaft=randomUUID();
  await db.query("INSERT INTO public.tour_groups(id,name,contact_name,phone,updated_at) VALUES($1,'Fixture group','Fixture','0',now())",[group]);
  await db.query("UPDATE public.bookings SET guest_id=NULL,tour_group_id=$2 WHERE id=$1",[g.booking,group]);
  await db.query("INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES($1,'FIXTURE-GROUP-RAFT','Fixture group raft',700.50,now())",[gRaft]);
  assert.deepEqual((await edit(g.booking,[choice(g.room,false)],[choice(gRaft,false)])).rows[0].result,{removedRooms:0,addedRooms:0,removedRafts:0,addedRafts:1,pricingFlagChanges:0});
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.charges WHERE booking_id=$1",[g.booking])).rows[0].n,0);
  proof("included group raft added without extra charge");
  assert.deepEqual((await edit(g.booking,[choice(g.room,true)],[choice(gRaft,true)])).rows[0].result,{removedRooms:0,addedRooms:0,removedRafts:0,addedRafts:0,pricingFlagChanges:2});
  await edit(g.booking,[choice(g.room,false)],[choice(gRaft,false)]);
  assert.equal((await db.query("SELECT sum(amount)::text AS total,count(*)::int AS n FROM public.charges WHERE booking_id=$1",[g.booking])).rows[0].total,"0.00");
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.charges WHERE booking_id=$1",[g.booking])).rows[0].n,4);
  proof("group extra/included flag adjustments offset exactly");
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_replace_audit_failure CHECK (action <> 'BOOKING_RESOURCES_UPDATED') NOT VALID;");
  await deny("failed replacement audit rolls back removals and charges","authenticated",claims(auth.manager),replaceRpc,payload(g.booking,[choice(failRoom,true)]),"23514");
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.booking_rooms WHERE booking_id=$1 AND room_id=$2",[g.booking,g.room])).rows[0].n,1);
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.booking_rafts WHERE booking_id=$1 AND raft_id=$2",[g.booking,gRaft])).rows[0].n,1);
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.charges WHERE booking_id=$1",[g.booking])).rows[0].n,4);
  proof("failed audit preserves prior assignments and ledger");
  const createPermission=randomUUID();
  await db.query("INSERT INTO public.permissions(id,code,updated_at) VALUES($1,'booking.write',now())",[createPermission]);
  await db.query("INSERT INTO public.role_permissions(role_id,permission_id) VALUES($1,$2)",[ids.manager,createPermission]);
  const createRpc="SELECT public.resident_create_booking($1) AS result";
  const createRoom=randomUUID(),createRoom2=randomUUID(),createRaft=randomUUID(),createRaft2=randomUUID(),groupRaft=randomUUID();
  const productType=randomUUID(),product=randomUUID(),inactiveProduct=randomUUID(),foodSet=randomUUID();
  await db.query("INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES($1,'FIXTURE-CREATE-ROOM',$3,$4,now()),($2,'FIXTURE-CREATE-ROOM2',$3,$4,now())",[createRoom,createRoom2,record.id,replacementType]);
  await db.query("INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES($1,'FIXTURE-CREATE-RAFT','Fixture create raft',400.25,now()),($2,'FIXTURE-CREATE-RAFT2','Fixture create raft 2',500.75,now()),($3,'FIXTURE-CREATE-RAFT3','Fixture create raft 3',300,now())",[createRaft,createRaft2,groupRaft]);
  await db.query("INSERT INTO public.product_types(id,name,updated_at) VALUES($1,'Fixture type food',now())",[productType]);
  await db.query("INSERT INTO public.products(id,name,price,type_id,is_active,updated_at) VALUES($1,'Fixture food',125.25,$3,true,now()),($2,'Fixture inactive',10,$3,false,now())",[product,inactiveProduct,productType]);
  await db.query("INSERT INTO public.food_sets(id,name,updated_at) VALUES($1,'Fixture master food set',now())",[foodSet]);
  const solo={mode:"solo",name:"Fixture Solo Guest",phone:"0",guestId:null,checkIn:"2099-05-01",checkOut:"2099-05-03",roomIds:[createRoom],rafts:[choice(createRaft,false)],foodItems:[{productId:product,customUnitPrice:1,quantity:2,isExtra:false,note:"less sweet"}],extraCharges:[{type:"OTHER",description:"Fixture ice x2",amount:35.50}]};
  const callCreate=(input)=>asRole("authenticated",claims(auth.manager),()=>db.query(createRpc,[JSON.stringify(input)]));
  await deny("anonymous booking create denied","anon",{},createRpc,[JSON.stringify(solo)]);
  await deny("booking write permission required","authenticated",claims(auth.viewer),createRpc,[JSON.stringify(solo)]);
  await deny("stale booking create denied","authenticated",claims(auth.manager,4),createRpc,[JSON.stringify(solo)]);
  await deny("direct booking insert denied","authenticated",claims(auth.manager),"INSERT INTO public.bookings(id,reference,check_in,check_out,updated_at) VALUES(gen_random_uuid(),'DENIED','2099-01-01','2099-01-02',now())",[]);
  await deny("booking creation executor cannot change existing booking","resident_booking_create_executor",claims(auth.manager),"UPDATE public.bookings SET status='CANCELLED'",[]);
  await deny("booking creation executor cannot delete guests","resident_booking_create_executor",claims(auth.manager),"DELETE FROM public.guests",[]);
  await deny("booking creation executor cannot update product prices","resident_booking_create_executor",claims(auth.manager),"UPDATE public.products SET price=0",[]);
  await deny("booking creation executor cannot modify payments","resident_booking_create_executor",claims(auth.manager),"UPDATE public.payments SET amount=0",[]);
  await deny("booking creation executor cannot modify existing charge","resident_booking_create_executor",claims(auth.manager),"UPDATE public.charges SET amount=0",[]);
  await deny("past check-in rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,checkIn:"2000-01-01"})],"22023");
  await deny("reversed dates rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,checkOut:solo.checkIn})],"22023");
  await deny("empty booking rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,roomIds:[],rafts:[]})],"22023");
  await deny("duplicate rooms rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,roomIds:[createRoom,createRoom]})],"22023");
  await deny("missing room rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,roomIds:[randomUUID()]})],"22023");
  await deny("maintenance room blocked on creation","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,roomIds:[blockedRoom]})],"22023");
  await deny("maintenance raft blocked on creation","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,rafts:[choice(blockedRaft)]})],"22023");
  await deny("inactive food rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,foodItems:[{productId:inactiveProduct,quantity:1,isExtra:true}]})],"22023");
  await deny("negative additional charge rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,extraCharges:[{type:"OTHER",description:"bad",amount:-1}]})],"22023");
  await deny("fractional menu quantity rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,foodItems:[{productId:product,quantity:1.5,isExtra:true}]})],"22023");
  await deny("solo custom dish rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,foodItems:[{productId:null,customName:"Fixture",customUnitPrice:10,quantity:1,isExtra:true}]})],"22023");
  await deny("unknown existing guest rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,guestId:randomUUID()})],"22023");
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.bookings WHERE check_in='2099-05-01'")).rows[0].n,0);
  proof("invalid booking does not create customer or booking");
  const soloResult=(await callCreate(solo)).rows[0].result;
  assert.match(soloResult.reference,/^BK-[0-9]+-[0-9A-F]{8}$/);
  assert.equal(soloResult.tourGroupId,null);
  const soloRow=(await db.query("SELECT b.status,b.guest_id,g.first_name,g.last_name,g.phone FROM public.bookings b JOIN public.guests g ON g.id=b.guest_id WHERE b.id=$1",[soloResult.id])).rows[0];
  assert.deepEqual({...soloRow,guest_id:"guest"},{status:"PENDING",guest_id:"guest",first_name:"Fixture",last_name:"Solo Guest",phone:"0"});
  assert.deepEqual((await db.query("SELECT type,amount::text FROM public.charges WHERE booking_id=$1 ORDER BY type",[soloResult.id])).rows,[{type:"ROOM",amount:"1601.00"},{type:"RAFT",amount:"800.50"},{type:"OTHER",amount:"35.50"}]);
  assert.deepEqual((await db.query("SELECT oi.unit_price::text,oi.quantity,oi.is_extra,oi.note,o.status,o.room_id FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE o.booking_id=$1",[soloResult.id])).rows,[{unit_price:"125.25",quantity:2,is_extra:true,note:"less sweet",status:"PENDING",room_id:createRoom}]);
  assert.deepEqual((await db.query("SELECT rate::text,is_extra FROM public.booking_rooms WHERE booking_id=$1",[soloResult.id])).rows,[{rate:"800.50",is_extra:false}]);
  proof("solo booking persists customer, server prices, additional charges and kitchen order");
  await deny("identical repeat booking conflict denied","authenticated",claims(auth.manager),createRpc,[JSON.stringify(solo)],"22023");
  await deny("same date raft conflict denied","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,roomIds:[createRoom2]})],"22023");
  const nextResult=(await callCreate({...solo,name:"Fixture Updated",guestId:soloRow.guest_id,phone:"1",checkIn:"2099-05-03",checkOut:"2099-05-04",foodItems:[],extraCharges:[]})).rows[0].result;
  assert.deepEqual((await db.query("SELECT b.guest_id,g.first_name,g.last_name,g.phone FROM public.bookings b JOIN public.guests g ON g.id=b.guest_id WHERE b.id=$1",[nextResult.id])).rows,[{guest_id:soloRow.guest_id,first_name:"Fixture",last_name:"Updated",phone:"1"}]);
  proof("exclusive checkout allows the next stay and reuses existing guest");
  const groupInput={mode:"group",name:"Fixture Tour",contactName:"Fixture Contact",phone:"2",checkIn:"2099-05-01",checkOut:"2099-05-04",roomIds:[createRoom2],rafts:[choice(groupRaft,false),choice(createRaft2,true)],guestCount:5,pricePerPerson:200.50,foodItems:[{productId:product,quantity:5,isExtra:false,note:"fixture note"},{productId:null,customName:"Fixture custom dish",customUnitPrice:33.25,quantity:2,isExtra:true}],extraCharges:[],foodSetName:"Fixture tour menu",foodSetSourceId:foodSet};
  await deny("fractional group head count rejected","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...groupInput,guestCount:1.5})],"22023");
  const groupResult=(await callCreate(groupInput)).rows[0].result;
  assert.ok(groupResult.tourGroupId);
  assert.deepEqual((await db.query("SELECT type,description,amount::text FROM public.charges WHERE booking_id=$1 ORDER BY type",[groupResult.id])).rows,[{type:"RAFT",description:"แพคิดเพิ่ม 1 หลัง · 3 คืน",amount:"1502.25"},{type:"OTHER",description:"ราคาเหมากลุ่ม 5 คน × ฿200.5",amount:"1002.50"}]);
  assert.deepEqual((await db.query("SELECT oi.product_id,oi.custom_name,oi.unit_price::text,oi.quantity,oi.is_extra FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE o.booking_id=$1 ORDER BY oi.is_extra",[groupResult.id])).rows,[{product_id:product,custom_name:null,unit_price:"125.25",quantity:5,is_extra:false},{product_id:null,custom_name:"Fixture custom dish",unit_price:"33.25",quantity:2,is_extra:true}]);
  const groupFood=(await db.query("SELECT s.name,s.source_food_set_id,i.product_id,i.custom_name,i.custom_unit_price::text,i.is_extra,i.option_note FROM public.tour_group_food_sets s JOIN public.tour_group_food_set_items i ON i.tour_group_food_set_id=s.id WHERE s.tour_group_id=$1 ORDER BY i.is_extra",[groupResult.tourGroupId])).rows;
  assert.deepEqual(groupFood,[{name:"Fixture tour menu",source_food_set_id:foodSet,product_id:product,custom_name:null,custom_unit_price:null,is_extra:false,option_note:"fixture note"},{name:"Fixture tour menu",source_food_set_id:foodSet,product_id:null,custom_name:"Fixture custom dish",custom_unit_price:"33.25",is_extra:true,option_note:null}]);
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.food_set_items WHERE food_set_id=$1",[foodSet])).rows[0].n,0);
  proof("group booking charges package and extra rafts, saves custom menu without changing master");
  const groupAudit=(await db.query("SELECT actor_auth_user_id,metadata FROM public.audit_logs WHERE entity_id=$1 AND action='BOOKING_CREATED'",[groupResult.id])).rows;
  assert.deepEqual(groupAudit,[{actor_auth_user_id:auth.manager,metadata:{mode:"group",roomCount:1,raftCount:2,foodItemCount:2,nights:3,tourGroupId:groupResult.tourGroupId}}]);
  proof("booking creation audit identifies caller and exact resource/menu counts");
  await db.exec("ALTER TABLE public.audit_logs ADD CONSTRAINT test_create_booking_audit_failure CHECK (action <> 'BOOKING_CREATED') NOT VALID;");
  await deny("failed audit rolls back booking/customer/group/order/charge","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...groupInput,name:"Fixture Fail Group",checkIn:"2099-06-01",checkOut:"2099-06-02"})],"23514");
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.tour_groups WHERE name='Fixture Fail Group'")).rows[0].n,0);
  assert.equal((await db.query("SELECT count(*)::int AS n FROM public.bookings WHERE check_in='2099-06-01'")).rows[0].n,0);
  await deny("failed audit rolls back existing guest contact update","authenticated",claims(auth.manager),createRpc,[JSON.stringify({...solo,guestId:soloRow.guest_id,name:"Should Not Persist",phone:"9",checkIn:"2099-07-01",checkOut:"2099-07-02"})],"23514");
  assert.deepEqual((await db.query("SELECT first_name,last_name,phone FROM public.guests WHERE id=$1",[soloRow.guest_id])).rows,[{first_name:"Fixture",last_name:"Updated",phone:"1"}]);
  proof("failed booking does not leave records or change existing contact");
  console.log(`${passed} checks passed against isolated PostgreSQL-compatible database`);
} finally { await db.close(); }
