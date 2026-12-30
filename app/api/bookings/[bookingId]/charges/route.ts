import { NextRequest, NextResponse } from "next/server";

import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { parseBookingExtraCharges } from "@/lib/bookings/extra-charges";

type RouteContext = {
  params: Promise<{ bookingId: string }>;
};

export async function POST(request: NextRequest, context: RouteContext) {
  try {
    const { bookingId } = await context.params;
    const authorization = await authorizeCurrentUser("booking.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์เพิ่มค่าใช้จ่าย", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const chargesRaw =
      parsed.body.charges !== undefined
        ? parsed.body.charges
        : parsed.body.extraCharges;
    const validated = parseBookingExtraCharges(chargesRaw, "charges");
    if (!validated.ok) {
      return validationErrorResponse(
        "ข้อมูลค่าใช้จ่ายไม่ถูกต้อง",
        validated.issues,
      );
    }
    if (!validated.charges.length) {
      return validationErrorResponse("กรุณาเพิ่มค่าใช้จ่ายอย่างน้อย 1 รายการ", [
        { path: "charges", message: "At least one charge is required" },
      ]);
    }

    const requestId = parsed.body.requestId;
    if (requestId !== undefined && (typeof requestId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(requestId))) {
      return apiErrorResponse("ข้อมูลคำขอไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    if (validated.charges.length > 200 || validated.charges.some((charge) =>
      charge.description.length > 1000 || charge.amount > 99999999.99 ||
      Math.abs(charge.amount * 100 - Math.round(charge.amount * 100)) > 0.00001)) {
      return apiErrorResponse("ค่าใช้จ่ายต้องมีจำนวนเงินไม่เกินสองทศนิยมและรายละเอียดที่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_add_booking_charges", {
      p_booking_id: bookingId,
      p_charges: validated.charges.map((charge) => ({
        ...charge, amount: Math.round(charge.amount * 100) / 100,
      })),
      p_request_id: requestId ?? null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์เพิ่มค่าใช้จ่าย", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบรายการจอง", 404, "NOT_FOUND");
    if (error?.code === "22023" || error?.code === "22P02" || error?.code === "22003") {
      if (error.message === "BOOKING_CLOSED") return apiErrorResponse("รายการจองนี้ปิดแล้ว", 400, "BOOKING_CLOSED");
      if (error.message === "REQUEST_CONFLICT") return apiErrorResponse("คำขอนี้ถูกใช้แล้ว กรุณาตรวจสอบค่าใช้จ่ายเดิมก่อนลองใหม่", 409, "REQUEST_CONFLICT");
      return apiErrorResponse("ข้อมูลค่าใช้จ่ายไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    if (error || !isRecord(data) || data.success !== true || data.created !== validated.charges.length) {
      console.error("Booking charge RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาตรวจสอบรายการก่อนลองใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ success: true, created: data.created }, { status: 201 });
  } catch (error) {
    console.error("POST /api/bookings/[bookingId]/charges failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถเพิ่มค่าใช้จ่ายได้" },
      { status: 500 },
    );
  }
}
