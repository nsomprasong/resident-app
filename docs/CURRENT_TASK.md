# Current Task

## Task

Migrate the existing VPS deployment to a separate Cloudflare Workers preview without changing production DNS or the existing database.

## Status

IN_PROGRESS — private Cloudflare Preview deployed; Hyperdrive connectivity verified with read-only SQL. Authenticated login failed in the Worker query compiler; fixed locally and awaiting redeployment and authenticated verification. Production cutover not verified.

## Evidence

- vinext compatibility check: 92%; the CommonJS lint-config issue was addressed. Image resizing is not enabled on the preview.
- Cloudflare configuration, Vite build, request-scoped Prisma with cache-disabled Hyperdrive intended for live data, lazy VPS fallback. No database schema changes.
- Local Worker build and smoke: health 200, unauthenticated bookings API 401, login 200, dashboard redirects to login. No live database was contacted.
- Unit tests: 220/220 passed; typecheck and lint passed (5 existing warnings); both Next.js and Cloudflare builds passed with dummy build-time variables. Dashboard is force-dynamic to avoid prerendering sensitive live metrics.
- Live login POST returned 500 (React error #441) with stack in Prisma query compiler `new WebAssembly.Module`. Fix: add a separate `workerd` Prisma generator and resolve it only in the Vite/Cloudflare build. Node.js generator remains unchanged for VPS, scripts and tests. Local CF build emits the precompiled `.wasm` module; lint/typecheck passed. No database tables or Prisma migrations changed for this bug fix.

## Next Action

Publish and deploy the verified `migration/cloudflare` branch as `resident-app-preview`, not the production hostname. Configure real Supabase public URL/publishable key at build and runtime; set cache-disabled Hyperdrive binding `HYPERDRIVE_ID` using the existing DB role and preserve server-only Supabase service role, support-account list and password ticket signing secret. Set a non-production dummy `DIRECT_URL` for Prisma client generation only — do not run migrations. Verify authenticated RBAC, authorization, read-after-write consistency, booking/payment, reports, storage and integration flows using a dedicated test environment/user. Do not change DNS or stop VPS until verified and approved.
