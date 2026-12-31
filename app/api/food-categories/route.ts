import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  parseFoodCategoryInput,
  serializeFoodCategory,
} from "@/lib/settings/food-categories";
import { NextRequest, NextResponse } from "next/server";

export async function GET(request: NextRequest) {
  try {
    const activeOnly =
      request.nextUrl.searchParams.get("active") !== "false";
    const categories = await prisma.foodCategory.findMany({
      where: activeOnly ? { isActive: true } : undefined,
      orderBy: [{ name: "asc" }],
    });
    return NextResponse.json(categories.map(serializeFoodCategory));
  } catch (error) {
    console.error("GET /api/food-categories failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดหมวดอาหารได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseFoodCategoryInput(parsed.body);
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบชื่อหมวดอาหาร",
        validated.issues,
      );
    }
    const result = await mutateMaster("food_category", "create", null, { name: validated.name });
    if (!result.ok) return result.response;
    const saved = await prisma.foodCategory.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeFoodCategory(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/food-categories failed", error);
    return apiErrorResponse("เพิ่มหมวดอาหารไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
