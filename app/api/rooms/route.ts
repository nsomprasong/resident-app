import { NextRequest, NextResponse } from "next/server";

import {
  activeBookingConflictStatuses,
  bookingNightOverlapWhere,
  isRoomBookedForDateRange,
} from "@/lib/bookings/availability";
import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import { sortRoomsByZoneAndNumber } from "@/lib/bookings/room-sort";
import {
  parseRoomInput,
  serializeRoomMaster,
} from "@/lib/settings/rooms";

const roomMasterInclude = {
  zone: { select: { id: true, name: true, isActive: true } },
  roomType: { select: { id: true, name: true, isActive: true } },
} as const;

export async function GET(request: NextRequest) {
  try {
    const checkInValue = request.nextUrl.searchParams.get("checkIn");
    const checkOutValue = request.nextUrl.searchParams.get("checkOut");
    const excludeBookingId =
      request.nextUrl.searchParams.get("excludeBookingId")?.trim() || null;
    const checkIn = checkInValue
      ? new Date(`${checkInValue}T00:00:00.000Z`)
      : null;
    const checkOut = checkOutValue
      ? new Date(`${checkOutValue}T00:00:00.000Z`)
      : null;
    if (
      (checkInValue || checkOutValue) &&
      (!checkIn ||
        !checkOut ||
        Number.isNaN(checkIn.getTime()) ||
        Number.isNaN(checkOut.getTime()) ||
        checkOut <= checkIn)
    ) {
      return NextResponse.json(
        { message: "ช่วงวันที่เข้าพักไม่ถูกต้อง" },
        { status: 400 },
      );
    }

    const [rooms, conflictRows] = await Promise.all([
      prisma.room.findMany({
        where: {
          zone: { isActive: true },
          roomType: { isActive: true },
        },
        include: {
          zone: true,
          roomType: true,
        },
        orderBy: [{ zone: { name: "asc" } }, { number: "asc" }],
      }),
      checkIn && checkOut
        ? prisma.bookingRoom.findMany({
            where: {
              ...(excludeBookingId
                ? { bookingId: { not: excludeBookingId } }
                : {}),
              booking: {
                status: { in: activeBookingConflictStatuses },
                ...bookingNightOverlapWhere(checkIn, checkOut),
              },
            },
            select: { roomId: true },
          })
        : Promise.resolve([] as Array<{ roomId: string }>),
    ]);

    const conflictingRoomIds = new Set(conflictRows.map((row) => row.roomId));

    return NextResponse.json(
      sortRoomsByZoneAndNumber(rooms).map((room) => ({
        id: room.id,
        number: room.number,
        floor: room.floor,
        status: room.status,
        booked: isRoomBookedForDateRange({
          hasForeignBookingConflict: conflictingRoomIds.has(room.id),
          status: room.status,
        }),
        zone: { id: room.zone.id, name: room.zone.name },
        roomType: {
          id: room.roomType.id,
          name: room.roomType.name,
          basePrice: Number(room.roomType.basePrice),
          capacity: room.roomType.capacity,
          bedType: room.roomType.bedType,
        },
      })),
    );
  } catch (error) {
    console.error("GET /api/rooms failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถโหลดข้อมูลห้องพักได้" },
      { status: 500 },
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRoomInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลห้อง", validated.issues);
    }
    const result = await mutateMaster("room", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.room.findUnique({ where: { id: result.id }, include: roomMasterInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRoomMaster(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/rooms failed", error);
    return apiErrorResponse("เพิ่มห้องไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
