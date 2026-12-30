import { PaymentStatus } from "@/generated/prisma/client";
import { isStandaloneRefund } from "@/lib/payments/financial-summary";
import { prisma } from "@/lib/prisma";
import {
  endOfUtcMonth,
  formatReportDate,
  startOfUtcMonth,
  toCsv,
} from "@/lib/reports/reporting";
import { NextResponse } from "next/server";

export async function GET() {
  try {
    const monthStart = startOfUtcMonth(new Date());
    const monthEnd = endOfUtcMonth(new Date());
    const [payments, refunds] = await Promise.all([prisma.payment.findMany({
      where: {
        status: { in: [PaymentStatus.PAID, PaymentStatus.VERIFIED, PaymentStatus.PARTIALLY_REFUNDED, PaymentStatus.REFUNDED] },
        paidAt: { gte: monthStart, lt: monthEnd },
      },
      include: {
        booking: {
          select: {
            reference: true,
            guest: { select: { firstName: true, lastName: true } },
            tourGroup: { select: { name: true } },
          },
        },
        channel: { select: { name: true } },
        refunds: { select: { id: true }, take: 1 },
      },
      orderBy: { paidAt: "asc" },
    }), prisma.paymentRefund.findMany({
      where: { createdAt: { gte: monthStart, lt: monthEnd } },
      include: { payment: { include: { channel: { select: { name: true } } } },
        booking: { select: { reference: true, guest: { select: { firstName: true, lastName: true } }, tourGroup: { select: { name: true } } } } },
    })]);
    const customerName = (booking: (typeof payments)[number]["booking"]) =>
      booking.tourGroup?.name ?? [booking.guest?.firstName, booking.guest?.lastName].filter(Boolean).join(" ");
    const events = [
      ...payments.map((payment) => ({
        date: payment.paidAt,
        booking_reference: payment.booking.reference,
        customer_name: customerName(payment.booking),
        status: payment.status === PaymentStatus.REFUNDED && payment.refunds.length ? PaymentStatus.VERIFIED : payment.status,
        method: payment.method,
        channel: payment.channel?.name ?? "",
        amount: isStandaloneRefund(payment.status, payment.refunds.length > 0) ? -Number(payment.amount) : Number(payment.amount),
      })),
      ...refunds.map((refund) => ({
        date: refund.createdAt,
        booking_reference: refund.booking.reference,
        customer_name: customerName(refund.booking),
        status: PaymentStatus.REFUNDED,
        method: refund.payment.method,
        channel: refund.payment.channel?.name ?? "",
        amount: -Number(refund.amount),
      })),
    ].sort((a, b) => (a.date?.getTime() ?? 0) - (b.date?.getTime() ?? 0));

    const csv = toCsv(
      [
        "paid_date",
        "booking_reference",
        "customer_name",
        "status",
        "method",
        "channel",
        "amount",
      ],
      events.map(({ date, ...event }) => ({
        paid_date: date ? formatReportDate(date) : "",
        ...event,
      })),
    );

    return new NextResponse(csv, {
      headers: {
        "Content-Type": "text/csv; charset=utf-8",
        "Content-Disposition": `attachment; filename="revenue-${formatReportDate(monthStart)}.csv"`,
      },
    });
  } catch (error) {
    console.error("GET /api/reports/export failed", error);
    return NextResponse.json(
      { message: "ไม่สามารถ export รายงานได้" },
      { status: 500 },
    );
  }
}
