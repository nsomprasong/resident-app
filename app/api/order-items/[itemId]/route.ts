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
  { params }: { params: Promise<{ itemId: string }> },
) {
  try {
    const { itemId } = await params;
    const authorization = await authorizeCurrentUser("order.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์แก้ไขรายการอาหาร", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const quantityValue = parsed.body.quantity;
    const isExtraValue = parsed.body.isExtra;
    const hasQuantity = quantityValue !== undefined;
    const hasIsExtra = isExtraValue !== undefined;

    if (!hasQuantity && !hasIsExtra) {
      issues.push({
        path: "body",
        message: "quantity or isExtra is required",
      });
    }

    if (hasQuantity) {
      if (
        typeof quantityValue !== "number" ||
        !Number.isInteger(quantityValue) ||
        quantityValue < 0 || quantityValue > 2147483647
      ) {
        issues.push({
          path: "quantity",
          message: "Quantity must be a non-negative integer",
        });
      }
    }

    if (hasIsExtra && typeof isExtraValue !== "boolean") {
      issues.push({
        path: "isExtra",
        message: "isExtra must be boolean",
      });
    }

    if (issues.length) {
      return validationErrorResponse("ข้อมูลรายการอาหารไม่ถูกต้อง", issues);
    }

    const quantity = hasQuantity ? (quantityValue as number) : undefined;
    const requestedIsExtra = hasIsExtra
      ? (isExtraValue as boolean)
      : undefined;

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_update_pending_order_item", {
      p_item_id: itemId,
      p_quantity: quantity ?? null,
      p_is_extra: requestedIsExtra ?? null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขรายการอาหาร", 403, "FORBIDDEN");
    if (error?.code === "22023" || error?.code === "P0002") throw new Error(error.message);
    if (error?.code === "22P02" || error?.code === "22003") throw new Error("INVALID_INPUT");
    if (error || !isRecord(data) || data.id !== itemId.toLowerCase() || typeof data.quantity !== "number" ||
      typeof data.deleted !== "boolean" || typeof data.isExtra !== "boolean" || typeof data.orderId !== "string" || typeof data.productName !== "string") {
      console.error("Order item RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันการแก้ไขรายการอาหาร กรุณาโหลดข้อมูลใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json(data);
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    if (message === "NOT_FOUND") {
      return apiErrorResponse("ไม่พบรายการอาหาร", 404, "NOT_FOUND");
    }
    if (message === "BOOKING_CLOSED") {
      return apiErrorResponse(
        "ไม่สามารถแก้ไขรายการของงานที่ปิดแล้ว",
        400,
        "BOOKING_CLOSED",
      );
    }
    if (message === "INVALID_INPUT") return apiErrorResponse("ข้อมูลรายการอาหารไม่ถูกต้อง", 400, message);
    if (message === "ORDER_CHANGED") return apiErrorResponse("ออเดอร์ถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่", 409, message);
    if (message === "PAYMENT_RESERVED") return apiErrorResponse("ไม่สามารถลดยอดต่ำกว่ายอด QR ที่รอชำระหรือตรวจสอบได้", 409, message);
    if (message === "ORDER_LOCKED") {
      return apiErrorResponse(
        "ออเดอร์นี้เริ่มทำครัวแล้ว แก้ไขไม่ได้",
        409,
        "ORDER_LOCKED",
      );
    }
    console.error("PATCH /api/order-items/[itemId] failed", error);
    return apiErrorResponse(
      "ไม่สามารถอัปเดตรายการอาหารได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
