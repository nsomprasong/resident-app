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
  console.log(`${passed} checks passed against isolated PostgreSQL-compatible database`);
} finally { await db.close(); }
