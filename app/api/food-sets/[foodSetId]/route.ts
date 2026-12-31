import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import {
  foodSetInclude,
  isUuid,
  parseFoodSetInput,
  serializeFoodSet,
} from "@/lib/settings/food-sets";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ foodSetId: string }>;
};

export async function GET(_request: NextRequest, context: RouteContext) {
  try {
    const { foodSetId } = await context.params;
    if (!isUuid(foodSetId)) {
      return apiErrorResponse("ไม่พบชุดอาหาร", 404, "NOT_FOUND");
    }

    const foodSet = await prisma.foodSet.findUnique({
      where: { id: foodSetId },
      include: foodSetInclude,
    });
    if (!foodSet) {
      return apiErrorResponse("ไม่พบชุดอาหาร", 404, "NOT_FOUND");
    }

    return NextResponse.json(serializeFoodSet(foodSet));
  } catch (error) {
    console.error("GET /api/food-sets/[foodSetId] failed", error);
    return apiErrorResponse("ไม่สามารถโหลดชุดอาหารได้", 500, "INTERNAL_ERROR");
  }
}

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { foodSetId } = await context.params;
    if (!isUuid(foodSetId)) {
      return apiErrorResponse("ไม่พบชุดอาหาร", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseFoodSetInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลชุดอาหาร", validated.issues);
    }

    const result = await mutateMaster("food_set", "update", foodSetId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.foodSet.findUnique({ where: { id: result.id }, include: foodSetInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeFoodSet(saved));
  } catch (error) {
    console.error("PATCH /api/food-sets/[foodSetId] failed", error);
    return apiErrorResponse("อัปเดตชุดอาหารไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}

export async function DELETE(_request: NextRequest, context: RouteContext) {
  try {
    const { foodSetId } = await context.params;
    if (!isUuid(foodSetId)) {
      return apiErrorResponse("ไม่พบชุดอาหาร", 404, "NOT_FOUND");
    }

    const result = await mutateMaster("food_set", "delete", foodSetId, {});
    if (!result.ok) return result.response;
    return NextResponse.json({ ok: true });
  } catch (error) {
    console.error("DELETE /api/food-sets/[foodSetId] failed", error);
    return apiErrorResponse("ลบชุดอาหารไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
