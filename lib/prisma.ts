import { PrismaPg } from "@prisma/adapter-pg";
import { PrismaClient } from "@/generated/prisma/client";
import { AsyncLocalStorage } from "node:async_hooks";
import { readFileSync } from "node:fs";
import { join } from "node:path";

type PrismaRequest = { connectionString?: string; client?: PrismaClient };

// Keep the request store shared if the Worker bundles the module more than once.
const globalForPrisma = globalThis as unknown as {
  prisma?: PrismaClient;
  residentPrismaRequests?: AsyncLocalStorage<PrismaRequest>;
};
const requests = globalForPrisma.residentPrismaRequests ??= new AsyncLocalStorage<PrismaRequest>();
let nodeClient: PrismaClient | undefined;

function createNodePrismaClient() {
  const connectionString = process.env.DATABASE_URL;
  if (!connectionString) throw new Error("DATABASE_URL is not configured");
  const databaseUrl = new URL(connectionString);
  databaseUrl.searchParams.delete("sslmode");
  const ca = readFileSync(join(process.cwd(), "certs", "prod-ca-2021.crt"), "utf8");
  return new PrismaClient({
    adapter: new PrismaPg({
      connectionString: databaseUrl.toString(),
      ssl: { ca, rejectUnauthorized: true },
    }),
  });
}

function getPrismaClient(): PrismaClient {
  const request = requests.getStore();
  if (request) {
    // Hyperdrive handles the origin TLS connection and pooling. Never share
    // a pg socket across Worker invocations, or fall back to production URL.
    if (!request.connectionString) throw new Error("HYPERDRIVE binding is not configured");
    return request.client ??= new PrismaClient({
      adapter: new PrismaPg({ connectionString: request.connectionString, max: 1 }),
    });
  }
  if (process.env.NODE_ENV === "production") return nodeClient ??= createNodePrismaClient();
  return globalForPrisma.prisma ??= createNodePrismaClient();
}

export function createPrismaRequest(connectionString?: string) {
  const scope: PrismaRequest = { connectionString };
  return {
    run<T>(callback: () => T): T {
      return requests.run(scope, callback);
    },
    async close() {
      await scope.client?.$disconnect();
    },
  };
}

// Preserve existing app imports while deferring connection setup to the
// appropriate request (Workers) or process (the existing Next.js VPS).
export const prisma = new Proxy({} as PrismaClient, {
  get(_target, property) {
    const client = getPrismaClient();
    const value: unknown = Reflect.get(client, property, client);
    return typeof value === "function" ? value.bind(client) : value;
  },
});
