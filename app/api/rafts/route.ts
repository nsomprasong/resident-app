import { RaftStatus } from "@/generated/prisma/client";
import {
  activeBookingConflictStatuses,
  bookingNightOverlapWhere,
} from "@/lib/bookings/availability";
import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import { parseRaftInput, serializeRaftMaster } from "@/lib/settings/rafts";
import { NextRequest, NextResponse } from "next/server";

export async function GET(request: NextRequest) {
  try {
    const checkInValue = request.nextUrl.searchParams.get("checkIn");
    const checkOutValue = request.nextUrl.searchParams.get("checkOut");
    const excludeBookingId =
      request.nextUrl.searchParams.get("excludeBookingId")?.trim() || null;
    const checkIn = checkInValue ? new Date(`${checkInValue}T00:00:00.000Z`) : null;
    const checkOut = checkOutValue ? new Date(`${checkOutValue}T00:00:00.000Z`) : null;
    if (
      (checkInValue || checkOutValue) &&
      (!checkIn ||
        !checkOut ||
        Number.isNaN(checkIn.getTime()) ||
        Number.isNaN(checkOut.getTime()) ||
        checkOut <= checkIn)
    ) {
      return NextResponse.json({ message: "ช่วงวันที่ไม่ถูกต้อง" }, { status: 400 });
    }
    const [rafts, conflictRows] = await Promise.all([
      prisma.raft.findMany({
        where: { status: RaftStatus.AVAILABLE },
        orderBy: { number: "asc" },
      }),
      checkIn && checkOut
        ? prisma.bookingRaft.findMany({
            where: {
              ...(excludeBookingId
                ? { bookingId: { not: excludeBookingId } }
                : {}),
              booking: {
                status: { in: activeBookingConflictStatuses },
                ...bookingNightOverlapWhere(checkIn, checkOut),
              },
            },
            select: { raftId: true },
          })
        : Promise.resolve([] as Array<{ raftId: string }>),
    ]);
    const conflictingRaftIds = new Set(conflictRows.map((row) => row.raftId));
    return NextResponse.json(
      rafts.map((raft) => ({
        id: raft.id,
        number: raft.number,
        name: raft.name,
        capacity: raft.capacity,
        basePrice: Number(raft.basePrice),
        booked: conflictingRaftIds.has(raft.id),
      })),
    );
  } catch (error) {
    console.error("GET /api/rafts failed", error);
    return NextResponse.json({ message: "ไม่สามารถโหลดข้อมูลแพได้" }, { status: 500 });
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRaftInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลแพ", validated.issues);
    }
    const result = await mutateMaster("raft", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.raft.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRaftMaster(saved), { status: result.created ? 201 : 200 });
  } catch (error) {
    console.error("POST /api/rafts failed", error);
    return apiErrorResponse("เพิ่มแพไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
