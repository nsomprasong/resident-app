import { OrderStatus } from "@/generated/prisma/client";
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

export async function PATCH(
  request: NextRequest,
  { params }: { params: Promise<{ orderId: string }> },
) {
  try {
    const { orderId } = await params;
    const authorization = await authorizeCurrentUser("order.kitchen");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์ดำเนินงานครัว", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const statusValue = parsed.body.status;

    if (
      typeof statusValue !== "string" ||
      !Object.values(OrderStatus).includes(statusValue as OrderStatus)
    ) {
      issues.push({ path: "status", message: "Order status is invalid" });
    }

    if (issues.length) {
      return validationErrorResponse("สถานะออเดอร์ไม่ถูกต้อง", issues);
    }

    const nextStatus = statusValue as OrderStatus;
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_change_order_kitchen_status", {
      p_order_id: orderId, p_status: nextStatus,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์ดำเนินงานครัว", 403, "FORBIDDEN");
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error?.code === "22P02") throw new Error("INVALID_INPUT");
    if (error || !isRecord(data) || data.id !== orderId.toLowerCase() || data.status !== nextStatus || typeof data.number !== "string") {
      console.error("Kitchen status RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันสถานะออเดอร์ กรุณาโหลดข้อมูลใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json(data);
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    if (message === "NOT_FOUND") {
      return apiErrorResponse("ไม่พบออเดอร์", 404, "NOT_FOUND");
    }
    if (message === "INVALID_INPUT") return apiErrorResponse("ข้อมูลออเดอร์ไม่ถูกต้อง", 400, "INVALID_INPUT");
    if (message === "BOOKING_CLOSED") return apiErrorResponse("รายการจองนี้ปิดหรือยกเลิกแล้ว", 409, "BOOKING_CLOSED");
    if (message === "ORDER_CHANGED") return apiErrorResponse("ออเดอร์ถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่", 409, "ORDER_CHANGED");
    if (message === "INVALID_TRANSITION") {
      return apiErrorResponse(
        "ไม่สามารถเปลี่ยนสถานะออเดอร์ได้",
        409,
        "INVALID_TRANSITION",
      );
    }

    console.error("PATCH /api/orders/[orderId] failed", error);
    return apiErrorResponse(
      "ไม่สามารถอัปเดตสถานะออเดอร์ได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
