import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  isInspectionCatalogUuid,
  parseInspectionCatalogInput,
  serializeInspectionCatalogMaster,
} from "@/lib/settings/inspection-catalog";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ catalogId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { catalogId } = await context.params;
    if (!isInspectionCatalogUuid(catalogId)) {
      return apiErrorResponse("ไม่พบรายการตรวจ", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseInspectionCatalogInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลราคากลาง",
        validated.issues,
      );
    }
    const result = await mutateMaster("inspection_catalog", "update", catalogId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.inspectionCatalog.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeInspectionCatalogMaster(saved));
  } catch (error) {
    console.error("PATCH /api/inspection-catalog/catalogId failed", error);
    return apiErrorResponse("อัปเดตราคากลางไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
