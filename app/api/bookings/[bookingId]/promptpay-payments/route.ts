import {
  apiErrorResponse,
  readJsonObject,
  isRecord,
  validationErrorResponse,
  type ValidationIssue,
} from "@/lib/api/validation";
import { getCurrentUser } from "@/lib/auth/current-user";
import { calculateBookingFinancialSummary } from "@/lib/payments/financial-summary";
import { buildPromptPayQrDataUrl } from "@/lib/payments/promptpay-qr";
import {
  serializePaymentListItem,
} from "@/lib/payments/promptpay-workflow";
import { maskPromptPayIdentifier } from "@/lib/settings/promptpay-accounts";
import { createClient } from "@/lib/supabase/server";
import { prisma } from "@/lib/prisma";
import {
  PaymentPurpose,
} from "@/generated/prisma/client";
import { NextRequest, NextResponse } from "next/server";

const paymentSelect = {
  id: true,
  paymentNumber: true,
  amount: true,
  currency: true,
  method: true,
  purpose: true,
  status: true,
  reference: true,
  note: true,
  paidAt: true,
  submittedAt: true,
  verifiedAt: true,
  promptpayAccountNameSnapshot: true,
  promptpayIdentifierMasked: true,
  slipStoragePath: true,
  createdAt: true,
} as const;

type RouteContext = {
  params: Promise<{ bookingId: string }>;
};

export async function GET(_request: NextRequest, context: RouteContext) {
  try {
    const { bookingId } = await context.params;
    const [payments, refunds] = await Promise.all([
      prisma.payment.findMany({
        where: { bookingId },
        orderBy: { createdAt: "desc" },
        select: paymentSelect,
      }),
      prisma.paymentRefund.findMany({
        where: { bookingId },
        select: { amount: true, paymentId: true },
      }),
    ]);

    const booking = await prisma.booking.findUnique({
      where: { id: bookingId },
      include: {
        charges: true,
        orders: {
          where: { status: { not: "CANCELLED" } },
          include: { items: true },
        },
        payments: true,
      },
    });
    if (!booking) {
      return apiErrorResponse("ไม่พบการจอง", 404, "NOT_FOUND");
    }

    const summary = calculateBookingFinancialSummary({
      charges: booking.charges,
      orders: booking.orders,
      payments: booking.payments,
      paymentRefunds: refunds,
    });

    return NextResponse.json({
      summary,
      payments: payments.map(serializePaymentListItem),
    });
  } catch (error) {
    console.error("GET promptpay-payments failed", error);
    return apiErrorResponse("โหลดรายการชำระเงินไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function POST(request: NextRequest, context: RouteContext) {
  try {
    const { bookingId } = await context.params;
    const currentUser = await getCurrentUser();
    if (!currentUser) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = currentUser.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.some((permission) => permission === "payment.create" || permission === "payment.collect")) {
      return apiErrorResponse("ไม่มีสิทธิ์สร้างรายการพร้อมเพย์", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const batch = parsed.body.lines !== undefined;
    const input = batch ? parsed.body.lines : [parsed.body];
    if (!Array.isArray(input) || input.length < 1 || input.length > 20) {
      return validationErrorResponse("ข้อมูลรับชำระไม่ถูกต้อง", [{ path: "lines", message: "ต้องมีรายการรับชำระ 1-20 รายการ" }]);
    }
    const issues: ValidationIssue[] = [];
    const lines: Array<{ accountId: string; amount: number; purpose: string; note: string | null; requestId: string | null }> = [];
    input.forEach((line: unknown, index: number) => {
      if (!isRecord(line)) { issues.push({ path: "lines", message: "ข้อมูลรายการไม่ถูกต้อง" }); return; }
      const path = batch ? `lines.${index}.` : "";
      const amount = Number(line.amount);
      const accountId = typeof line.promptpayAccountId === "string" ? line.promptpayAccountId.trim().toLowerCase() : "";
      const purpose = typeof line.purpose === "string" ? line.purpose : "PARTIAL";
      const note = typeof line.note === "string" ? line.note.trim() || null : null;
      const requestId = typeof line.requestId === "string" ? line.requestId.toLowerCase() : null;
      if ((typeof line.amount !== "number" && typeof line.amount !== "string") || !Number.isFinite(amount) || amount <= 0 ||
        amount > 99999999.99 || Math.abs(amount * 100 - Math.round(amount * 100)) > 0.00001) {
        issues.push({ path: path + "amount", message: "จำนวนเงินต้องมากกว่า 0 และไม่เกินสองทศนิยม" });
      }
      if (!UUID.test(accountId)) issues.push({ path: path + "promptpayAccountId", message: "กรุณาเลือกบัญชีพร้อมเพย์" });
      if (!Object.values(PaymentPurpose).includes(purpose as PaymentPurpose)) issues.push({ path: path + "purpose", message: "ประเภทการชำระไม่ถูกต้อง" });
      if (line.note !== undefined && line.note !== null && (typeof line.note !== "string" || (note?.length ?? 0) > 1000)) issues.push({ path: path + "note", message: "หมายเหตุไม่ถูกต้อง" });
      if ((batch || line.requestId !== undefined) && (!requestId || !UUID.test(requestId))) issues.push({ path: path + "requestId", message: "Invalid payment request id" });
      lines.push({ accountId, amount: Math.round(amount * 100) / 100, purpose, note, requestId });
    });
    if (new Set(lines.map((line) => line.accountId)).size !== lines.length ||
      new Set(lines.flatMap((line) => line.requestId ? [line.requestId] : [])).size !== lines.filter((line) => line.requestId).length) {
      issues.push({ path: "lines", message: "บัญชีหรือคำขอซ้ำกัน" });
    }
    if (issues.length) return validationErrorResponse("ข้อมูลรับชำระไม่ถูกต้อง", issues);

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_create_promptpay_requests", { p_booking_id: bookingId, p_lines: lines });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์สร้างรายการพร้อมเพย์", 403, "FORBIDDEN");
    if (error?.code === "22P02") return apiErrorResponse("ข้อมูลรับชำระไม่ถูกต้อง", 400, "INVALID_INPUT");
    if (error?.code === "22023" || error?.code === "P0002") throw new Error(error.message);
    if (error || !Array.isArray(data) || data.length !== lines.length) {
      console.error("PromptPay creation RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    const paymentIds = data.map((result: unknown) =>
      isRecord(result) && isRecord(result.payment) && typeof result.payment.id === "string" && UUID.test(result.payment.id)
        ? result.payment.id : null);
    if (paymentIds.some((id) => id === null)) throw new Error("RESULT_MISMATCH");
    // Recheck the full reservation before rendering even an idempotent replay.
    const { data: eligible, error: eligibilityError } = await supabase.rpc("resident_check_promptpay_qr", {
      p_booking_id: bookingId, p_payment_ids: paymentIds,
    });
    if (eligibilityError?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์เปิด QR", 403, "FORBIDDEN");
    if (eligibilityError?.code === "22023" || eligibilityError?.code === "P0002") throw new Error(eligibilityError.message);
    if (eligibilityError || eligible !== true) throw new Error("RESULT_MISMATCH");
    // Read the current account only on the server. The RPC never exposes the raw identifier.
    const accounts = await prisma.promptPayAccount.findMany({
      where: { id: { in: lines.map((line) => line.accountId) }, isActive: true },
      select: { id: true, identifier: true, idType: true, accountName: true, updatedAt: true },
    });
    const results = await Promise.all(data.map(async (result: unknown, index: number) => {
      const line = lines[index]!;
      if (!isRecord(result) || result.accountId !== line.accountId || typeof result.accountVersion !== "string" ||
        !isRecord(result.payment) || typeof result.payment.id !== "string" ||
        (line.requestId && result.payment.id !== line.requestId) || result.payment.amount !== line.amount ||
        result.payment.status !== "AWAITING_PAYMENT" || result.payment.method !== "PROMPTPAY_QR") {
        throw new Error("RESULT_MISMATCH");
      }
      const account = accounts.find((item) => item.id === line.accountId);
      if (!account || account.updatedAt.getTime() !== Date.parse(result.accountVersion) ||
        account.accountName !== result.payment.promptpayAccountNameSnapshot ||
        maskPromptPayIdentifier(account.identifier, account.idType) !== result.payment.promptpayIdentifierMasked) {
        throw new Error("ACCOUNT_CHANGED");
      }
      const qr = await buildPromptPayQrDataUrl({ identifier: account.identifier, idType: account.idType, amount: line.amount });
      return { payment: result.payment, qr: {
        dataUrl: qr.dataUrl, accountName: account.accountName,
        identifierMasked: result.payment.promptpayIdentifierMasked, amount: line.amount,
      } };
    }));
    return NextResponse.json(batch ? { items: results } : results[0], { status: 201 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const errors: Record<string, [string, number]> = {
      NOT_FOUND: ["ไม่พบการจอง", 404],
      ACCOUNT_NOT_FOUND: ["ไม่พบบัญชีพร้อมเพย์ที่ใช้งานได้", 404],
      CANCELLED: ["การจองถูกยกเลิกแล้ว", 409],
      BOOKING_CLOSED: ["รายการจองนี้ปิดงานแล้ว", 409],
      ALREADY_PAID: ["ชำระครบแล้ว", 409],
      OVERPAY: ["ยอดเกินยอดคงเหลือ", 409],
      PAYMENT_RESERVED: ["มียอด QR ที่รอชำระหรือรอตรวจสอบ กรุณาตรวจสอบรายการเดิมก่อนสร้างใหม่", 409],
      INVALID_STATUS_TRANSITION: ["QR นี้ไม่ได้อยู่ในสถานะรอชำระ กรุณาตรวจสอบรายการเดิม", 409],
      INVALID_FULL_AMOUNT: ["ยอดชำระเต็มจำนวนต้องตรงกับยอดคงเหลือ", 400],
      INVALID_AMOUNT: ["จำนวนเงินหรือหมายเหตุไม่ถูกต้อง", 400],
      INVALID_INPUT: ["ข้อมูลการรับชำระไม่ถูกต้อง", 400],
      INVALID_IDENTIFIER: ["บัญชีพร้อมเพย์ไม่ถูกต้อง", 400],
      DUPLICATE_LINE: ["บัญชีหรือคำขอซ้ำกัน", 409],
      REQUEST_CONFLICT: ["คำขอนี้ถูกใช้แล้ว กรุณาตรวจสอบรายการเดิม", 409],
      ACCOUNT_CHANGED: ["บัญชีผู้รับมีการเปลี่ยนแปลง กรุณาตรวจสอบหรือยกเลิกรายการเดิมก่อนสร้าง QR ใหม่", 409],
      RESULT_MISMATCH: ["ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500],
    };
    if (errors[message]) return apiErrorResponse(errors[message][0], errors[message][1], message);
    console.error("POST promptpay-payments failed", "unexpected error");
    return apiErrorResponse("สร้างรายการพร้อมเพย์ไม่สำเร็จ กรุณาตรวจสอบรายการเดิมก่อนลองใหม่", 500, "INTERNAL_ERROR");
  }
}
