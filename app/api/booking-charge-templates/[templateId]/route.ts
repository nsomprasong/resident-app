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

type RouteContext = {
  params: Promise<{ templateId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { templateId } = await context.params;
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const existing = await prisma.bookingChargeTemplate.findUnique({
      where: { id: templateId },
    });
    if (!existing) {
      return apiErrorResponse("ไม่พบรายการค่าใช้จ่าย", 404, "NOT_FOUND");
    }

    const validated = parseBookingChargeTemplateInput({
      name:
        parsed.body.name === undefined ? existing.name : parsed.body.name,
      type:
        parsed.body.type === undefined ? existing.type : parsed.body.type,
      defaultAmount:
        parsed.body.defaultAmount === undefined &&
        parsed.body.amount === undefined
          ? Number(existing.defaultAmount)
          : (parsed.body.defaultAmount ?? parsed.body.amount),
      isActive:
        parsed.body.isActive === undefined
          ? existing.isActive
          : parsed.body.isActive,
    });
    if (!validated.ok) {
      return validationErrorResponse(
        "ข้อมูลรายการค่าใช้จ่ายไม่ถูกต้อง",
        validated.issues,
      );
    }

    const result = await mutateMaster("charge_template", "update", templateId, {
      ...(parsed.body.name !== undefined ? { name: validated.data.name } : {}),
      ...(parsed.body.type !== undefined ? { type: validated.data.type } : {}),
      ...(parsed.body.defaultAmount !== undefined || parsed.body.amount !== undefined ? { defaultAmount: validated.data.defaultAmount } : {}),
      ...(parsed.body.isActive !== undefined ? { isActive: validated.data.isActive } : {}),
    });
    if (!result.ok) return result.response;
    const saved = await prisma.bookingChargeTemplate.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeBookingChargeTemplate(saved));
  } catch (error) {
    console.error("PATCH /api/booking-charge-templates/[id] failed", error);
    return apiErrorResponse(
      "ไม่สามารถแก้ไขรายการค่าใช้จ่ายได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function DELETE(_request: NextRequest, context: RouteContext) {
  try {
    const { templateId } = await context.params;
    const result = await mutateMaster("charge_template", "delete", templateId, {});
    if (!result.ok) return result.response;
    return NextResponse.json({ success: true });
  } catch (error) {
    console.error("DELETE /api/booking-charge-templates/[id] failed", error);
    return apiErrorResponse(
      "ไม่สามารถลบรายการค่าใช้จ่ายได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
