import { NextRequest, NextResponse } from "next/server";

import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { parseGroupPackageInput } from "@/lib/bookings/group-package";
import {
  parseStayDatesInput,
  parseStayResourceFlags,
} from "@/lib/bookings/stay-update";
import { prisma } from "@/lib/prisma";

type RouteContext = {
  params: Promise<{ bookingId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { bookingId } = await context.params;
    const authorization = await authorizeCurrentUser("booking.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขการจอง", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const dates = parseStayDatesInput(parsed.body);
    if (!dates.ok) {
      return validationErrorResponse(
        "กรุณาระบุวันที่เข้าพักให้ถูกต้อง",
        dates.issues,
      );
    }

    const roomsParsed = parseStayResourceFlags(parsed.body.rooms, "rooms");
    const raftsParsed = parseStayResourceFlags(parsed.body.rafts, "rafts");
    if (!roomsParsed.ok || !raftsParsed.ok) {
      return validationErrorResponse("ข้อมูลห้อง/แพไม่ถูกต้อง", [
        ...(roomsParsed.ok ? [] : roomsParsed.issues),
        ...(raftsParsed.ok ? [] : raftsParsed.issues),
      ]);
    }

    const existing = await prisma.booking.findUnique({
      where: { id: bookingId },
      select: { tourGroupId: true },
    });
    if (!existing) {
      return apiErrorResponse("ไม่พบรายการจอง", 404, "NOT_FOUND");
    }

    const isGroup = Boolean(existing.tourGroupId);
    let guestCount: number | undefined;
    let pricePerPerson: number | undefined;

    if (isGroup) {
      const packageInput = parseGroupPackageInput(parsed.body);
      if (!packageInput.ok) {
        return validationErrorResponse(
          "กรุณาระบุจำนวนคนและราคาต่อหัวให้ถูกต้อง",
          packageInput.issues,
        );
      }
      guestCount = packageInput.guestCount;
      pricePerPerson = packageInput.pricePerPerson;
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_update_booking_stay", {
      p_booking_id: bookingId,
      p_start: dates.checkInText,
      p_end: dates.checkOutText,
      p_guest_count: guestCount ?? null,
      p_price: pricePerPerson ?? null,
      p_rooms: parsed.body.rooms !== undefined ? roomsParsed.items : null,
      p_rafts: parsed.body.rafts !== undefined ? raftsParsed.items : null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขการจอง", 403, "FORBIDDEN");
    if (error?.code === "22P02" || error?.code === "22008" || error?.code === "22007" || error?.code === "22003") {
      return apiErrorResponse("ข้อมูลวันเข้าพัก ห้อง/แพ หรือราคาไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error) {
      console.error("Booking stay update RPC failed", error.code);
      return apiErrorResponse("ไม่สามารถแก้ไขวันเข้าพัก/ราคาเหมาได้", 500, "INTERNAL_ERROR");
    }
    if (data?.success === false && data?.code === "RESOURCE_CONFLICT") {
      return NextResponse.json({
        message: "ห้อง/แพบางรายการไม่ว่างในช่วงวันใหม่ กรุณาเลือกใหม่",
        code: data.code,
        conflicts: data.conflicts,
        keepable: data.keepable,
      }, { status: 409 });
    }
    if (data?.success !== true) return apiErrorResponse("ไม่สามารถแก้ไขวันเข้าพัก/ราคาเหมาได้", 500, "INTERNAL_ERROR");
    return NextResponse.json(data);
  } catch (error) {
    if (error instanceof Error) {
      if (error.message === "NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการจอง", 404, "NOT_FOUND");
      }
      if (error.message === "PACKAGE_REQUIRED") {
        return apiErrorResponse(
          "การจองแบบกรุ๊ปต้องระบุจำนวนคนและราคาต่อหัว",
          400,
          "PACKAGE_REQUIRED",
        );
      }
      if (error.message === "RESOURCES_REQUIRED") {
        return apiErrorResponse(
          "ต้องเลือกห้องหรือแพอย่างน้อย 1 รายการ",
          400,
          "RESOURCES_REQUIRED",
        );
      }
      if (error.message === "BOOKING_CLOSED") {
        return apiErrorResponse(
          "รายการจองนี้ปิดแล้ว ไม่สามารถแก้ไขได้",
          400,
          "BOOKING_CLOSED",
        );
      }
      if (error.message === "CHECKIN_IN_PAST") {
        return apiErrorResponse(
          "วันเช็กอินต้องไม่เป็นวันในอดีต",
          400,
          "CHECKIN_IN_PAST",
        );
      }
      if (error.message === "ROOM_NOT_AVAILABLE" || error.message === "RAFT_NOT_AVAILABLE") {
        return apiErrorResponse(
          "ห้องหรือแพที่เลือกยังไม่ว่าง",
          409,
          "RESOURCE_UNAVAILABLE",
        );
      }
      if (error.message === "INSPECTION_HISTORY") {
        return apiErrorResponse("ไม่สามารถนำห้องที่มีประวัติการตรวจออกจากรายการจองได้", 409, "INSPECTION_HISTORY");
      }
      if (error.message === "INVALID_DATES") {
        return apiErrorResponse("กรุณาระบุวันที่เข้าพักให้ถูกต้อง", 400, "INVALID_DATES");
      }
      if (error.message === "NOT_FOUND_RESOURCE") {
        return apiErrorResponse("ไม่พบห้องหรือแพที่เลือก", 404, "NOT_FOUND");
      }
      if (error.message.startsWith("ROOM_CONFLICT:")) {
        const roomNumber = error.message.slice("ROOM_CONFLICT:".length);
        return apiErrorResponse(
          `ห้อง ${roomNumber} ถูกจองในช่วงวันใหม่แล้ว`,
          409,
          "ROOM_CONFLICT",
        );
      }
      if (error.message.startsWith("RAFT_CONFLICT:")) {
        const raftName = error.message.slice("RAFT_CONFLICT:".length);
        return apiErrorResponse(
          `แพ ${raftName} ถูกจองในช่วงวันใหม่แล้ว`,
          409,
          "RAFT_CONFLICT",
        );
      }
    }
    console.error("PATCH /api/bookings/[bookingId]/package failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถแก้ไขวันเข้าพัก/ราคาเหมาได้" },
      { status: 500 },
    );
  }
}
