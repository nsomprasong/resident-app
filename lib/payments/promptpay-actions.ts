import {
  PaymentStatus,
  type PaymentStatus as PaymentStatusEnum,
} from "@/generated/prisma/client";
import {
  apiErrorResponse,
  readJsonObject,
  isRecord,
} from "@/lib/api/validation";
import { recordAuditLog } from "@/lib/audit/audit-log";
import { getCurrentUser } from "@/lib/auth/current-user";
import { acquireBookingFinancialLock } from "@/lib/payments/financial-locks";
import {
  assertPaymentTransition,
  recordPaymentStatusHistory,
  serializePaymentListItem,
} from "@/lib/payments/promptpay-workflow";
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

async function transitionPayment(
  ids: Ids,
  toStatus: PaymentStatusEnum,
  options: {
    auditAction: string;
    note?: string | null;
    requireNote?: boolean;
    extraData?: Record<string, unknown>;
  },
) {
  try {
    const currentUser = await getCurrentUser();
    if (options.requireNote && !options.note?.trim()) {
      return apiErrorResponse("กรุณาระบุเหตุผล", 400, "NOTE_REQUIRED");
    }

    const payment = await prisma.$transaction(async (tx) => {
      await acquireBookingFinancialLock(tx, ids.bookingId);
      const existing = await tx.payment.findFirst({
        where: { id: ids.paymentId, bookingId: ids.bookingId },
      });
      if (!existing) throw new Error("NOT_FOUND");
      assertPaymentTransition(existing.status, toStatus);

      const updated = await tx.payment.update({
        where: { id: existing.id },
        data: {
          status: toStatus,
          note: options.note?.trim() || existing.note,
          ...(toStatus === PaymentStatus.VERIFIED
            ? {
                verifiedAt: new Date(),
                verifiedById: currentUser?.employee?.id,
                paidAt: new Date(),
              }
            : {}),
          ...(toStatus === PaymentStatus.CANCELLED
            ? {
                cancelledAt: new Date(),
                cancelReason: options.note?.trim() || null,
              }
            : {}),
          ...(options.extraData ?? {}),
        },
        select: paymentSelect,
      });

      await recordPaymentStatusHistory(tx, {
        paymentId: existing.id,
        fromStatus: existing.status,
        toStatus,
        note: options.note ?? null,
        actorId: currentUser?.employee?.id,
      });

      return updated;
    });

    await recordAuditLog({
      actor: {
        employeeId: currentUser?.employee?.id,
        authUserId: currentUser?.user.id,
      },
      action: options.auditAction,
      entityType: "PAYMENT",
      entityId: payment.id,
      metadata: { bookingId: ids.bookingId, toStatus, note: options.note },
    });

    return NextResponse.json({ payment: serializePaymentListItem(payment) });
  } catch (error) {
    if (error instanceof Error) {
      if (error.message === "NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
      }
      if (error.message === "INVALID_STATUS_TRANSITION") {
        return apiErrorResponse("เปลี่ยนสถานะไม่ได้", 409, "INVALID_TRANSITION");
      }
    }
    console.error(options.auditAction, error);
    return apiErrorResponse("ดำเนินการไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}

export async function verifyPromptPayPayment(request: NextRequest, ids: Ids) {
  const parsed = await readJsonObject(request);
  const note =
    parsed.ok && typeof parsed.body.note === "string"
      ? parsed.body.note
      : null;
  return transitionPayment(ids, PaymentStatus.VERIFIED, {
    auditAction: "PROMPTPAY_PAYMENT_VERIFIED",
    note,
  });
}

export async function rejectPromptPayPayment(request: NextRequest, ids: Ids) {
  const parsed = await readJsonObject(request);
  if (!parsed.ok) return parsed.response;
  const note =
    typeof parsed.body.note === "string" ? parsed.body.note.trim() : "";
  return transitionPayment(ids, PaymentStatus.REJECTED, {
    auditAction: "PROMPTPAY_PAYMENT_REJECTED",
    note,
    requireNote: true,
  });
}

/** Undo a mistaken verify — back to pending review (not counted as paid). */
export async function unverifyPromptPayPayment(request: NextRequest, ids: Ids) {
  try {
    const currentUser = await getCurrentUser();
    const parsed = await readJsonObject(request);
    const note =
      parsed.ok && typeof parsed.body.note === "string"
        ? parsed.body.note.trim()
        : "";

    const payment = await prisma.$transaction(async (tx) => {
      await acquireBookingFinancialLock(tx, ids.bookingId);
      const existing = await tx.payment.findFirst({
        where: { id: ids.paymentId, bookingId: ids.bookingId },
        include: { refunds: { select: { id: true } } },
      });
      if (!existing) throw new Error("NOT_FOUND");
      if (existing.status !== PaymentStatus.VERIFIED) {
        throw new Error("INVALID_STATUS_TRANSITION");
      }
      if (existing.refunds.length > 0) {
        throw new Error("HAS_REFUNDS");
      }
      assertPaymentTransition(
        existing.status,
        PaymentStatus.PENDING_VERIFICATION,
      );

      const updated = await tx.payment.update({
        where: { id: existing.id },
        data: {
          status: PaymentStatus.PENDING_VERIFICATION,
          verifiedAt: null,
          verifiedById: null,
          paidAt: null,
          note: note || existing.note,
        },
        select: paymentSelect,
      });

      await recordPaymentStatusHistory(tx, {
        paymentId: existing.id,
        fromStatus: existing.status,
        toStatus: PaymentStatus.PENDING_VERIFICATION,
        note: note || "ยกเลิกการยืนยัน",
        actorId: currentUser?.employee?.id,
      });

      return updated;
    });

    await recordAuditLog({
      actor: {
        employeeId: currentUser?.employee?.id,
        authUserId: currentUser?.user.id,
      },
      action: "PROMPTPAY_PAYMENT_UNVERIFIED",
      entityType: "PAYMENT",
      entityId: payment.id,
      metadata: { bookingId: ids.bookingId, note: note || null },
    });

    return NextResponse.json({ payment: serializePaymentListItem(payment) });
  } catch (error) {
    if (error instanceof Error) {
      if (error.message === "NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
      }
      if (error.message === "INVALID_STATUS_TRANSITION") {
        return apiErrorResponse(
          "รายการนี้ยังไม่ได้ยืนยัน หรือแก้กลับไม่ได้",
          409,
          "INVALID_TRANSITION",
        );
      }
      if (error.message === "HAS_REFUNDS") {
        return apiErrorResponse(
          "มีการคืนเงินแล้ว แก้กลับการยืนยันไม่ได้",
          409,
          "HAS_REFUNDS",
        );
      }
    }
    console.error("unverifyPromptPayPayment failed", error);
    return apiErrorResponse("แก้กลับการยืนยันไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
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
    const currentUser = await getCurrentUser();
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const amount = Number(parsed.body.amount);
    const reason =
      typeof parsed.body.reason === "string" ? parsed.body.reason.trim() : "";
    if (!Number.isFinite(amount) || amount <= 0) {
      return apiErrorResponse("ยอดคืนต้องมากกว่า 0", 400, "INVALID_AMOUNT");
    }

    const result = await prisma.$transaction(async (tx) => {
      await acquireBookingFinancialLock(tx, ids.bookingId);
      const existing = await tx.payment.findFirst({
        where: { id: ids.paymentId, bookingId: ids.bookingId },
        include: { refunds: true },
      });
      if (!existing) throw new Error("NOT_FOUND");
      if (
        existing.status !== PaymentStatus.VERIFIED &&
        existing.status !== PaymentStatus.PARTIALLY_REFUNDED
      ) {
        throw new Error("INVALID_STATUS_TRANSITION");
      }
      const refundedSoFar = existing.refunds.reduce(
        (sum, item) => sum + Number(item.amount),
        0,
      );
      const remaining = Number(existing.amount) - refundedSoFar;
      if (amount > remaining) throw new Error("OVER_REFUND");

      const refund = await tx.paymentRefund.create({
        data: {
          paymentId: existing.id,
          bookingId: ids.bookingId,
          amount,
          reason: reason || null,
          createdById: currentUser?.employee?.id,
        },
      });

      const nextStatus =
        amount === remaining
          ? PaymentStatus.REFUNDED
          : PaymentStatus.PARTIALLY_REFUNDED;
      assertPaymentTransition(existing.status, nextStatus);

      const payment = await tx.payment.update({
        where: { id: existing.id },
        data: { status: nextStatus },
        select: paymentSelect,
      });

      await recordPaymentStatusHistory(tx, {
        paymentId: existing.id,
        fromStatus: existing.status,
        toStatus: nextStatus,
        note: reason || null,
        actorId: currentUser?.employee?.id,
      });

      return { payment, refund };
    });

    await recordAuditLog({
      actor: {
        employeeId: currentUser?.employee?.id,
        authUserId: currentUser?.user.id,
      },
      action: "PROMPTPAY_PAYMENT_REFUNDED",
      entityType: "PAYMENT",
      entityId: result.payment.id,
      metadata: {
        bookingId: ids.bookingId,
        amount,
        refundId: result.refund.id,
      },
    });

    return NextResponse.json({
      payment: serializePaymentListItem(result.payment),
      refund: {
        id: result.refund.id,
        amount: Number(result.refund.amount),
        reason: result.refund.reason,
      },
    });
  } catch (error) {
    if (error instanceof Error) {
      if (error.message === "NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการชำระเงิน", 404, "NOT_FOUND");
      }
      if (error.message === "INVALID_STATUS_TRANSITION") {
        return apiErrorResponse("คืนเงินในสถานะนี้ไม่ได้", 409, "INVALID_TRANSITION");
      }
      if (error.message === "OVER_REFUND") {
        return apiErrorResponse("ยอดคืนเกินยอดที่ยืนยันแล้ว", 409, "OVER_REFUND");
      }
    }
    console.error("refundPromptPayPayment failed", error);
    return apiErrorResponse("บันทึกคืนเงินไม่สำเร็จ", 500, "INTERNAL_ERROR");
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
    const payment = await loadOwnedPayment(ids);
    if (!payment?.promptpayAccount) {
      return apiErrorResponse("ไม่พบข้อมูล QR", 404, "NOT_FOUND");
    }
    if (
      payment.status !== PaymentStatus.AWAITING_PAYMENT &&
      payment.status !== PaymentStatus.PENDING_VERIFICATION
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
