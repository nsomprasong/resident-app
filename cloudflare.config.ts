import { bindings, defineConfig, defineWorker } from "cf/config";

const hyperdriveId = process.env.HYPERDRIVE_ID;
const publicUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
const publicKey = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
const supportEmails = process.env.SUPPORT_ACCOUNT_EMAILS;

export default defineConfig({
  worker: defineWorker({
    name: "resident-app-preview",
    entrypoint: "./worker.ts",
    compatibilityFlags: ["nodejs_compat"],
    compatibilityDate: "2026-12-29",
    // Preserve the private preview's runtime security settings on Git deploys.
    workersDev: true,
    previewUrls: false,
    observability: {
      enabled: true,
      headSamplingRate: 1,
      redactQueryString: true,
      logs: { enabled: true, invocationLogs: true, persist: true, headSamplingRate: 1 },
      traces: { enabled: false },
    },
    assets: {
      htmlHandling: "none",
      notFoundHandling: "none",
      runWorkerFirst: ["/*", "!/_next/static/*", "!/*/_next/static/*"],
    },
    env: {
      ASSETS: bindings.assets(),
      ...(publicUrl ? { NEXT_PUBLIC_SUPABASE_URL: bindings.text(publicUrl) } : {}),
      ...(publicKey ? { NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: bindings.text(publicKey) } : {}),
      ...(supportEmails ? { SUPPORT_ACCOUNT_EMAILS: bindings.text(supportEmails) } : {}),
      ...(hyperdriveId ? {
        HYPERDRIVE: bindings.hyperdrive({ id: hyperdriveId }),
        SUPABASE_SERVICE_ROLE_KEY: bindings.secret(),
        PASSWORD_RESET_TICKET_SECRET: bindings.secret(),
      } : {}),
    },
  }),
});
