import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  parseProductTypeInput,
  serializeProductType,
} from "@/lib/settings/product-types";
import { NextRequest, NextResponse } from "next/server";

export async function GET(request: NextRequest) {
  try {
    const activeOnly =
      request.nextUrl.searchParams.get("active") !== "false";
    const types = await prisma.productType.findMany({
      where: activeOnly ? { isActive: true } : undefined,
      orderBy: [{ name: "asc" }],
    });
    return NextResponse.json(types.map(serializeProductType));
  } catch (error) {
    console.error("GET /api/product-types failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดประเภทสินค้าได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseProductTypeInput(parsed.body);
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบชื่อประเภทสินค้า",
        validated.issues,
      );
    }
    const result = await mutateMaster("product_type", "create", null, { name: validated.name });
    if (!result.ok) return result.response;
    const saved = await prisma.productType.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeProductType(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/product-types failed", error);
    return apiErrorResponse("เพิ่มประเภทสินค้าไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
