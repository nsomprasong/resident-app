import { PosCashMovementType, PosPaymentMethod, PosStockMovementType, Prisma } from "@/generated/prisma/client";
import { apiErrorResponse, isRecord, readJsonObject } from "@/lib/api/validation";
import { recordAuditLog } from "@/lib/audit/audit-log";
import { employeeHasApiPermission, resolveApiPermission } from "@/lib/auth/authorization";
import { getCurrentUser } from "@/lib/auth/current-user";
import { buildPromptPayQrDataUrl } from "@/lib/payments/promptpay-qr";
import { money } from "@/lib/pos/money";
import { getPosSalesReport } from "@/lib/pos/reports";
import { refundSale } from "@/lib/pos/refunds";
import { cancelSale, createSale } from "@/lib/pos/sales";
import { getPosSettings } from "@/lib/pos/settings";
import {
  summarizeShiftCash,
  summarizeShiftPayments,
} from "@/lib/pos/calculations";
import { closeShift, openShift, approveShift } from "@/lib/pos/shifts";
import {
  nextHoldNumber,
  nextSkuNumber,
  nextStockDocumentNumber,
} from "@/lib/pos/sequences";
import { applyStockChange } from "@/lib/pos/stock";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { maskPromptPayIdentifier } from "@/lib/settings/promptpay-accounts";
import { NextRequest, NextResponse } from "next/server";

type Context = { params: Promise<{ path: string[] }> };
const paymentMethods = new Set(Object.values(PosPaymentMethod));

async function authorized(request: NextRequest) {
  const current = await getCurrentUser();
  const required = resolveApiPermission(request.method, request.nextUrl.pathname);
  const employee = current?.employee;
  if (!current || !employee?.isActive || !employee.role?.isActive || !required || !employeeHasApiPermission(employee.role.permissions, required)) {
    return null;
  }
  return { employeeId: employee.id, authUserId: current.user.id };
}

function text(body: Record<string, unknown>, name: string): string;
function text(body: Record<string, unknown>, name: string, required: false): string | undefined;
function text(body: Record<string, unknown>, name: string, required = true): string | undefined {
  const value = body[name];
  if (typeof value === "string" && value.trim()) return value.trim();
  if (required) throw new Error(`INVALID_${name.toUpperCase()}`);
  return undefined;
}
function numberValue(body: Record<string, unknown>, name: string, fallback?: number) {
  const value = body[name];
  if (typeof value === "number") return money(value);
  if (typeof value === "string") {
    if (value.trim() === "" && fallback !== undefined) return money(fallback);
    return money(value);
  }
  if (fallback !== undefined) return money(fallback);
  throw new Error(`INVALID_${name.toUpperCase()}`);
}
async function body(request: NextRequest) {
  const parsed = await readJsonObject(request);
  if (!parsed.ok) return parsed;
  return parsed;
}
function asJson(value: unknown): Prisma.InputJsonValue {
  if (value === null) throw new Error("INVALID_JSON");
  if (typeof value === "string" || typeof value === "number" || typeof value === "boolean") return value;
  if (Array.isArray(value)) return value.map(asJson);
  if (isRecord(value)) {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, asJson(item)])) as Prisma.InputJsonObject;
  }
  throw new Error("INVALID_JSON");
}

export async function GET(request: NextRequest, context: Context) {
  const actor = await authorized(request);
  if (!actor) return apiErrorResponse("ไม่มีสิทธิ์เข้าถึง", 403, "FORBIDDEN");
  const path = (await context.params).path.join("/");
  try {
    if (path === "categories") return NextResponse.json(await prisma.posCategory.findMany({ orderBy: [{ sortOrder: "asc" }, { name: "asc" }] }));
    if (path === "products") {
      const query = request.nextUrl.searchParams.get("q")?.trim();
      return NextResponse.json(await prisma.posProduct.findMany({ where: query ? { OR: [{ name: { contains: query, mode: "insensitive" } }, { sku: { contains: query, mode: "insensitive" } }, { barcode: query }] } : undefined, include: { category: true }, orderBy: { name: "asc" } }));
    }
    if (path === "stock/ledger") {
      const productId = request.nextUrl.searchParams.get("productId");
      if (!productId) return apiErrorResponse("กรุณาระบุสินค้า", 400, "INVALID_PRODUCT_ID");
      return NextResponse.json(await prisma.posStockMovement.findMany({ where: { productId }, orderBy: { occurredAt: "desc" } }));
    }
    if (path === "shifts") {
      const shifts = await prisma.posShift.findMany({
        include: {
          openedBy: { select: { name: true } },
          closedBy: { select: { name: true } },
          sales: {
            where: { status: { not: "CANCELLED" } },
            include: { payments: true, refunds: true },
          },
        },
        orderBy: { openedAt: "desc" },
      });
      return NextResponse.json(
        shifts.map(({ sales, ...shift }) => {
          const paymentSummary = summarizeShiftPayments(sales);
          return {
            ...shift,
            billCount: paymentSummary.billCount,
            netSales: paymentSummary.netSales,
            paymentTotals: paymentSummary.paymentTotals,
          };
        }),
      );
    }
    if (path === "shifts/current") {
      const shift = await prisma.posShift.findFirst({
        where: { openedById: actor.employeeId, status: "OPEN" },
        include: {
          cashMovements: true,
          openedBy: { select: { name: true } },
          closedBy: { select: { name: true } },
          sales: {
            where: { status: { not: "CANCELLED" } },
            include: { payments: true, refunds: true },
          },
        },
      });
      if (!shift) return NextResponse.json(null);
      const { sales, ...rest } = shift;
      const paymentSummary = summarizeShiftPayments(sales);
      return NextResponse.json({
        ...rest,
        billCount: paymentSummary.billCount,
        netSales: paymentSummary.netSales,
        paymentTotals: paymentSummary.paymentTotals,
        expectedCashPreview: summarizeShiftCash({ ...shift, sales }),
      });
    }
    if (path === "sales") return NextResponse.json(await prisma.posSale.findMany({ include: { items: true, payments: true, refunds: true }, orderBy: { soldAt: "desc" }, take: 100 }));
    if (path.startsWith("sales/")) return NextResponse.json(await prisma.posSale.findUnique({ where: { id: path.split("/")[1] }, include: { items: { include: { product: true } }, payments: true, refunds: { include: { items: true } } } }));
    if (path === "holds") return NextResponse.json(await prisma.posHold.findMany({ where: { status: "OPEN" }, include: { items: true }, orderBy: { createdAt: "desc" } }));
    if (path.startsWith("holds/")) return NextResponse.json(await prisma.posHold.findUnique({ where: { id: path.split("/")[1] }, include: { items: true } }));
    if (path === "settings") return NextResponse.json(await getPosSettings());
    if (path === "reports") {
      const from = new Date(request.nextUrl.searchParams.get("from") ?? new Date(new Date().setHours(0, 0, 0, 0)).toISOString());
      const to = new Date(request.nextUrl.searchParams.get("to") ?? new Date().toISOString());
      return NextResponse.json(await getPosSalesReport(from, to));
    }
    if (path === "accounting") return NextResponse.json(await prisma.posAccountingEntry.findMany({ orderBy: { occurredAt: "desc" }, take: 200 }));
    if (path === "bookings/search") return NextResponse.json(await prisma.booking.findMany({ where: { status: "CHECKED_IN" }, include: { guest: { select: { firstName: true, lastName: true } }, rooms: { include: { room: { select: { number: true } } } }, tourGroup: { select: { name: true } } }, take: 50 }));
    if (path === "promptpay-accounts") {
      const accounts = await prisma.promptPayAccount.findMany({
        where: { isActive: true },
        orderBy: [{ isPrimary: "desc" }, { displayName: "asc" }],
      });
      return NextResponse.json(
        accounts.map((account) => ({
          id: account.id,
          displayName: account.displayName,
          identifierMasked: maskPromptPayIdentifier(account.identifier, account.idType),
          accountName: account.accountName,
          isPrimary: account.isPrimary,
        })),
      );
    }
    return apiErrorResponse("ไม่พบ API", 404, "NOT_FOUND");
  } catch (error) { console.error("POS GET failed", error); return apiErrorResponse("ไม่สามารถโหลดข้อมูล POS ได้", 500, "INTERNAL_ERROR"); }
}

export async function POST(request: NextRequest, context: Context) {
  const actor = await authorized(request);
  if (!actor) return apiErrorResponse("ไม่มีสิทธิ์เข้าถึง", 403, "FORBIDDEN");
  const path = (await context.params).path.join("/");
  const parsed = await body(request); if (!parsed.ok) return parsed.response;
  try {
    if (path === "categories") {
      const result = await mutateMaster("pos_category", "create", null, { name: text(parsed.body, "name"), sortOrder: Number(parsed.body.sortOrder ?? 0) });
      if (!result.ok) return result.response;
      const saved = await prisma.posCategory.findUnique({ where: { id: result.id } });
      if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
      return NextResponse.json(saved, { status: 201 });
    }
    if (path === "products") {
      const created = await prisma.$transaction(async (tx) => {
        const sku = await nextSkuNumber(tx);
        const product = await tx.posProduct.create({
          data: {
            sku,
            barcode: text(parsed.body, "barcode", false) ?? null,
            name: text(parsed.body, "name"),
            categoryId: text(parsed.body, "categoryId"),
            unit: text(parsed.body, "unit", false) ?? "ชิ้น",
            costPrice: numberValue(parsed.body, "costPrice"),
            sellPrice: numberValue(parsed.body, "sellPrice"),
            lowStockThreshold: numberValue(parsed.body, "lowStockThreshold", 5),
            imageUrl: text(parsed.body, "imageUrl", false) ?? null,
          },
        });
        const initialStock = numberValue(parsed.body, "quantityOnHand", 0);
        if (initialStock.lt(0)) throw new Error("INVALID_QUANTITY_ON_HAND");
        if (initialStock.gt(0)) {
          await applyStockChange(tx, {
            productId: product.id,
            delta: initialStock,
            type: PosStockMovementType.RECEIVE,
            actorEmployeeId: actor.employeeId,
            allowNegativeStock: false,
            reason: "สต๊อกเริ่มต้นตอนเพิ่มสินค้า",
            referenceType: "POS_PRODUCT",
            referenceId: product.id,
          });
        }
        return tx.posProduct.findUniqueOrThrow({
          where: { id: product.id },
          include: { category: true },
        });
      });
      return NextResponse.json(created, { status: 201 });
    }
    if (path === "stock/receive" || path === "stock/adjust") {
      const delta = numberValue(parsed.body, "quantity");
      const type = path.endsWith("receive") ? PosStockMovementType.RECEIVE : (delta.gte(0) ? PosStockMovementType.ADJUST_IN : PosStockMovementType.ADJUST_OUT);
      const movement = await prisma.$transaction(async (tx) => applyStockChange(tx, { productId: text(parsed.body, "productId"), delta, type, actorEmployeeId: actor.employeeId, allowNegativeStock: (await getPosSettings(tx)).allowNegativeStock, documentNumber: text(parsed.body, "documentNumber", false), reason: text(parsed.body, "reason", false) }));
      return NextResponse.json(movement, { status: 201 });
    }
    if (path === "stock/count") {
      const countItems = parsed.body.items;
      if (!Array.isArray(countItems)) throw new Error("INVALID_ITEMS");
      const result = await prisma.$transaction(async (tx) => {
        const documentNumber = await nextStockDocumentNumber(tx, (await getPosSettings(tx)).receiptPrefix);
        const count = await tx.posStockCount.create({ data: { documentNumber, note: text(parsed.body, "note", false) ?? null, actorEmployeeId: actor.employeeId } });
        for (const raw of countItems) {
          if (!isRecord(raw)) throw new Error("INVALID_ITEMS");
          const product = await tx.posProduct.findUnique({ where: { id: text(raw, "productId") } }); if (!product) throw new Error("PRODUCT_NOT_FOUND");
          const counted = numberValue(raw, "countedQuantity"); const variance = counted.minus(product.quantityOnHand);
          await tx.posStockCountItem.create({ data: { countId: count.id, productId: product.id, systemQuantity: product.quantityOnHand, countedQuantity: counted, variance } });
          if (!variance.isZero()) await applyStockChange(tx, { productId: product.id, delta: variance, type: PosStockMovementType.COUNT_ADJUST, actorEmployeeId: actor.employeeId, documentNumber, referenceType: "POS_STOCK_COUNT", referenceId: count.id, allowNegativeStock: false });
        } return count;
      }); return NextResponse.json(result, { status: 201 });
    }
    if (path === "shifts") return NextResponse.json(await openShift(actor.employeeId, numberValue(parsed.body, "openingFloat"), text(parsed.body, "note", false)), { status: 201 });
    if (path.endsWith("/close")) return NextResponse.json(await closeShift(path.split("/")[1], actor.employeeId, numberValue(parsed.body, "closingCashCounted"), text(parsed.body, "note", false)));
    if (path.endsWith("/approve")) { const result = await approveShift(path.split("/")[1], actor.employeeId); return NextResponse.json(result); }
    if (path.endsWith("/cash")) return NextResponse.json(await prisma.posCashMovement.create({ data: { shiftId: path.split("/")[1], type: text(parsed.body, "type") === "IN" ? PosCashMovementType.IN : PosCashMovementType.OUT, amount: numberValue(parsed.body, "amount"), reason: text(parsed.body, "reason"), actorEmployeeId: actor.employeeId } }));
    if (path === "sales") {
      if (!Array.isArray(parsed.body.lines) || !Array.isArray(parsed.body.payments)) throw new Error("INVALID_SALE");
      const sale = await createSale({ employeeId: actor.employeeId, shiftId: text(parsed.body, "shiftId"), idempotencyKey: text(parsed.body, "idempotencyKey"), lines: parsed.body.lines.filter(isRecord).map((line) => ({ productId: text(line, "productId"), quantity: text(line, "quantity"), discount: text(line, "discount", false) ?? 0 })), payments: parsed.body.payments.filter(isRecord).map((payment) => { const method = text(payment, "method"); if (!paymentMethods.has(method as PosPaymentMethod)) throw new Error("INVALID_PAYMENT_METHOD"); return { method: method as PosPaymentMethod, amount: text(payment, "amount"), reference: text(payment, "reference", false) }; }), billDiscount: text(parsed.body, "billDiscount", false) ?? 0, bookingId: text(parsed.body, "bookingId", false), note: text(parsed.body, "note", false) });
      await recordAuditLog({ actor: { employeeId: actor.employeeId, authUserId: actor.authUserId }, action: "POS_SALE_CREATED", entityType: "POS_SALE", entityId: sale.id }); return NextResponse.json(sale, { status: 201 });
    }
    if (path.endsWith("/cancel")) return NextResponse.json(await cancelSale(path.split("/")[1], actor.employeeId, text(parsed.body, "reason")));
    if (path.endsWith("/refund")) return NextResponse.json(await refundSale({ saleId: path.split("/")[1], employeeId: actor.employeeId, reason: text(parsed.body, "reason"), refundMethod: text(parsed.body, "refundMethod") as PosPaymentMethod, items: Array.isArray(parsed.body.items) ? parsed.body.items.filter(isRecord).map((item) => ({ saleItemId: text(item, "saleItemId"), quantity: text(item, "quantity"), restock: item.restock !== false })) : [] }));
    if (path === "holds") {
      const lines = parsed.body.lines;
      if (lines !== undefined && !Array.isArray(lines)) throw new Error("INVALID_LINES");
      const hold = await prisma.$transaction(async (tx) =>
        tx.posHold.create({
          data: {
            holdNumber: await nextHoldNumber(tx, (await getPosSettings(tx)).receiptPrefix),
            heldById: actor.employeeId,
            shiftId: text(parsed.body, "shiftId", false),
            billDiscount: numberValue(parsed.body, "billDiscount", 0),
            note: text(parsed.body, "note", false),
            payload: asJson(parsed.body),
            items: {
              create: (lines ?? []).filter(isRecord).map((line) => ({
                productId: text(line, "productId"),
                quantity: numberValue(line, "quantity"),
                unitPrice: numberValue(line, "unitPrice"),
                discount: numberValue(line, "discount", 0),
              })),
            },
          },
          include: { items: true },
        }),
      );
      return NextResponse.json(hold, { status: 201 });
    }
    if (path === "promptpay-qr") {
      const amount = numberValue(parsed.body, "amount");
      if (amount.lte(0)) return apiErrorResponse("ยอดชำระต้องมากกว่า 0", 400, "INVALID_AMOUNT");
      const accountId = text(parsed.body, "accountId", false);
      const account = accountId
        ? await prisma.promptPayAccount.findFirst({ where: { id: accountId, isActive: true } })
        : await prisma.promptPayAccount.findFirst({
            where: { isActive: true },
            orderBy: [{ isPrimary: "desc" }, { displayName: "asc" }],
          });
      if (!account) {
        return apiErrorResponse("ยังไม่มีบัญชีพร้อมเพย์ที่ใช้งานได้", 404, "PROMPTPAY_ACCOUNT_NOT_FOUND");
      }
      const qr = await buildPromptPayQrDataUrl({
        identifier: account.identifier,
        idType: account.idType,
        amount: Number(amount.toFixed(2)),
      });
      return NextResponse.json({
        accountId: account.id,
        accountName: account.accountName,
        displayName: account.displayName,
        identifierMasked: maskPromptPayIdentifier(account.identifier, account.idType),
        amount: Number(amount.toFixed(2)),
        dataUrl: qr.dataUrl,
      });
    }
    return apiErrorResponse("ไม่พบ API", 404, "NOT_FOUND");
  } catch (error) { console.error("POS POST failed", error); const code = error instanceof Error ? error.message : "INTERNAL_ERROR"; return apiErrorResponse("บันทึกข้อมูล POS ไม่สำเร็จ", code.startsWith("INVALID") ? 400 : 409, code); }
}

export async function PATCH(request: NextRequest, context: Context) {
  const actor = await authorized(request); if (!actor) return apiErrorResponse("ไม่มีสิทธิ์เข้าถึง", 403, "FORBIDDEN");
  const path = (await context.params).path.join("/"); const parsed = await body(request); if (!parsed.ok) return parsed.response;
  try {
    if (path.startsWith("categories/")) {
      const result = await mutateMaster("pos_category", "update", path.split("/")[1], {
        ...(typeof parsed.body.name === "string" ? { name: parsed.body.name.trim() } : {}),
        ...(typeof parsed.body.isActive === "boolean" ? { isActive: parsed.body.isActive } : {}),
        ...(typeof parsed.body.sortOrder === "number" ? { sortOrder: parsed.body.sortOrder } : {}),
      });
      if (!result.ok) return result.response;
      const saved = await prisma.posCategory.findUnique({ where: { id: result.id } });
      if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
      return NextResponse.json(saved);
    }
    if (path.startsWith("products/")) {
      return NextResponse.json(
        await prisma.posProduct.update({
          where: { id: path.split("/")[1] },
          data: {
            ...(typeof parsed.body.name === "string"
              ? { name: parsed.body.name.trim() }
              : {}),
            ...(typeof parsed.body.categoryId === "string" && parsed.body.categoryId.trim()
              ? { categoryId: parsed.body.categoryId.trim() }
              : {}),
            ...(typeof parsed.body.unit === "string"
              ? { unit: parsed.body.unit.trim() || "ชิ้น" }
              : {}),
            ...(typeof parsed.body.isActive === "boolean"
              ? { isActive: parsed.body.isActive }
              : {}),
            ...(typeof parsed.body.costPrice === "string" ||
            typeof parsed.body.costPrice === "number"
              ? { costPrice: money(parsed.body.costPrice) }
              : {}),
            ...(typeof parsed.body.sellPrice === "string" ||
            typeof parsed.body.sellPrice === "number"
              ? { sellPrice: money(parsed.body.sellPrice) }
              : {}),
            ...(typeof parsed.body.lowStockThreshold === "string" ||
            typeof parsed.body.lowStockThreshold === "number"
              ? { lowStockThreshold: money(parsed.body.lowStockThreshold) }
              : {}),
            ...(typeof parsed.body.barcode === "string"
              ? { barcode: parsed.body.barcode.trim() || null }
              : {}),
            ...(typeof parsed.body.imageUrl === "string"
              ? { imageUrl: parsed.body.imageUrl.trim() || null }
              : {}),
            ...(parsed.body.imageUrl === null ? { imageUrl: null } : {}),
          },
          include: { category: true },
        }),
      );
    }
    if (path.startsWith("holds/")) return NextResponse.json(await prisma.posHold.update({ where: { id: path.split("/")[1] }, data: { ...(parsed.body.action === "resume" ? { status: "RESUMED", resumedAt: new Date() } : {}), ...(parsed.body.action === "cancel" ? { status: "CANCELLED" } : {}), ...(typeof parsed.body.note === "string" ? { note: parsed.body.note.trim() } : {}) } }));
    if (path === "settings") {
      const allowed = ["allowNegativeStock", "receiptPrefix", "maxRefundDays", "defaultLowStock", "storeName"];
      const keys = allowed.filter((key) => key in parsed.body);
      if (!keys.length) return apiErrorResponse("ไม่มีข้อมูลที่จะบันทึก", 400, "INVALID_INPUT");
      const data = Object.fromEntries(keys.map((key) => [key, asJson(parsed.body[key])]));
      const result = await mutateMaster("pos_settings", "create", null, data);
      if (!result.ok) return result.response;
      const rows = await prisma.posSetting.findMany({ where: { key: { in: keys } } });
      return NextResponse.json(keys.map((key) => rows.find((row) => row.key === key)));
    }
    return apiErrorResponse("ไม่พบ API", 404, "NOT_FOUND");
  } catch (error) { console.error("POS PATCH failed", error); return apiErrorResponse("แก้ไขข้อมูล POS ไม่สำเร็จ", 400, "UPDATE_FAILED"); }
}

export async function DELETE(request: NextRequest, context: Context) {
  const actor = await authorized(request);
  if (!actor) return apiErrorResponse("ไม่มีสิทธิ์เข้าถึง", 403, "FORBIDDEN");
  const path = (await context.params).path.join("/");
  try {
    if (path.startsWith("categories/")) {
      const result = await mutateMaster("pos_category", "delete", path.split("/")[1], {});
      if (!result.ok) return result.response;
      return NextResponse.json({ ok: true });
    }
    if (path.startsWith("products/")) {
      const productId = path.split("/")[1];
      const product = await prisma.posProduct.findUnique({
        where: { id: productId },
        include: {
          _count: {
            select: {
              saleItems: true,
              holdItems: true,
              refundItems: true,
              stockMovements: true,
              stockCountItems: true,
            },
          },
        },
      });
      if (!product) return apiErrorResponse("ไม่พบสินค้า", 404, "NOT_FOUND");
      const usage =
        product._count.saleItems +
        product._count.holdItems +
        product._count.refundItems +
        product._count.stockMovements +
        product._count.stockCountItems;
      if (usage > 0) {
        return apiErrorResponse(
          "ลบไม่ได้เพราะมีประวัติขาย/สต๊อก — ใช้ปุ่มปิดขายแทน",
          409,
          "PRODUCT_IN_USE",
        );
      }
      await prisma.posProduct.delete({ where: { id: productId } });
      await recordAuditLog({
        actor: {
          employeeId: actor.employeeId,
          authUserId: actor.authUserId,
        },
        action: "POS_PRODUCT_DELETED",
        entityType: "POS_PRODUCT",
        entityId: productId,
        metadata: { sku: product.sku, name: product.name },
      });
      return NextResponse.json({ ok: true });
    }
    return apiErrorResponse("ไม่พบ API", 404, "NOT_FOUND");
  } catch (error) {
    console.error("POS DELETE failed", error);
    return apiErrorResponse("ลบข้อมูล POS ไม่สำเร็จ", 400, "DELETE_FAILED");
  }
}
