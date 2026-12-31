import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  isUuid,
  parseRoomTypeInput,
  serializeRoomType,
} from "@/lib/settings/room-types";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ roomTypeId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { roomTypeId } = await context.params;
    if (!isUuid(roomTypeId)) {
      return apiErrorResponse("ไม่พบประเภทห้อง", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRoomTypeInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลประเภทห้อง", validated.issues);
    }
    const result = await mutateMaster("room_type", "update", roomTypeId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.roomType.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRoomType(saved));
  } catch (error) {
    console.error("PATCH /api/room-types/roomTypeId failed", error);
    return apiErrorResponse("อัปเดตประเภทห้องไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}

export async function DELETE(_request: NextRequest, context: RouteContext) {
  try {
    const { roomTypeId } = await context.params;
    if (!isUuid(roomTypeId)) return apiErrorResponse("ไม่พบประเภทห้อง", 404, "NOT_FOUND");
    const result = await mutateMaster("room_type", "delete", roomTypeId, {});
    if (!result.ok) return result.response;
    return NextResponse.json({ ok: true, id: roomTypeId });
  } catch (error) {
    console.error("DELETE /api/room-types failed", error);
    return apiErrorResponse("ลบประเภทห้องไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
