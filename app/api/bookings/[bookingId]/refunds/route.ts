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
    const authorization = await authorizeCurrentUser("payment.refund");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์คืนเงิน", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;
    const issues: ValidationIssue[] = [];
    const amount = Number(parsed.body.amount);
    const channelId = typeof parsed.body.channelId === "string" ? parsed.body.channelId.trim() : "";
    const requestId = parsed.body.requestId;
    if ((typeof parsed.body.amount !== "number" && typeof parsed.body.amount !== "string") ||
      !Number.isFinite(amount) || amount <= 0 || amount > 99999999.99 ||
      Math.abs(amount * 100 - Math.round(amount * 100)) > 0.00001) {
      issues.push({ path: "amount", message: "Invalid refund amount" });
    }
    if (!channelId) issues.push({ path: "channelId", message: "Refund channel id is required" });
    if (requestId !== undefined && (typeof requestId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(requestId))) {
      issues.push({ path: "requestId", message: "Invalid refund request id" });
    }
    if (issues.length) return validationErrorResponse("กรุณาระบุจำนวนเงินคืนและช่องทางให้ถูกต้อง", issues);
    const rounded = Math.round(amount * 100) / 100;
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_refund_cancelled_booking", {
      p_booking_id: bookingId, p_amount: rounded, p_channel_id: channelId, p_request_id: requestId ?? null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์คืนเงิน", 403, "FORBIDDEN");
    if (error?.code === "22P02") return apiErrorResponse("ข้อมูลการคืนเงินไม่ถูกต้อง", 400, "INVALID_INPUT");
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error || !isRecord(data) || typeof data.id !== "string" || data.amount !== rounded ||
      (typeof requestId === "string" && data.id.toLowerCase() !== requestId.toLowerCase())) {
      console.error("Cancellation refund RPC failed", error?.code);
      return apiErrorResponse("บันทึกคืนเงินไม่สำเร็จ กรุณาตรวจสอบประวัติก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ id: data.id, amount: data.amount }, { status: 201 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const errors: Record<string, [string, number]> = {
      NOT_FOUND: ["ไม่พบรายการจอง", 404],
      NOT_CANCELLED: ["คืนเงินได้เฉพาะรายการที่ยกเลิกแล้ว", 409],
      CHANNEL_NOT_FOUND: ["ไม่พบช่องทางคืนเงิน", 400],
      OVER_REFUND: ["จำนวนเงินคืนต้องไม่เกินยอดรับชำระแบบบันทึกเองที่ยังไม่ได้คืน", 400],
      INVALID_AMOUNT: ["จำนวนเงินต้องมากกว่า 0 และไม่เกินสองตำแหน่งทศนิยม", 400],
      REQUEST_CONFLICT: ["คำขอคืนเงินนี้เคยถูกใช้แล้ว กรุณาตรวจสอบประวัติก่อนบันทึกใหม่", 409],
    };
    if (errors[message]) return apiErrorResponse(errors[message][0], errors[message][1], message);
    console.error("POST refund failed", error);
    return apiErrorResponse("บันทึกคืนเงินไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
