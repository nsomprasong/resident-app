import handler from "vinext/server/app-router-entry";
import { createPrismaRequest } from "./lib/prisma";

type WorkerEnv = NonNullable<Parameters<typeof handler.fetch>[1]> & {
  HYPERDRIVE?: { connectionString: string };
};
type WorkerContext = NonNullable<Parameters<typeof handler.fetch>[2]>;

const worker = {
  async fetch(request: Request, env: WorkerEnv, ctx: WorkerContext): Promise<Response> {
    const scope = createPrismaRequest(env.HYPERDRIVE?.connectionString);
    return scope.run(async () => {
      try {
        const response = await handler.fetch(request, env, ctx);
        if (!response.body) {
          await scope.close();
          return response;
        }
        // Keep the request-scoped client alive through RSC/SSR streaming. A
        // cancellation also settles pipeTo, so the connection is released.
        const { readable, writable } = new TransformStream<Uint8Array, Uint8Array>();
        ctx.waitUntil(response.body.pipeTo(writable).catch(() => undefined).then(() => scope.close()).catch(() => {
          console.error("Worker Prisma cleanup failed");
        }));
        return new Response(readable, response);
      } catch (error) {
        await scope.close().catch(() => undefined);
        throw error;
      }
    });
  },
};

export default worker;
