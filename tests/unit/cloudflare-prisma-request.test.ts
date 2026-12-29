import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { createPrismaRequest, prisma } from "../../lib/prisma";
import { getPosSettings } from "../../lib/pos/settings";
import type { Prisma } from "../../generated/prisma/client";

const unusedConnection = "postgresql://local:local@127.0.0.1:5432/postgres";

test("Workers Prisma generator emits an importable WASM module rather than compiling at runtime", () => {
  const directory = new URL("../../generated/prisma-worker/internal/", import.meta.url);
  const generated = readFileSync(new URL("class.ts", directory), "utf8");
  assert.match(generated, /import\("\.\/query_compiler_fast_bg\.wasm\?module"\)/);
  assert.doesNotMatch(generated, /new WebAssembly\.Module\(/);
  const wasm = readFileSync(new URL("query_compiler_fast_bg.wasm", directory));
  assert.equal(wasm.subarray(0, 4).toString("hex"), "0061736d");
});

test("Worker without Hyperdrive fails closed instead of using the VPS connection", async () => {
  const scope = createPrismaRequest();
  try {
    await assert.rejects(async () => scope.run(() => prisma.room.findMany()), /HYPERDRIVE binding is not configured/);
  } finally {
    await scope.close();
  }
});

test("POS settings reuse the caller's transaction instead of borrowing another Worker connection", async () => {
  const scope = createPrismaRequest();
  const tx = {
    posSetting: { findMany: async () => [{ key: "receiptPrefix", value: "TEST" }] },
  } as unknown as Pick<Prisma.TransactionClient, "posSetting">;
  try {
    const settings = await scope.run(() => getPosSettings(tx));
    assert.equal(settings.receiptPrefix, "TEST");
    assert.equal(settings.allowNegativeStock, false);
  } finally {
    await scope.close();
  }
});

test("Cloudflare Prisma clients are isolated per request and reused within it", async () => {
  const first = createPrismaRequest(unusedConnection);
  const second = createPrismaRequest(unusedConnection);
  try {
    const [firstDelegate, secondDelegate] = await Promise.all([
      first.run(async () => {
        const delegate = prisma.room;
        await Promise.resolve();
        assert.equal(prisma.room, delegate);
        return delegate;
      }),
      second.run(async () => {
        const delegate = prisma.room;
        await Promise.resolve();
        assert.equal(prisma.room, delegate);
        return delegate;
      }),
    ]);
    assert.notEqual(firstDelegate, secondDelegate);
  } finally {
    await Promise.all([first.close(), second.close()]);
  }
});
