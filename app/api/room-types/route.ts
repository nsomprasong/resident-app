import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  parseRoomTypeInput,
  serializeRoomType,
} from "@/lib/settings/room-types";
import { NextRequest, NextResponse } from "next/server";

export async function GET() {
  try {
    const roomTypes = await prisma.roomType.findMany({
      orderBy: [{ isActive: "desc" }, { name: "asc" }],
    });
    return NextResponse.json(roomTypes.map(serializeRoomType));
  } catch (error) {
    console.error("GET /api/room-types failed", error);
    return apiErrorResponse("ไม่สามารถโหลดประเภทห้องได้", 500, "INTERNAL_ERROR");
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRoomTypeInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลประเภทห้อง", validated.issues);
    }
    const result = await mutateMaster("room_type", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.roomType.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRoomType(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/room-types failed", error);
    return apiErrorResponse("เพิ่มประเภทห้องไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
