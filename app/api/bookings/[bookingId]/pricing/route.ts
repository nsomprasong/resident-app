import { NextRequest, NextResponse } from "next/server";

import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { getCurrentUser } from "@/lib/auth/current-user";
import {
  parsePricingFlagInputs,
} from "@/lib/bookings/pricing-flags";
import { createClient } from "@/lib/supabase/server";
import { calculateBookingFinancialSummary, calculateManualRefundable } from "@/lib/payments/financial-summary";
import { prisma } from "@/lib/prisma";

type RouteContext = {
  params: Promise<{ bookingId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { bookingId } = await context.params;
    const currentUser = await getCurrentUser();
    if (!currentUser) return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    const employee = currentUser.employee;
    if (!employee?.isActive || employee.mustResetPassword || !employee.role?.isActive) {
      return apiErrorResponse("ไม่มีสิทธิ์แก้ไขการคิดเงิน", 403, "FORBIDDEN");
    }
    const permissions = employee.role.permissions;
    const canResource = permissions.includes("resource.manage");
    const canOrder = permissions.includes("order.write");

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const roomsParsed = parsePricingFlagInputs(parsed.body.rooms, "rooms");
    const raftsParsed = parsePricingFlagInputs(parsed.body.rafts, "rafts");
    const orderItemsParsed = parsePricingFlagInputs(
      parsed.body.orderItems,
      "orderItems",
    );

    const issues = [
      ...(roomsParsed.ok ? [] : roomsParsed.issues),
      ...(raftsParsed.ok ? [] : raftsParsed.issues),
      ...(orderItemsParsed.ok ? [] : orderItemsParsed.issues),
    ];
    if (issues.length) {
      return validationErrorResponse("ข้อมูลการคิดเงินไม่ถูกต้อง", issues);
    }

    const rooms = roomsParsed.ok ? roomsParsed.items : [];
    const rafts = raftsParsed.ok ? raftsParsed.items : [];
    const orderItems = orderItemsParsed.ok ? orderItemsParsed.items : [];

    if (!rooms.length && !rafts.length && !orderItems.length) {
      return validationErrorResponse("กรุณาเลือกรายการอย่างน้อย 1 รายการ", [
        { path: "body", message: "At least one pricing flag update is required" },
      ]);
    }

    if ((rooms.length || rafts.length) && !canResource) {
      return apiErrorResponse("ไม่มีสิทธิ์เปลี่ยนการคิดเงินห้อง/แพ", 403, "FORBIDDEN");
    }
    if (orderItems.length && !canOrder) {
      return apiErrorResponse(
        "ไม่มีสิทธิ์เปลี่ยนการคิดเงินอาหาร",
        403,
        "FORBIDDEN",
      );
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_update_booking_pricing", {
      p_booking_id: bookingId, p_rooms: rooms, p_rafts: rafts, p_items: orderItems,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขการคิดเงิน", 403, "FORBIDDEN");
    if (error?.code === "22023" || error?.code === "P0002") throw new Error(error.message);
    if (error?.code === "22P02" || error?.code === "22003") throw new Error("INVALID_INPUT");
    if (error || !isRecord(data) || data.success !== true ||
      !Array.isArray(data.rooms) || !Array.isArray(data.rafts) || !Array.isArray(data.orderItems)) {
      console.error("Booking pricing RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันผล กรุณาโหลดรายการจองใหม่", 500, "INTERNAL_ERROR");
    }
    // Mutation and audit are already committed atomically. Read current details
    // via the existing read-only Prisma role; a read failure must not replay writes.
    const summarySource = await prisma.booking.findUnique({
      where: { id: bookingId },
      select: {
        charges: {
          select: {
            id: true,
            type: true,
            description: true,
            amount: true,
            inspection: {
              select: {
                id: true,
                notes: true,
                items: {
                  orderBy: { createdAt: "asc" },
                  select: {
                    id: true,
                    catalogId: true,
                    type: true,
                    description: true,
                    quantity: true,
                    unitPrice: true,
                    imageUrl: true,
                  },
                },
                bookingRoom: {
                  select: { room: { select: { number: true } } },
                },
              },
            },
          },
        },
        payments: { select: { id: true, amount: true, status: true } },
        paymentRefunds: { select: { amount: true, paymentId: true } },
        orders: {
          where: { status: { not: "CANCELLED" } },
          select: {
            items: {
              select: {
                unitPrice: true,
                quantity: true,
                isExtra: true,
              },
            },
          },
        },
      },
    });
    if (!summarySource) throw new Error("NOT_FOUND");

    const financialSummary = calculateBookingFinancialSummary({
      charges: summarySource.charges,
      orders: summarySource.orders,
      payments: summarySource.payments,
      paymentRefunds: summarySource.paymentRefunds,
    });

    return NextResponse.json({
      success: true,
      rooms: data.rooms,
      rafts: data.rafts,
      orderItems: data.orderItems,
      charges: summarySource.charges.map((item) => ({
        id: item.id,
        type: item.type,
        title: item.description,
        price: Number(item.amount),
        inspectionId: item.inspection?.id ?? null,
        inspectionNotes: item.inspection?.notes ?? null,
        inspectionRoom: item.inspection?.bookingRoom.room.number ?? null,
        inspectionItems:
          item.inspection?.items.map((line) => ({
            id: line.id,
            catalogId: line.catalogId,
            type: line.type,
            description: line.description,
            quantity: line.quantity,
            unitPrice: Number(line.unitPrice),
            imageUrl: line.imageUrl,
          })) ?? null,
      })),
      totals: {
        charges: financialSummary.chargeTotal,
        orders: financialSummary.extraOrderTotal,
        paid: financialSummary.netPaidTotal,
        pending: financialSummary.pendingTotal,
        manualRefundable: calculateManualRefundable(summarySource.payments, summarySource.paymentRefunds),
        grand: financialSummary.grandTotal,
        outstanding: financialSummary.outstandingTotal,
      },
    });
  } catch (error) {
    if (error instanceof Error) {
      if (error.message === "NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการจอง", 404, "NOT_FOUND");
      }
      if (error.message === "NOT_GROUP") {
        return apiErrorResponse(
          "เปลี่ยนการคิดเงินได้เฉพาะการจองแบบกรุ๊ป",
          400,
          "NOT_GROUP",
        );
      }
      if (error.message === "BOOKING_CLOSED") {
        return apiErrorResponse(
          "รายการจองนี้ปิดแล้ว ไม่สามารถแก้ไขได้",
          400,
          "BOOKING_CLOSED",
        );
      }
      if (error.message === "PAYMENT_RESERVED") {
        return apiErrorResponse("ยอดใหม่ต่ำกว่ายอดที่จองไว้จาก QR กรุณาตรวจสอบรายการชำระเงินก่อนแก้ราคา", 409, "PAYMENT_RESERVED");
      }
      if (error.message === "INVALID_INPUT") {
        return apiErrorResponse("ข้อมูลการคิดเงินไม่ถูกต้อง", 400, "INVALID_INPUT");
      }
      if (error.message === "ORDER_LOCKED") {
        return apiErrorResponse(
          "มีออเดอร์ที่ครัวรับแล้ว แก้ไขการคิดเงินไม่ได้",
          409,
          "ORDER_LOCKED",
        );
      }
      if (error.message === "ORDER_ITEM_NOT_FOUND") {
        return apiErrorResponse("ไม่พบรายการอาหารในการจองนี้", 404, "NOT_FOUND");
      }
      if (error.message === "ROOM_NOT_IN_BOOKING") {
        return apiErrorResponse("มีห้องที่ไม่อยู่ในการจองนี้", 400, "INVALID_ROOM");
      }
      if (error.message === "RAFT_NOT_IN_BOOKING") {
        return apiErrorResponse("มีแพที่ไม่อยู่ในการจองนี้", 400, "INVALID_RAFT");
      }
    }
    console.error("PATCH /api/bookings/[bookingId]/pricing failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถอัปเดตการคิดเงินได้" },
      { status: 500 },
    );
  }
}
