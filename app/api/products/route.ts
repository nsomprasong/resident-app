import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import { parseProductInput, serializeProductMaster } from "@/lib/settings/products";
import { NextRequest, NextResponse } from "next/server";

const productInclude = {
  type: {
    select: { id: true, name: true, requiresFoodCategory: true },
  },
  category: { select: { id: true, name: true } },
  optionGroups: {
    include: {
      options: {
        where: { isActive: true },
        orderBy: [{ sortOrder: "asc" as const }, { label: "asc" as const }],
      },
    },
    orderBy: [{ sortOrder: "asc" as const }, { name: "asc" as const }],
  },
};

export async function GET(request: NextRequest) {
  try {
    const minibarParam = request.nextUrl.searchParams.get("minibar");
    const typeId = request.nextUrl.searchParams.get("typeId")?.trim();
    const isMinibar =
      minibarParam === "true" ? true : minibarParam === "false" ? false : undefined;

    const products = await prisma.product.findMany({
      where: {
        isActive: true,
        ...(isMinibar !== undefined ? { isMinibar } : {}),
        ...(typeId ? { typeId } : {}),
      },
      include: productInclude,
      orderBy: [
        { type: { name: "asc" } },
        { category: { name: "asc" } },
        { name: "asc" },
      ],
    });
    return NextResponse.json(
      products.map((product) => ({
        id: product.id,
        title: product.name,
        description: product.description,
        price: Number(product.price),
        typeId: product.typeId,
        typeName: product.type.name,
        categoryId: product.categoryId,
        categoryName: product.category?.name ?? null,
        isMinibar: product.isMinibar,
        image: product.imageUrl ?? "/images/food/frychicken.jpg",
        alt: product.name,
        optionGroups: product.optionGroups.map((group) => ({
          id: group.id,
          name: group.name,
          isRequired: group.isRequired,
          sortOrder: group.sortOrder,
          options: group.options.map((option) => ({
            id: option.id,
            label: option.label,
            sortOrder: option.sortOrder,
          })),
        })),
      })),
    );
  } catch (error) {
    console.error("GET /api/products failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถโหลดรายการสินค้าได้" },
      { status: 500 },
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseProductInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลสินค้า", validated.issues);
    }
    const result = await mutateMaster("product", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.product.findUnique({ where: { id: result.id }, include: productInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeProductMaster(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/products failed", error);
    return apiErrorResponse("เพิ่มสินค้าไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
