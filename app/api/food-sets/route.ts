import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import {
  foodSetInclude,
  parseFoodSetInput,
  serializeFoodSet,
} from "@/lib/settings/food-sets";
import { NextRequest, NextResponse } from "next/server";

export async function GET(request: NextRequest) {
  try {
    const activeOnly = request.nextUrl.searchParams.get("active") !== "false";
    const foodSets = await prisma.foodSet.findMany({
      where: activeOnly ? { isActive: true } : undefined,
      include: foodSetInclude,
      orderBy: [{ name: "asc" }],
    });
    return NextResponse.json(foodSets.map(serializeFoodSet));
  } catch (error) {
    console.error("GET /api/food-sets failed", error);
    return apiErrorResponse("ไม่สามารถโหลดชุดอาหารได้", 500, "INTERNAL_ERROR");
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseFoodSetInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลชุดอาหาร", validated.issues);
    }

    const result = await mutateMaster("food_set", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.foodSet.findUnique({ where: { id: result.id }, include: foodSetInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeFoodSet(saved), { status: 201 });
  } catch (error) {
    console.error("POST /api/food-sets failed", error);
    return apiErrorResponse("สร้างชุดอาหารไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
