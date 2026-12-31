import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  isRoomUuid,
  parseRoomInput,
  serializeRoomMaster,
} from "@/lib/settings/rooms";
import { NextRequest, NextResponse } from "next/server";

const roomInclude = {
  zone: { select: { id: true, name: true, isActive: true } },
  roomType: { select: { id: true, name: true, isActive: true } },
} as const;

type RouteContext = {
  params: Promise<{ roomId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { roomId } = await context.params;
    if (!isRoomUuid(roomId)) {
      return apiErrorResponse("ไม่พบห้อง", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRoomInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลห้อง", validated.issues);
    }
    const result = await mutateMaster("room", "update", roomId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.room.findUnique({ where: { id: result.id }, include: roomInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRoomMaster(saved));
  } catch (error) {
    console.error("PATCH /api/rooms/roomId failed", error);
    return apiErrorResponse("อัปเดตห้องไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
