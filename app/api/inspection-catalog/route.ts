import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  parseInspectionCatalogInput,
  serializeInspectionCatalogMaster,
} from "@/lib/settings/inspection-catalog";
import { NextRequest, NextResponse } from "next/server";

export async function GET() {
  const items = await prisma.inspectionCatalog.findMany({
    where: { isActive: true },
    orderBy: [{ type: "asc" }, { name: "asc" }],
  });
  return NextResponse.json(
    items.map((item) => ({
      id: item.id,
      name: item.name,
      type: item.type,
      unitPrice: Number(item.unitPrice),
    })),
  );
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseInspectionCatalogInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลราคากลาง",
        validated.issues,
      );
    }
    const result = await mutateMaster("inspection_catalog", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.inspectionCatalog.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeInspectionCatalogMaster(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/inspection-catalog failed", error);
    return apiErrorResponse("เพิ่มราคากลางไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
