import { PaymentStatus } from "@/generated/prisma/client";
import {
  apiErrorResponse,
  readJsonObject,
  isRecord,
} from "@/lib/api/validation";
import { getCurrentUser } from "@/lib/auth/current-user";
import {
  PAYMENT_SLIP_ALLOWED_TYPES,
  PAYMENT_SLIP_MAX_BYTES,
  uploadPaymentSlipObject,
  removeNewPaymentSlipObject,
  createPaymentSlipSignedUrl,
} from "@/lib/payments/slip-storage";
import { maskPromptPayIdentifier } from "@/lib/settings/promptpay-accounts";
import { buildPromptPayQrDataUrl } from "@/lib/payments/promptpay-qr";
import { prisma } from "@/lib/prisma";
import { createClient } from "@/lib/supabase/server";
import { createAdminClient } from "@/lib/supabase/admin";
import { matchesPaymentSlipSignature } from "@/lib/payments/slip-validation";
import { NextRequest, NextResponse } from "next/server";

type Ids = { bookingId: string; paymentId: string };

async function loadOwnedPayment(ids: Ids) {
  return prisma.payment.findFirst({
    where: { id: ids.paymentId, bookingId: ids.bookingId },
    include: { promptpayAccount: true },
  });
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function submissionError(error: { code?: string; message?: string }) {
  if (error.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์ส่งตรวจสอบ", 403, "FORBIDDEN");
  if (error.code === "P0002") return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
  const mapped: Record<string, [string, number]> = {
    INVALID_STATUS_TRANSITION: ["สถานะไม่อนุญาตให้ส่งตรวจสอบ", 409],
    ALREADY_SUBMITTED: ["ส่งตรวจสอบแล้ว กรุณาโหลดรายการล่าสุด", 409],
    CANCELLED: ["การจองถูกยกเลิกแล้ว กรุณาตรวจสอบการโอนกับเจ้าหน้าที่", 409],
    BOOKING_CLOSED: ["รายการจองปิดงานแล้ว กรุณาตรวจสอบการโอนกับเจ้าหน้าที่", 409],
    PAYMENT_RESERVED: ["ยอดคงเหลือไม่เพียงพอ หากโอนเงินแล้วกรุณาตรวจสอบกับเจ้าหน้าที่ก่อนดำเนินการต่อ", 409],
    INVALID_INPUT: ["ข้อมูลไม่ถูกต้อง", 400],
    INVALID_SLIP: ["ข้อมูลไฟล์สลิปไม่ถูกต้อง", 400],
    SLIP_NOT_FOUND: ["ไม่สามารถตรวจสอบไฟล์ที่อัปโหลดได้ กรุณาลองใหม่", 409],
  };
  const item = error.code === "22023" ? mapped[error.message ?? ""] : undefined;
  if (item) return apiErrorResponse(item[0], item[1], error.message ?? "INVALID_INPUT");
  return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
}

export async function submitPromptPayPayment(request: NextRequest, ids: Ids) {
  try {
    const currentUser = await getCurrentUser();
    if (!currentUser) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = currentUser.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.some((permission) => permission === "payment.submit" || permission === "payment.collect")) {
      return apiErrorResponse("ไม่มีสิทธิ์ส่งตรวจสอบ", 403, "FORBIDDEN");
    }
    if (!UUID.test(ids.bookingId) || !UUID.test(ids.paymentId)) {
      return apiErrorResponse("ข้อมูลรายการไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const contentLength = Number(request.headers.get("content-length") ?? 0);
    if (contentLength > PAYMENT_SLIP_MAX_BYTES + 64 * 1024) {
      return apiErrorResponse("ขนาดไฟล์ไม่ถูกต้อง", 400, "INVALID_FILE_SIZE");
    }
    let form: FormData;
    try {
      form = await request.formData();
    } catch {
      return apiErrorResponse("ข้อมูลแบบฟอร์มไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const notes = form.getAll("note");
    const files = form.getAll("file");
    if (notes.length > 1 || files.length > 1 || (notes.length && typeof notes[0] !== "string") ||
      (files.length && !(files[0] instanceof File))) {
      return apiErrorResponse("ข้อมูลแบบฟอร์มไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const note = typeof notes[0] === "string" ? notes[0].trim() || null : null;
    if (note && note.length > 1000) return apiErrorResponse("หมายเหตุยาวเกินไป", 400, "INVALID_INPUT");
    const file = files[0] instanceof File ? files[0] : null;
    let bytes: Uint8Array | null = null;
    if (file) {
      if (!PAYMENT_SLIP_ALLOWED_TYPES.some((type) => type === file.type)) {
        return apiErrorResponse("ชนิดไฟล์ไม่รองรับ", 400, "INVALID_FILE_TYPE");
      }
      if (file.size <= 0 || file.size > PAYMENT_SLIP_MAX_BYTES || !file.name.trim() || file.name.length > 255) {
        return apiErrorResponse("ขนาดหรือชื่อไฟล์ไม่ถูกต้อง", 400, "INVALID_FILE_SIZE");
      }
      bytes = new Uint8Array(await file.arrayBuffer());
      if (!matchesPaymentSlipSignature(bytes, file.type)) {
        return apiErrorResponse("เนื้อหาไฟล์ไม่ตรงกับชนิดไฟล์", 400, "INVALID_FILE_TYPE");
      }
    }
    const supabase = await createClient();
    const { data: preflight, error: prepareError } = await supabase.rpc("resident_prepare_promptpay_submission", {
      p_booking_id: ids.bookingId, p_payment_id: ids.paymentId, p_note: note,
    });
    if (prepareError) return submissionError(prepareError);
    if (!isRecord(preflight) || preflight.actorAuthId !== currentUser.user.id || preflight.sessionEpoch !== employee.sessionEpoch) {
      return apiErrorResponse("เซสชันหมดอายุ กรุณาเข้าสู่ระบบใหม่", 403, "FORBIDDEN");
    }

    // Generate an immutable object path only after authenticated preflight.
    // No client-supplied path, actor, epoch or storage metadata is accepted.
    let slip: { path: string; fileName: string; contentType: string; size: number } | null = null;
    if (file && bytes) {
      const path = `${ids.bookingId.toLowerCase()}/${ids.paymentId.toLowerCase()}/${crypto.randomUUID()}`;
      await uploadPaymentSlipObject({ objectPath: path, bytes, contentType: file.type });
      slip = { path, fileName: file.name, contentType: file.type, size: file.size };
    }

    // The server-only service client checks the actual private storage object
    // in the invoker RPC, which then rechecks the live actor, booking and balance.
    const admin = createAdminClient();
    const { data, error } = await admin.rpc("resident_finalize_promptpay_submission", {
      p_booking_id: ids.bookingId, p_payment_id: ids.paymentId,
      p_actor_auth_id: preflight.actorAuthId, p_session_epoch: preflight.sessionEpoch,
      p_note: note, p_slip: slip,
    });
    if (error) {
      // A definitive SQL rejection is a rolled-back transaction. Delete only
      // this request's new, successfully uploaded object; never remove evidence
      // on timeout/unknown response or on ambiguous result.
      if (slip && ["22023", "42501", "P0002", "23514"].includes(error.code)) {
        try { await removeNewPaymentSlipObject(slip.path); }
        catch { console.error("PromptPay new slip cleanup failed"); }
      }
      console.error("PromptPay submission RPC failed", error.code);
      return submissionError(error);
    }
    if (!isRecord(data) || data.id !== ids.paymentId.toLowerCase() || data.status !== "PENDING_VERIFICATION" ||
      data.method !== "PROMPTPAY_QR" || data.hasSlip !== Boolean(slip)) {
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ payment: data });
  } catch {
    // An upload may have succeeded before a network failure. Do not delete
    // a potentially attached slip; inspect the current payment before retrying.
    console.error("PromptPay submission failed");
    return apiErrorResponse("ส่งตรวจสอบไม่สำเร็จ กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
  }
}

const reviewErrors: Record<string, [string, number]> = {
  INVALID_STATUS_TRANSITION: ["สถานะรายการไม่อนุญาตให้ดำเนินการ", 409],
  HAS_REFUNDS: ["มีรายการคืนเงินแล้ว ไม่สามารถแก้การยืนยันได้", 409],
  NOTE_REQUIRED: ["กรุณาระบุเหตุผล", 400],
  INVALID_INPUT: ["ข้อมูลไม่ถูกต้อง", 400],
  INVALID_AMOUNT: ["จำนวนเงินไม่ถูกต้อง", 400],
  REQUEST_CONFLICT: ["คำขอนี้ถูกใช้แล้ว กรุณาตรวจสอบรายการล่าสุด", 409],
  CANCELLED: ["การจองถูกยกเลิกแล้ว กรุณาตรวจสอบกับเจ้าหน้าที่", 409],
  BOOKING_CLOSED: ["รายการจองนี้ปิดงานแล้ว ไม่สามารถเปลี่ยนยอดการชำระได้", 409],
  PAYMENT_RESERVED: ["ยอดคงเหลือไม่เพียงพอ กรุณาตรวจสอบรายการที่รอยืนยันและยอดโอนเงินจริง", 409],
  OVER_REFUND: ["ยอดคืนเกินยอดรับเงินที่ยังคืนได้", 409],
  REFUND_REQUEST_ID_REQUIRED: ["มีรายการคืนเงินเหมือนกันแล้ว กรุณาตรวจสอบก่อนส่งคำขอใหม่", 409],
};

function reviewRpcError(error: { code?: string; message?: string }) {
  if (error.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์ดำเนินการ", 403, "FORBIDDEN");
  if (error.code === "P0002") return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
  if (error.code === "22P02") return apiErrorResponse("ข้อมูลรายการไม่ถูกต้อง", 400, "INVALID_INPUT");
  const mapped = error.code === "22023" ? reviewErrors[error.message ?? ""] : undefined;
  if (mapped) return apiErrorResponse(mapped[0], mapped[1], error.message ?? "INVALID_INPUT");
  return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
}

async function reviewPromptPayPayment(request: NextRequest, ids: Ids, action: "verify" | "reject" | "unverify") {
  try {
    const user = await getCurrentUser();
    if (!user) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = user.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.includes("payment.verify")) {
      return apiErrorResponse("ไม่มีสิทธิ์ตรวจสอบรายการพร้อมเพย์", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const { note: raw, requestId: rawId } = parsed.body;
    if (!UUID.test(ids.bookingId) || !UUID.test(ids.paymentId) ||
      (raw !== undefined && raw !== null && typeof raw !== "string") ||
      (rawId !== undefined && rawId !== null && (typeof rawId !== "string" || !UUID.test(rawId)))) {
      return apiErrorResponse("ข้อมูลรายการไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const note = typeof raw === "string" ? raw.trim() || null : null;
    if (note && note.length > 1000) return apiErrorResponse("หมายเหตุยาวเกินไป", 400, "INVALID_INPUT");
    if (action === "reject" && !note) return apiErrorResponse("กรุณาระบุเหตุผล", 400, "NOTE_REQUIRED");
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_review_promptpay", {
      p_booking_id: ids.bookingId, p_payment_id: ids.paymentId, p_action: action, p_note: note,
      p_request_id: typeof rawId === "string" ? rawId : null,
    });
    if (error) return reviewRpcError(error);
    const target = action === "verify" ? "VERIFIED" : action === "reject" ? "REJECTED" : "PENDING_VERIFICATION";
    if (!isRecord(data) || data.id !== ids.paymentId.toLowerCase() || data.method !== "PROMPTPAY_QR" || data.status !== target) {
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ payment: data });
  } catch {
    console.error("PromptPay review RPC failed");
    return apiErrorResponse("ดำเนินการไม่สำเร็จ กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
  }
}

export function verifyPromptPayPayment(request: NextRequest, ids: Ids) {
  return reviewPromptPayPayment(request, ids, "verify");
}
export function rejectPromptPayPayment(request: NextRequest, ids: Ids) {
  return reviewPromptPayPayment(request, ids, "reject");
}
export function unverifyPromptPayPayment(request: NextRequest, ids: Ids) {
  return reviewPromptPayPayment(request, ids, "unverify");
}

export async function cancelPromptPayPayment(request: NextRequest, ids: Ids) {
  try {
    const currentUser = await getCurrentUser();
    if (!currentUser) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = currentUser.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.some((permission) => permission === "payment.cancel" || permission === "payment.collect")) {
      return apiErrorResponse("ไม่มีสิทธิ์ยกเลิกรายการพร้อมเพย์", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const raw = parsed.body.note;
    if (raw !== undefined && raw !== null && typeof raw !== "string") {
      return apiErrorResponse("หมายเหตุไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const note = typeof raw === "string" ? raw.trim() || null : null;
    if (note && note.length > 1000) return apiErrorResponse("หมายเหตุยาวเกินไป", 400, "INVALID_INPUT");
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_cancel_promptpay_request", {
      p_booking_id: ids.bookingId, p_payment_id: ids.paymentId, p_note: note,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์ยกเลิกรายการพร้อมเพย์", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
    if (error?.code === "22023" && error.message === "INVALID_STATUS_TRANSITION") {
      return apiErrorResponse("เปลี่ยนสถานะไม่ได้ หรือคำขอยกเลิกไม่ตรงกับเดิม", 409, "INVALID_TRANSITION");
    }
    if (error?.code === "22023" || error?.code === "22P02") {
      return apiErrorResponse("ข้อมูลยกเลิกไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    if (error || !isRecord(data) || data.id !== ids.paymentId ||
      data.status !== "CANCELLED" || data.method !== "PROMPTPAY_QR") {
      console.error("PromptPay cancellation RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ payment: data });
  } catch {
    console.error("PromptPay cancellation failed");
    return apiErrorResponse("ยกเลิกรายการไม่สำเร็จ กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
  }
}

export async function refundPromptPayPayment(request: NextRequest, ids: Ids) {
  try {
    const user = await getCurrentUser();
    if (!user) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = user.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.includes("payment.refund")) {
      return apiErrorResponse("ไม่มีสิทธิ์บันทึกรายการคืนเงิน", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const { amount: raw, reason: rawReason, requestId: rawId } = parsed.body;
    if (!UUID.test(ids.bookingId) || !UUID.test(ids.paymentId) ||
      (rawReason !== undefined && rawReason !== null && typeof rawReason !== "string") ||
      (rawId !== undefined && rawId !== null && (typeof rawId !== "string" || !UUID.test(rawId)))) {
      return apiErrorResponse("ข้อมูลรายการไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const amount = Number(raw);
    if ((typeof raw !== "number" && typeof raw !== "string") || !Number.isFinite(amount) || amount <= 0 ||
      amount > 99999999.99 || Math.abs(amount * 100 - Math.round(amount * 100)) > 0.00001) {
      return apiErrorResponse("ยอดคืนต้องมากกว่า 0 และไม่เกินสองทศนิยม", 400, "INVALID_AMOUNT");
    }
    const reason = typeof rawReason === "string" ? rawReason.trim() || null : null;
    if (reason && reason.length > 1000) return apiErrorResponse("เหตุผลยาวเกินไป", 400, "INVALID_INPUT");
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_refund_promptpay", {
      p_booking_id: ids.bookingId, p_payment_id: ids.paymentId, p_amount: Math.round(amount * 100) / 100,
      p_reason: reason, p_request_id: typeof rawId === "string" ? rawId : null,
    });
    if (error) return reviewRpcError(error);
    if (!isRecord(data) || !isRecord(data.payment) || !isRecord(data.refund) ||
      data.payment.id !== ids.paymentId.toLowerCase() || data.payment.method !== "PROMPTPAY_QR" ||
      !["PARTIALLY_REFUNDED", "REFUNDED"].includes(String(data.payment.status)) ||
      data.refund.amount !== Math.round(amount * 100) / 100 || typeof data.refund.id !== "string" ||
      (typeof rawId === "string" && data.refund.id !== rawId.toLowerCase())) {
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ payment: data.payment, refund: data.refund });
  } catch {
    console.error("PromptPay refund RPC failed");
    return apiErrorResponse("บันทึกคืนเงินไม่สำเร็จ กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
  }
}

export async function getPromptPaySlip(ids: Ids) {
  try {
    const currentUser = await getCurrentUser();
    if (!currentUser) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = currentUser.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.some((permission) => ["payment.view", "payment.verify", "payment.read", "payment.collect", "payment.create", "payment.submit"].includes(permission))) {
      return apiErrorResponse("ไม่มีสิทธิ์เปิดสลิป", 403, "FORBIDDEN");
    }
    const payment = await loadOwnedPayment(ids);
    if (!payment?.slipStoragePath || payment.method !== "PROMPTPAY_QR" ||
      payment.slipStorageBucket !== "payment-slips" ||
      !payment.slipStoragePath.startsWith(`${payment.bookingId}/${payment.id}/`)) {
      return apiErrorResponse("ไม่พบสลิป", 404, "NOT_FOUND");
    }
    const signedUrl = await createPaymentSlipSignedUrl(payment.slipStoragePath);
    return NextResponse.json({
      signedUrl,
      fileName: payment.slipFileName,
      contentType: payment.slipContentType,
    });
  } catch (error) {
    console.error("getPromptPaySlip failed", error);
    return apiErrorResponse("เปิดสลิปไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}

export async function getPromptPayQr(ids: Ids) {
  try {
    const user = await getCurrentUser();
    if (!user) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = user.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive ||
      !employee.role.permissions.some((permission) =>
        ["payment.view", "payment.create", "payment.receipt.print", "payment.read"].includes(permission))) {
      return apiErrorResponse("ไม่มีสิทธิ์เปิด QR", 403, "FORBIDDEN");
    }
    if (!UUID.test(ids.bookingId) || !UUID.test(ids.paymentId)) {
      return apiErrorResponse("ข้อมูลรายการไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const supabase = await createClient();
    const { data: eligible, error } = await supabase.rpc("resident_check_promptpay_qr", {
      p_booking_id: ids.bookingId, p_payment_ids: [ids.paymentId],
    });
    if (error) return reviewRpcError(error);
    if (eligible !== true) return apiErrorResponse("ไม่สามารถตรวจสอบยอด QR", 500, "INTERNAL_ERROR");
    const payment = await loadOwnedPayment(ids);
    if (!payment?.promptpayAccount) {
      return apiErrorResponse("ไม่พบข้อมูล QR", 404, "NOT_FOUND");
    }
    if (
      payment.status !== PaymentStatus.AWAITING_PAYMENT || payment.method !== "PROMPTPAY_QR"
    ) {
      return apiErrorResponse("สถานะนี้ไม่มี QR ที่ใช้งาน", 409, "INVALID_STATUS");
    }
    const booking = await prisma.booking.findUnique({ where: { id: ids.bookingId }, select: { status: true, closedAt: true } });
    if (!booking || booking.status === "CANCELLED" || booking.closedAt) {
      return apiErrorResponse("รายการจองนี้ไม่สามารถรับเงินเพิ่มได้", 409, "BOOKING_CLOSED");
    }
    const account = payment.promptpayAccount;
    // Legacy receipts lack a version; only reprint when the account has not been edited since creation.
    if (!account.isActive || (payment.promptpayAccountVersion
      ? account.updatedAt.getTime() !== payment.promptpayAccountVersion.getTime()
      : account.updatedAt > payment.createdAt) ||
      account.accountName !== payment.promptpayAccountNameSnapshot ||
      maskPromptPayIdentifier(account.identifier, account.idType) !== payment.promptpayIdentifierMasked) {
      return apiErrorResponse("บัญชีผู้รับมีการเปลี่ยนแปลง ไม่สามารถเปิด QR เดิมได้", 409, "ACCOUNT_CHANGED");
    }
    const qr = await buildPromptPayQrDataUrl({
      identifier: payment.promptpayAccount.identifier,
      idType: payment.promptpayAccount.idType,
      amount: Number(payment.amount),
    });
    return NextResponse.json({
      dataUrl: qr.dataUrl,
      amount: Number(payment.amount),
      accountName: payment.promptpayAccountNameSnapshot,
      identifierMasked: payment.promptpayIdentifierMasked,
      paymentNumber: payment.paymentNumber,
      bookingId: payment.bookingId,
    });
  } catch (error) {
    console.error("getPromptPayQr failed", error);
    return apiErrorResponse("สร้าง QR ไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
