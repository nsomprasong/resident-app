import { BookingStatus, InspectionStatus } from "@/generated/prisma/client";
import { compareRoomsByZoneAndNumber } from "@/lib/bookings/room-sort";
import { calculateBookingFinancialSummary } from "@/lib/payments/financial-summary";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { apiErrorResponse } from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { NextResponse } from "next/server";

export async function GET() {
  try {
    const authorization = await authorizeCurrentUser("inspection.read");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) return apiErrorResponse("ไม่มีสิทธิ์ดูรายการตรวจห้อง", 403, "FORBIDDEN");
    // Read-only, including historical checkouts not yet assigned an inspection.
    const inspections = await prisma.bookingRoom.findMany({
      where: { booking: { status: BookingStatus.CHECKED_OUT, closedAt: null } },
      include: {
        inspection: { include: { items: true, completedBy: { select: { id: true, name: true } } } },
        room: { include: { zone: { select: { id: true, name: true } } } },
        booking: { include: {
          guest: true,
          tourGroup: true,
          charges: true,
          payments: { select: { id: true, amount: true, status: true } },
          paymentRefunds: { select: { amount: true, paymentId: true } },
          orders: { where: { status: { not: "CANCELLED" } }, include: { items: true } },
        } },
      },
    });
    const sorted = [...inspections].sort((left, right) =>
      compareRoomsByZoneAndNumber(
        {
          number: left.room.number,
          zoneName: left.room.zone.name,
        },
        {
          number: right.room.number,
          zoneName: right.room.zone.name,
        },
      ),
    );
    return NextResponse.json(
      sorted.map(({ id, booking, room, inspection }) => {
        const financialSummary = calculateBookingFinancialSummary({
          charges: booking.charges,
          orders: booking.orders,
          payments: booking.payments,
          paymentRefunds: booking.paymentRefunds,
        });
        return {
          id: inspection?.id ?? id,
          missingInspection: !inspection,
          status: inspection?.status ?? InspectionStatus.PENDING,
          notes: inspection?.notes ?? null,
          room: room.number,
          zone: room.zone.name,
          bookingId: booking.id,
          customerName:
            booking.tourGroup?.name ??
            [booking.guest?.firstName, booking.guest?.lastName]
              .filter(Boolean)
              .join(" "),
          completedAt: inspection?.completedAt?.toISOString() ?? null,
          completedByName: inspection?.completedBy?.name ?? null,
          paid:
            financialSummary.netPaidTotal >= financialSummary.grandTotal &&
            financialSummary.grandTotal > 0,
          items: (inspection?.items ?? []).map((item) => ({
            id: item.id,
            catalogId: item.catalogId,
            type: item.type,
            description: item.description,
            quantity: item.quantity,
            unitPrice: Number(item.unitPrice),
            imageUrl: item.imageUrl,
          })),
        };
      }),
    );
  } catch (error) {
    console.error("GET inspections failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถโหลดงานตรวจห้องได้" },
      { status: 500 },
    );
  }
}
