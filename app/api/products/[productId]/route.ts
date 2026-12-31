import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  isProductUuid,
  parseProductInput,
  serializeProductMaster,
} from "@/lib/settings/products";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ productId: string }>;
};

const productInclude = {
  type: {
    select: { id: true, name: true, requiresFoodCategory: true },
  },
  category: { select: { id: true, name: true } },
} as const;

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { productId } = await context.params;
    if (!isProductUuid(productId)) {
      return apiErrorResponse("ไม่พบสินค้า", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseProductInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลสินค้า", validated.issues);
    }
    const result = await mutateMaster("product", "update", productId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.product.findUnique({ where: { id: result.id }, include: productInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeProductMaster(saved));
  } catch (error) {
    console.error("PATCH /api/products/productId failed", error);
    return apiErrorResponse("อัปเดตสินค้าไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
