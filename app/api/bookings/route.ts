import { BookingStatus } from "@/generated/prisma/client";
import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
  type ValidationIssue,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { parseBookingExtraCharges } from "@/lib/bookings/extra-charges";
import { prisma } from "@/lib/prisma";
import { NextRequest, NextResponse } from "next/server";

const labels: Record<BookingStatus, string> = {
  PENDING: "รอดำเนินการ",
  CONFIRMED: "ยืนยันแล้ว",
  CHECKED_IN: "เช็กอิน",
  CHECKED_OUT: "เช็กเอาต์",
  CANCELLED: "ยกเลิก",
};
const images = [
  "/images/room/room1.jpg",
  "/images/room/room2.jpg",
  "/images/room/room3.jpg",
  "/images/room/room4.jpg",
];
const parseDate = (value: string) => new Date(`${value}T00:00:00.000Z`);
function todayBangkok() {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: "Asia/Bangkok",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(new Date());
  const get = (type: Intl.DateTimeFormatPartTypes) =>
    parts.find((part) => part.type === type)?.value ?? "";
  return parseDate(`${get("year")}-${get("month")}-${get("day")}`);
}

export async function GET(request: NextRequest) {
  try {
    const history = request.nextUrl.searchParams.get("history") === "true";
    const date = parseDate(
      request.nextUrl.searchParams.get("date") ??
        new Date().toISOString().slice(0, 10),
    );
    if (Number.isNaN(date.getTime()))
      return NextResponse.json(
        { message: "วันที่ไม่ถูกต้อง" },
        { status: 400 },
      );
    const bookings = await prisma.booking.findMany({
      where: history
        ? {
            status: {
              in: [BookingStatus.CHECKED_OUT, BookingStatus.CANCELLED],
            },
          }
        : {
            checkIn: { lte: date },
            checkOut: { gt: date },
            status: {
              notIn: [BookingStatus.CANCELLED, BookingStatus.CHECKED_OUT],
            },
          },
      include: {
        guest: true,
        tourGroup: true,
        rooms: { include: { room: true } },
        rafts: { include: { raft: true } },
      },
      orderBy: history ? { updatedAt: "desc" } : { createdAt: "desc" },
    });
    return NextResponse.json(
      bookings.map((booking) => ({
        id: booking.id,
        reference: booking.reference,
        mode: booking.tourGroupId ? "group" : "solo",
        customerName:
          booking.tourGroup?.name ??
          [booking.guest?.firstName, booking.guest?.lastName]
            .filter(Boolean)
            .join(" "),
        guestCount: booking.guestCount,
        status: booking.closedAt ? "ปิดงานแล้ว" : labels[booking.status],
        rooms: booking.rooms.map(({ room }, index) => ({
          id: booking.id,
          roomId: room.id,
          name: `ห้อง ${room.number}`,
          status: booking.closedAt ? "ปิดงานแล้ว" : labels[booking.status],
          image: images[index % images.length],
        })),
        rafts: booking.rafts.map(({ raft }) => ({
          id: raft.id,
          name: raft.name,
          capacity: raft.capacity,
        })),
      })),
    );
  } catch (error) {
    console.error("GET bookings failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถโหลดรายการจองได้" },
      { status: 500 },
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const authorization = await authorizeCurrentUser("booking.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์สร้างรายการจอง", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const modeValue = parsed.body.mode;
    const name =
      typeof parsed.body.name === "string" ? parsed.body.name.trim() : "";
    const contactName =
      typeof parsed.body.contactName === "string"
        ? parsed.body.contactName.trim()
        : undefined;
    const phone =
      typeof parsed.body.phone === "string" ? parsed.body.phone.trim() : "";
    const guestIdValue =
      typeof parsed.body.guestId === "string" ? parsed.body.guestId.trim() : "";
    const checkInValue =
      typeof parsed.body.checkIn === "string" ? parsed.body.checkIn : "";
    const checkOutValue =
      typeof parsed.body.checkOut === "string" ? parsed.body.checkOut : "";
    const roomIdsValue = parsed.body.roomIds;
    const raftIdsValue = parsed.body.raftIds;
    const raftsValue = parsed.body.rafts;
    const foodItemsValue = parsed.body.foodItems;
    const foodSetMetaRaw =
      typeof parsed.body.foodSet === "object" &&
      parsed.body.foodSet !== null &&
      !Array.isArray(parsed.body.foodSet)
        ? (parsed.body.foodSet as Record<string, unknown>)
        : null;
    const foodSetName =
      typeof foodSetMetaRaw?.name === "string"
        ? foodSetMetaRaw.name.trim()
        : "";
    const foodSetSourceIdRaw = foodSetMetaRaw?.sourceFoodSetId;
    const foodSetSourceId =
      foodSetSourceIdRaw === null
        ? null
        : typeof foodSetSourceIdRaw === "string" && foodSetSourceIdRaw.trim()
          ? foodSetSourceIdRaw.trim()
          : null;
    const roomIds: string[] | null =
      roomIdsValue === undefined
        ? []
        : Array.isArray(roomIdsValue) && roomIdsValue.every((id) => typeof id === "string" && id.trim())
          ? roomIdsValue.map((id) => id.trim())
          : null;
    const selectedRafts: Array<{ id: string; isExtra: boolean }> = [];
    let raftsValid = true;
    if (raftsValue !== undefined) {
      if (!Array.isArray(raftsValue)) {
        issues.push({ path: "rafts", message: "Rafts must be an array" });
        raftsValid = false;
      } else {
        raftsValue.forEach((entry, index) => {
          if (typeof entry === "string" && entry.trim()) {
            selectedRafts.push({
              id: entry.trim(),
              isExtra: modeValue === "group" ? false : true,
            });
            return;
          }
          if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
            issues.push({
              path: `rafts.${index}`,
              message: "Raft entry must be an object",
            });
            raftsValid = false;
            return;
          }
          const record = entry as Record<string, unknown>;
          const id = typeof record.id === "string" ? record.id.trim() : "";
          if (!id) {
            issues.push({ path: `rafts.${index}.id`, message: "Raft id is required" });
            raftsValid = false;
            return;
          }
          if (typeof record.isExtra !== "boolean") {
            issues.push({
              path: `rafts.${index}.isExtra`,
              message: "isExtra must be boolean",
            });
            raftsValid = false;
            return;
          }
          selectedRafts.push({ id, isExtra: record.isExtra });
        });
      }
    } else if (raftIdsValue !== undefined) {
      if (
        !Array.isArray(raftIdsValue) ||
        !raftIdsValue.every((id) => typeof id === "string" && id.trim())
      ) {
        issues.push({ path: "raftIds", message: "Raft ids must be strings" });
        raftsValid = false;
      } else {
        for (const id of raftIdsValue.map((value) => value.trim())) {
          selectedRafts.push({
            id,
            isExtra: modeValue === "group" ? false : true,
          });
        }
      }
    }
    const foodItems: Array<{
      productId: string | null;
      customName: string | null;
      customUnitPrice: number | null;
      quantity: number;
      isExtra: boolean;
      note: string | null;
    }> = [];

    if (!name) issues.push({ path: "name", message: "Customer name is required" });
    if (!phone) issues.push({ path: "phone", message: "Customer phone is required" });
    if (!checkInValue) issues.push({ path: "checkIn", message: "Check-in date is required" });
    if (!checkOutValue) issues.push({ path: "checkOut", message: "Check-out date is required" });
    if (guestIdValue && modeValue === "group") {
      issues.push({
        path: "guestId",
        message: "guestId is only valid for solo bookings",
      });
    }
    if (
      guestIdValue &&
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(
        guestIdValue,
      )
    ) {
      issues.push({ path: "guestId", message: "guestId must be a valid uuid" });
    }
    if (modeValue !== "solo" && modeValue !== "group") {
      issues.push({ path: "mode", message: "Booking mode is invalid" });
    }
    if (!roomIds) issues.push({ path: "roomIds", message: "Room ids must be strings" });
    if (!raftsValid) {
      /* issues already recorded */
    }
    if (roomIds && raftsValid && !roomIds.length && !selectedRafts.length) {
      issues.push({ path: "resources", message: "At least one room or raft is required" });
    }
    if (foodItemsValue !== undefined && !Array.isArray(foodItemsValue)) {
      issues.push({ path: "foodItems", message: "Food items must be an array" });
    }
    if (Array.isArray(foodItemsValue)) {
      foodItemsValue.forEach((item, index) => {
        if (typeof item !== "object" || item === null || Array.isArray(item)) {
          issues.push({ path: `foodItems.${index}`, message: "Food item must be an object" });
          return;
        }
        const itemRecord = item as Record<string, unknown>;
        const productId =
          typeof itemRecord.productId === "string" ? itemRecord.productId.trim() : "";
        const customName =
          typeof itemRecord.customName === "string"
            ? itemRecord.customName.trim()
            : "";
        const customPriceValue = itemRecord.customUnitPrice;
        const customUnitPrice =
          typeof customPriceValue === "number" &&
          Number.isFinite(customPriceValue) &&
          customPriceValue >= 0
            ? customPriceValue
            : null;
        const isCustom = !productId && Boolean(customName);
        const quantity = Number(itemRecord.quantity);
        const isExtraValue = itemRecord.isExtra;
        const isExtra =
          isExtraValue === undefined
            ? undefined
            : typeof isExtraValue === "boolean"
              ? isExtraValue
              : null;
        const noteValue = itemRecord.note;
        const note =
          noteValue === undefined || noteValue === null
            ? null
            : typeof noteValue === "string"
              ? noteValue.trim() || null
              : undefined;
        if (!productId && !isCustom) {
          issues.push({
            path: `foodItems.${index}`,
            message: "ระบุสินค้าจากเมนู หรือเมนูพิเศษพร้อมราคา",
          });
        }
        if (isCustom && customUnitPrice === null) {
          issues.push({
            path: `foodItems.${index}.customUnitPrice`,
            message: "ราคาเมนูพิเศษไม่ถูกต้อง",
          });
        }
        if (isCustom && modeValue !== "group") {
          issues.push({
            path: `foodItems.${index}.customName`,
            message: "เมนูพิเศษใช้ได้เฉพาะการจองแบบกลุ่ม",
          });
        }
        if (!Number.isInteger(quantity) || quantity <= 0) {
          issues.push({ path: `foodItems.${index}.quantity`, message: "Food quantity must be greater than 0" });
        }
        if (isExtra === null) {
          issues.push({
            path: `foodItems.${index}.isExtra`,
            message: "isExtra must be boolean",
          });
        }
        if (note === undefined) {
          issues.push({
            path: `foodItems.${index}.note`,
            message: "note must be a string",
          });
        }
        const catalogOk = Boolean(productId) && !isCustom;
        const customOk = isCustom && customUnitPrice !== null && modeValue === "group";
        if (
          (catalogOk || customOk) &&
          Number.isInteger(quantity) &&
          quantity > 0 &&
          isExtra !== null &&
          note !== undefined
        ) {
          foodItems.push({
            productId: catalogOk ? productId : null,
            customName: customOk ? customName : null,
            customUnitPrice: customOk ? customUnitPrice : null,
            quantity,
            isExtra:
              modeValue === "group"
                ? isExtra === undefined
                  ? false
                  : isExtra
                : true,
            note,
          });
        }
      });
    }

    const parsedExtraCharges = parseBookingExtraCharges(
      parsed.body.extraCharges,
      "extraCharges",
    );
    if (!parsedExtraCharges.ok) {
      issues.push(...parsedExtraCharges.issues);
    }
    const extraCharges = parsedExtraCharges.ok
      ? parsedExtraCharges.charges
      : [];

    if (issues.length)
      return validationErrorResponse(
        "กรุณากรอกข้อมูลและเลือกห้องหรือแพอย่างน้อย 1 รายการ",
        issues,
      );

    const mode = modeValue as "solo" | "group";
    const guestCount =
      parsed.body.guestCount === undefined ? undefined : Number(parsed.body.guestCount);
    const pricePerPerson =
      parsed.body.pricePerPerson === undefined
        ? undefined
        : Number(parsed.body.pricePerPerson);
    const groupIssues: ValidationIssue[] = [];
    if (
      mode === "group" &&
      (!Number.isInteger(guestCount) ||
        !guestCount ||
        guestCount < 1)
    ) {
      groupIssues.push({ path: "guestCount", message: "Guest count must be greater than 0" });
    }
    if (
      mode === "group" &&
      (!Number.isFinite(pricePerPerson) ||
        pricePerPerson === undefined ||
        pricePerPerson < 0)
    ) {
      groupIssues.push({ path: "pricePerPerson", message: "Price per person must be 0 or greater" });
    }
    if (groupIssues.length)
      return validationErrorResponse(
        "กรุณาระบุจำนวนคนและราคาต่อหัว",
        groupIssues,
      );
    const checkIn = parseDate(checkInValue);
    const checkOut = parseDate(checkOutValue);
    if (
      Number.isNaN(checkIn.getTime()) ||
      Number.isNaN(checkOut.getTime()) ||
      checkOut <= checkIn
    )
      return validationErrorResponse(
        "วันเช็กเอาต์ต้องอยู่หลังวันเช็กอิน",
        [{ path: "checkOut", message: "Check-out date must be after check-in date" }],
      );
    if (checkIn < todayBangkok())
      return validationErrorResponse(
        "วันเช็กอินต้องเป็นวันนี้หรือวันในอนาคต",
        [{ path: "checkIn", message: "Check-in date cannot be in the past" }],
      );
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_create_booking", {
      p_input: {
        mode, name, phone, contactName: contactName ?? null,
        guestId: guestIdValue || null,
        checkIn: checkInValue, checkOut: checkOutValue,
        roomIds: roomIds ?? [], rafts: selectedRafts,
        guestCount: mode === "group" ? guestCount : null,
        pricePerPerson: mode === "group" ? pricePerPerson : null,
        foodItems, extraCharges, foodSetName, foodSetSourceId,
      },
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์สร้างรายการจอง", 403, "FORBIDDEN");
    if (error?.code === "22023") throw new Error(error.message);
    if (error && ["22P02", "22003", "22007", "22008"].includes(error.code)) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลการจอง", [{ path: "body", message: "ข้อมูลไม่ถูกต้อง" }]);
    }
    if (error) {
      console.error("Booking creation RPC failed", error.code);
      return apiErrorResponse("ไม่สามารถบันทึกการจองได้", 500, "INTERNAL_ERROR");
    }
    const result: unknown = data;
    if (!isRecord(result) || typeof result.id !== "string" || typeof result.reference !== "string"
      || !(result.tourGroupId === null || typeof result.tourGroupId === "string")) {
      return apiErrorResponse("ไม่สามารถบันทึกการจองได้", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ id: result.id, reference: result.reference, tourGroupId: result.tourGroupId }, { status: 201 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    if (["INVALID_BOOKING", "INVALID_DATES", "INVALID_GROUP", "INVALID_CHARGES", "INVALID_FOOD"].includes(message)) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลการจอง", [{ path: "body", message: "ข้อมูลไม่ถูกต้อง" }]);
    }
    if (message === "ROOM_NOT_FOUND")
      return apiErrorResponse("ไม่พบห้องที่เลือก", 400, "ROOM_NOT_FOUND");
    if (message === "RAFT_NOT_FOUND")
      return apiErrorResponse("ไม่พบแพที่เลือก", 400, "RAFT_NOT_FOUND");
    if (message === "ROOM_NOT_AVAILABLE")
      return apiErrorResponse("ห้องที่เลือกไม่พร้อมใช้งาน", 409, "ROOM_NOT_AVAILABLE");
    if (message === "RAFT_NOT_AVAILABLE")
      return apiErrorResponse("แพที่เลือกไม่พร้อมใช้งาน", 409, "RAFT_NOT_AVAILABLE");
    if (message === "PRODUCT_NOT_FOUND")
      return apiErrorResponse("ไม่พบอาหารที่เลือก", 400, "PRODUCT_NOT_FOUND");
    if (message === "GUEST_NOT_FOUND")
      return apiErrorResponse("ไม่พบลูกค้าที่เลือก", 400, "GUEST_NOT_FOUND");
    if (message.startsWith("ROOM_CONFLICT:"))
      return apiErrorResponse(`ห้อง ${message.split(":")[1]} ไม่ว่าง`, 409, "ROOM_CONFLICT");
    if (message.startsWith("RAFT_CONFLICT:"))
      return apiErrorResponse(`แพ ${message.split(":")[1]} ไม่ว่าง`, 409, "RAFT_CONFLICT");
    console.error("POST bookings failed", error);
    return apiErrorResponse("ไม่สามารถบันทึกการจองได้", 500, "INTERNAL_ERROR");
  }
}
