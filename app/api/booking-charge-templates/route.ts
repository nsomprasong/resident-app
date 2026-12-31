import { NextRequest, NextResponse } from "next/server";

import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import {
  parseBookingChargeTemplateInput,
  serializeBookingChargeTemplate,
} from "@/lib/bookings/charge-templates";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";

export async function GET(request: NextRequest) {
  try {
    const activeOnly = request.nextUrl.searchParams.get("active") !== "false";
    const rows = await prisma.bookingChargeTemplate.findMany({
      where: activeOnly ? { isActive: true } : undefined,
      orderBy: [{ sortOrder: "asc" }, { name: "asc" }],
    });
    return NextResponse.json(rows.map(serializeBookingChargeTemplate));
  } catch (error) {
    console.error("GET /api/booking-charge-templates failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดรายการค่าใช้จ่ายที่บันทึกไว้ได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

/** Upsert template by name — saves price for reuse on next booking. */
export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseBookingChargeTemplateInput(parsed.body);
    if (!validated.ok) {
      return validationErrorResponse(
        "ข้อมูลรายการค่าใช้จ่ายไม่ถูกต้อง",
        validated.issues,
      );
    }

    const result = await mutateMaster("charge_template", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.bookingChargeTemplate.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeBookingChargeTemplate(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/booking-charge-templates failed", error);
    return apiErrorResponse(
      "ไม่สามารถบันทึกราคาค่าใช้จ่ายได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
