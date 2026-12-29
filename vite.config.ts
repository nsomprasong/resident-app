import { defineConfig } from "vite";
import vinext from "vinext";
import { cloudflare } from "@cloudflare/vite-plugin";
import { fileURLToPath } from "node:url";

export default defineConfig({
  resolve: {
    alias: {
      "@/generated/prisma": fileURLToPath(new URL("./generated/prisma-worker", import.meta.url)),
    },
  },
  plugins: [
    vinext(),
    cloudflare({
      inspectorPort: false,
      viteEnvironment: {
        name: "rsc",
        childEnvironments: ["ssr"],
      },
    }),
  ],
});
