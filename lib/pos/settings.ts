import { prisma } from "@/lib/prisma";
import type { Prisma } from "@/generated/prisma/client";

export type PosSettings = {
  allowNegativeStock: boolean;
  receiptPrefix: string;
  maxRefundDays: number;
  defaultLowStock: number;
  storeName: string;
};

export const defaultPosSettings: PosSettings = {
  allowNegativeStock: false,
  receiptPrefix: "POS",
  maxRefundDays: 7,
  defaultLowStock: 5,
  storeName: "Resident Hotel Supermarket",
};

export async function getPosSettings(
  client: Pick<Prisma.TransactionClient, "posSetting"> = prisma,
): Promise<PosSettings> {
  // A request-scoped Worker pool has one connection. When a caller is already
  // inside a transaction, reuse its client instead of waiting on that pool.
  const rows = await client.posSetting.findMany();
  const values = new Map(rows.map((row) => [row.key, row.value]));
  return {
    allowNegativeStock: values.get("allowNegativeStock") === true,
    receiptPrefix: typeof values.get("receiptPrefix") === "string" ? String(values.get("receiptPrefix")) : defaultPosSettings.receiptPrefix,
    maxRefundDays: typeof values.get("maxRefundDays") === "number" ? Number(values.get("maxRefundDays")) : defaultPosSettings.maxRefundDays,
    defaultLowStock: typeof values.get("defaultLowStock") === "number" ? Number(values.get("defaultLowStock")) : defaultPosSettings.defaultLowStock,
    storeName: typeof values.get("storeName") === "string" ? String(values.get("storeName")) : defaultPosSettings.storeName,
  };
}
