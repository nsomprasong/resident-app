import { dirname } from "path";
import { fileURLToPath } from "url";
import { FlatCompat } from "@eslint/eslintrc";

const baseDirectory = dirname(fileURLToPath(import.meta.url));

const compat = new FlatCompat({
  baseDirectory,
});

const eslintConfig = [
  ...compat.extends("next/core-web-vitals", "next/typescript"),
  {
    ignores: [
      "node_modules/**",
      ".next/**",
      ".next-test/**",
      "out/**",
      "build/**",
      "dist/**",
      ".cloudflare/**",
      ".vinext/**",
      "next-env.d.ts",
    ],
  },
];

export default eslintConfig;
