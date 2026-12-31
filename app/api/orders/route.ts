import { OrderStatus } from "@/generated/prisma/client";
import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
  type ValidationIssue,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { kitchenVisibleStatuses } from "@/lib/orders/kitchen-workflow";
import { prisma } from "@/lib/prisma";
import { NextRequest, NextResponse } from "next/server";

type OrderItemInput = {
  productId: string | null;
  customName: string | null;
  customUnitPrice: number | null;
  note?: string;
  quantity: number;
  isExtra: boolean;
};

export async function GET(request: NextRequest) {
  try {
    const requestedStatus = request.nextUrl.searchParams
      .get("status")
      ?.toUpperCase();
    const status =
      requestedStatus &&
      Object.values(OrderStatus).includes(requestedStatus as OrderStatus)
        ? (requestedStatus as OrderStatus)
        : undefined;
    const statuses = status ? [status] : kitchenVisibleStatuses;

    const orders = await prisma.order.findMany({
      where: { status: { in: statuses } },
      include: {
        booking: {
          select: {
            reference: true,
            guest: { select: { firstName: true, lastName: true } },
            tourGroup: { select: { name: true } },
          },
        },
        room: { select: { number: true } },
        items: {
          include: {
            product: {
              select: {
                name: true,
                isMinibar: true,
                type: { select: { name: true } },
              },
            },
          },
        },
      },
      orderBy: [{ createdAt: "asc" }],
    });

    return NextResponse.json(
      orders.map((order) => ({
        id: order.id,
        number: order.number,
        status: order.status,
        room: order.room ? { number: order.room.number } : null,
        booking: order.booking
          ? {
              reference: order.booking.reference,
              customerName:
                order.booking.tourGroup?.name ??
                [order.booking.guest?.firstName, order.booking.guest?.lastName]
                  .filter(Boolean)
                  .join(" "),
            }
          : null,
        note: order.note,
        createdAt: order.createdAt.toISOString(),
        items: order.items.map((item) => ({
          id: item.id,
          productName: item.customName ?? item.product?.name ?? "เมนูพิเศษ",
          productType: item.product?.type.name ?? "เมนูพิเศษ",
          isMinibar: item.product?.isMinibar ?? false,
          quantity: item.quantity,
          note: item.note,
          isCustom: !item.productId,
        })),
      })),
    );
  } catch (error) {
    console.error("GET /api/orders failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดรายการออเดอร์ได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const authorization = await authorizeCurrentUser("order.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) {
      return apiErrorResponse("ไม่มีสิทธิ์สั่งอาหาร", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const bookingId =
      typeof parsed.body.bookingId === "string"
        ? parsed.body.bookingId.trim()
        : "";
    const itemsValue = parsed.body.items;
    const items: OrderItemInput[] = [];

    if (!bookingId) {
      issues.push({ path: "bookingId", message: "Booking id is required" });
    }

    if (!Array.isArray(itemsValue) || !itemsValue.length) {
      issues.push({
        path: "items",
        message: "At least one order item is required",
      });
    } else {
      itemsValue.forEach((item, index) => {
        if (typeof item !== "object" || item === null || Array.isArray(item)) {
          issues.push({
            path: `items.${index}`,
            message: "Order item must be an object",
          });
          return;
        }

        const itemRecord = item as Record<string, unknown>;
        const productId =
          typeof itemRecord.productId === "string"
            ? itemRecord.productId.trim()
            : "";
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
        const note = itemRecord.note;
        const quantityValue = itemRecord.quantity;
        const quantity =
          quantityValue === undefined
            ? 1
            : typeof quantityValue === "number" &&
                Number.isInteger(quantityValue) &&
                quantityValue > 0
              ? quantityValue
              : null;
        const isExtraValue = itemRecord.isExtra;
        const isExtra =
          isExtraValue === undefined
            ? true
            : typeof isExtraValue === "boolean"
              ? isExtraValue
              : null;

        if (!productId && !isCustom) {
          issues.push({
            path: `items.${index}`,
            message: "ระบุสินค้าจากเมนู หรือเมนูพิเศษพร้อมราคา",
          });
        }
        if (isCustom && customUnitPrice === null) {
          issues.push({
            path: `items.${index}.customUnitPrice`,
            message: "ราคาเมนูพิเศษไม่ถูกต้อง",
          });
        }

        if (note !== undefined && typeof note !== "string") {
          issues.push({
            path: `items.${index}.note`,
            message: "Item note must be a string",
          });
        }

        if (quantity === null) {
          issues.push({
            path: `items.${index}.quantity`,
            message: "Quantity must be a positive integer",
          });
        }

        if (isExtra === null) {
          issues.push({
            path: `items.${index}.isExtra`,
            message: "isExtra must be boolean",
          });
        }

        const catalogOk = Boolean(productId) && !isCustom;
        const customOk = isCustom && customUnitPrice !== null;
        if (
          (catalogOk || customOk) &&
          quantity !== null &&
          isExtra !== null &&
          (note === undefined || typeof note === "string")
        ) {
          items.push({
            productId: catalogOk ? productId : null,
            customName: customOk ? customName : null,
            customUnitPrice: customOk ? customUnitPrice : null,
            quantity,
            isExtra,
            ...(note !== undefined ? { note } : {}),
          });
        }
      });
    }

    if (issues.length) {
      return validationErrorResponse(
        "ข้อมูลลูกค้าหรือรายการสินค้าไม่ครบ",
        issues,
      );
    }

    const roomId = parsed.body.roomId;
    const requestId = parsed.body.requestId;
    const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
    if (!uuid.test(bookingId) || (roomId != null && (typeof roomId !== "string" || !uuid.test(roomId.trim()))) ||
      (requestId !== undefined && (typeof requestId !== "string" || !uuid.test(requestId)))) {
      return apiErrorResponse("ข้อมูลการจอง ห้อง หรือรหัสคำขอไม่ถูกต้อง", 400, "INVALID_INPUT");
    }
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_create_booking_order", {
      p_booking_id: bookingId,
      p_room_id: typeof roomId === "string" ? roomId.trim() : null,
      p_note: typeof parsed.body.note === "string" ? parsed.body.note.trim() : null,
      p_items: items,
      p_request_id: requestId ?? null,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์สั่งอาหาร", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบลูกค้าที่กำลังเข้าพัก", 404, "BOOKING_CLOSED");
    if (error?.code === "22023" || error?.code === "22P02" || error?.code === "22003") {
      const messages: Record<string, string> = {
        ROOM_NOT_IN_BOOKING: "ห้องที่เลือกไม่อยู่ในการจองนี้",
        CUSTOM_GROUP_ONLY: "เมนูพิเศษใช้ได้เฉพาะการจองแบบกลุ่ม",
        PRODUCT_UNAVAILABLE: "มีสินค้าที่ไม่พบหรือหยุดจำหน่าย",
        REQUEST_CONFLICT: "รหัสคำขอนี้ถูกใช้แล้ว กรุณาตรวจสอบออเดอร์ก่อนส่งใหม่",
      };
      return apiErrorResponse(messages[error.message] ?? "ข้อมูลรายการอาหารไม่ถูกต้อง", error.message === "REQUEST_CONFLICT" ? 409 : 400, messages[error.message] ? error.message : "INVALID_INPUT");
    }
    if (error || !isRecord(data) || typeof data.id !== "string" || typeof data.number !== "string" ||
      data.status !== "PENDING" || (data.roomId !== null && typeof data.roomId !== "string")) {
      console.error("Order creation RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันการบันทึกออเดอร์ กรุณาตรวจสอบรายการหรือส่งคำขอเดิมอีกครั้ง", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json(data, { status: 201 });
  } catch (error) {
    console.error("POST /api/orders failed", error);
    return apiErrorResponse(
      "ไม่สามารถบันทึกออเดอร์ได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}
