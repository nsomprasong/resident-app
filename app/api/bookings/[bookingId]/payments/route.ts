import { PaymentMethod } from "@/generated/prisma/client";
import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
  type ValidationIssue,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { NextRequest, NextResponse } from "next/server";

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ bookingId: string }> },
) {
  try {
    const { bookingId } = await params;
    const authorization = await authorizeCurrentUser("payment.collect");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์รับชำระเงิน", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const amount = Number(parsed.body.amount);
    const methodValue = parsed.body.method;
    const channelId =
      typeof parsed.body.channelId === "string"
        ? parsed.body.channelId.trim()
        : undefined;
    const reference =
      typeof parsed.body.reference === "string"
        ? parsed.body.reference.trim()
        : undefined;

    const requestId = parsed.body.requestId;
    if (requestId !== undefined && (typeof requestId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(requestId))) {
      issues.push({ path: "requestId", message: "Invalid payment request id" });
    }

    if ((typeof parsed.body.amount !== "number" && typeof parsed.body.amount !== "string") ||
      !Number.isFinite(amount) || amount <= 0 || amount > 99999999.99 ||
      Math.abs(amount * 100 - Math.round(amount * 100)) > 0.00001) {
      issues.push({ path: "amount", message: "Payment amount must be greater than 0" });
    }
    if (
      methodValue !== undefined &&
      (typeof methodValue !== "string" ||
        !Object.values(PaymentMethod).includes(methodValue as PaymentMethod))
    ) {
      issues.push({ path: "method", message: "Payment method is invalid" });
    }
    if (parsed.body.channelId !== undefined && !channelId) {
      issues.push({ path: "channelId", message: "Payment channel id must be a string" });
    }
    if (parsed.body.reference !== undefined && typeof parsed.body.reference !== "string") {
      issues.push({ path: "reference", message: "Payment reference must be a string" });
    }
    if (issues.length)
      return validationErrorResponse(
        "กรุณาระบุจำนวนเงินมากกว่า 0 บาท",
        issues,
      );

    const method = methodValue ? (methodValue as PaymentMethod) : PaymentMethod.TRANSFER;
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_collect_booking_payment", {
      p_booking_id: bookingId,
      p_amount: Math.round(amount * 100) / 100,
      p_method: method,
      p_channel_id: channelId ?? null,
      p_reference: reference ?? null,
      p_request_id: requestId ?? null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์รับชำระเงิน", 403, "FORBIDDEN");
    if (error?.code === "22P02") return apiErrorResponse("ข้อมูลการชำระเงินไม่ถูกต้อง", 400, "INVALID_INPUT");
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error) {
      console.error("Payment collection RPC failed", error.code);
      return apiErrorResponse("ไม่สามารถบันทึกการชำระเงินได้", 500, "INTERNAL_ERROR");
    }
    const payment: unknown = data;
    if (!isRecord(payment) || typeof payment.id !== "string" || payment.status !== "PAID"
      || typeof payment.amount !== "number" || payment.amount !== Math.round(amount * 100) / 100
      || (typeof requestId === "string" && payment.id.toLowerCase() !== requestId.toLowerCase())
      || typeof payment.cancelledUnfinishedOrders !== "number") {
      return apiErrorResponse("ไม่สามารถยืนยันผลการบันทึก กรุณาตรวจสอบประวัติการรับเงิน", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json(payment, { status: 201 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const errors: Record<string, [string, number]> = {
      NOT_FOUND: ["ไม่พบรายการจอง", 404],
      CHANNEL_NOT_FOUND: ["ไม่พบช่องทางรับชำระ", 400],
      CANCELLED: ["ไม่สามารถรับเงินจากรายการที่ยกเลิกแล้ว", 409],
      ALREADY_PAID: ["รายการนี้ชำระครบแล้ว", 409],
      OVERPAY: ["จำนวนเงินต้องไม่เกินยอดคงเหลือ", 400],
      INVALID_AMOUNT: ["จำนวนเงินต้องมากกว่า 0 และไม่เกินสองตำแหน่งทศนิยม", 400],
      INVALID_METHOD: ["ช่องทางการชำระเงินไม่ถูกต้อง", 400],
      BOOKING_CLOSED: ["รายการจองนี้ปิดงานแล้ว", 409],
      PAYMENT_PENDING: ["มียอดที่จองไว้จาก QR รอชำระหรือรอตรวจสอบ กรุณาตรวจสอบและยกเลิกเฉพาะ QR ที่ไม่ได้ใช้ก่อนรับเงินเพิ่ม", 409],
      REQUEST_CONFLICT: ["คำขอรับเงินนี้เคยถูกใช้แล้ว กรุณาตรวจประวัติการรับเงินก่อนบันทึกใหม่", 409],
    };
    if (errors[message])
      return apiErrorResponse(errors[message][0], errors[message][1], message);
    console.error("POST payment failed", error);
    return apiErrorResponse(
      "ไม่สามารถบันทึกการชำระเงินได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
