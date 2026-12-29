# Current Task

## Task

Migrate the existing VPS deployment to a separate Cloudflare Workers preview without changing production DNS or the existing database.

## Status

BLOCKED on production write authorization — private Cloudflare Preview deployed; authenticated admin login and dashboard/menu requests verified before latest POS fix. User confirmed that live read-only data matches the existing app. User authorized all testing and changes without step-by-step approval and confirmed no remaining VPS users. Isolated full-schema Worker/Hyperdrive/Prisma smoke passed for nine business areas. The latest private-preview deployment succeeded, with all bindings and security settings preserved; the rejected broad grant was not applied.

## Evidence

- vinext compatibility check: 92%; the CommonJS lint-config issue was addressed. Image resizing is not enabled on the preview.
- Cloudflare configuration, Vite build, request-scoped Prisma with cache-disabled Hyperdrive intended for live data, lazy VPS fallback. No database schema changes.
- Local Worker build and smoke: health 200, unauthenticated bookings API 401, login 200, dashboard redirects to login. No live database was contacted.
- Unit tests: 220/220 passed; typecheck and lint passed (5 existing warnings); both Next.js and Cloudflare builds passed with dummy build-time variables. Dashboard is force-dynamic to avoid prerendering sensitive live metrics.
- Live login POST returned 500 (React error #441) with stack in Prisma query compiler `new WebAssembly.Module`. Fix: add a separate `workerd` Prisma generator and resolve it only in the Vite/Cloudflare build. Node.js generator remains unchanged for VPS, scripts and tests. Local CF build emits the precompiled `.wasm` module; lint/typecheck passed. No database tables or Prisma migrations changed for this bug fix.
- Fix deployed from `8475eed5abbf91c4df1acdb30b62017d4af11a23`; confirmed login POST, `/api/auth/me`, dashboard and menu requests HTTP 200. User confirmed data complete. Preview is protected by owner-only Access; DB role is restricted to read plus existing admin session fields. An isolated in-memory PostgreSQL-compatible test using the built workerd Prisma client, local Hyperdrive and Miniflare verified create, update, read-after-write and delete on a synthetic zone, without connecting to Supabase.
- Runtime code audit (excluding bulk data reset) found 78 app-table SELECT, 72 INSERT, 47 UPDATE and 28 DELETE grants including verified nested creates. The proposed separate NOLOGIN, NOBYPASSRLS production role still exceeded safety-review scope (many tables and employee RLS policies); proposal was rejected. Read-only recheck confirmed no production role or policies were created and the preview role still has only two employee session update columns. Do not retry the rejected broad grant or split it into equivalent grants. Use a materially narrower pilot or a redesigned server authorization boundary after user approval.
- Full-schema isolated test (generated from Prisma schema, PGlite, Miniflare workerd and local Hyperdrive; no production data or credentials) passed all nine groups: employee authorization/RBAC mapping, room and raft booking/availability, booking date change, kitchen order, payment/financial summary, housekeeping, HR attendance, POS sale/refund/stock/shift cash, and report counts. POS initially hit a 5-second transaction expiry because settings reads borrowed a second connection from the request's single-connection pool. Pass the transaction client to `getPosSettings()` in sales, stock receiving/adjustment/count and holds. Re-run passed HTTP 200; regression test covers the injected client. AST review found no direct global `prisma` references inside 49 interactive transaction callbacks.
- Unit suite 222/222, typecheck and ESLint (0 errors, 5 existing warnings) passed. POS fix deployed from `18706ae001c336c4783395c067cbd4405d34ec6d`; Cloudflare build outcome success. Read-only Supabase checks found 79 public tables, no production role, no preview table-level write grants, and all four existing Storage buckets intact (12 objects total); no files uploaded or removed. Git deploy reset observability/preview URL settings; restored them via API and pinned them in `cloudflare.config.ts` to prevent future deployment drift.
- Configuration deployment from `cb79b89a74e46492d243b6d7078f84211af971e3` succeeded (build `558b141f-3129-4b97-9cd5-150174d517da`). Verified version previews disabled, logging/query-string redaction enabled, owner-only Access worker target and all seven bindings preserved. DNS remains the original non-proxied A record. Authenticated live writes and post-fix browser E2E are not verified.

## Next Action

User authorized testing without per-step approval; no need to preserve concurrent VPS usage. Redesign production access around materially narrower permissions and verify actual authenticated API write paths, storage and integrations before a public DNS cutover. Do not broaden preview access, grant BYPASSRLS, apply the rejected broad grant, or run destructive data tests or Prisma migrations against production. Keep existing DNS unchanged until production readiness is demonstrated.
