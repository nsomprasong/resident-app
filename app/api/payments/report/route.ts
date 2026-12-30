import { apiErrorResponse } from "@/lib/api/validation";
import { calculateReceiptTotals, isPendingPaymentStatus } from "@/lib/payments/financial-summary";
import { prisma } from "@/lib/prisma";
import { PaymentStatus } from "@/generated/prisma/client";
import { NextRequest, NextResponse } from "next/server";

export async function GET(request: NextRequest) {
  try {
    const { searchParams } = new URL(request.url);
    const from = searchParams.get("from");
    const to = searchParams.get("to");
    const status = searchParams.get("status");
    const method = searchParams.get("method");

    const createdAtFilter =
      from || to
        ? {
            ...(from ? { gte: new Date(from) } : {}),
            ...(to ? { lt: new Date(to) } : {}),
          }
        : undefined;

    const payments = await prisma.payment.findMany({
      where: {
        ...(createdAtFilter ? { createdAt: createdAtFilter } : {}),
        ...(status ? { status: status as PaymentStatus } : {}),
        ...(method ? { method: method as never } : {}),
      },
      include: {
        booking: { select: { id: true, reference: true } },
        createdBy: { select: { id: true, name: true } },
        refunds: { select: { amount: true } },
      },
      orderBy: { createdAt: "desc" },
      take: 200,
    });

    const totals = calculateReceiptTotals(
      payments.map((payment) => ({ ...payment, hasLinkedRefund: payment.refunds.length > 0 })),
      payments.flatMap((payment) => payment.refunds),
    );
    const summary = {
      count: payments.length,
      verifiedTotal: totals.paidTotal,
      pendingTotal: payments.filter((payment) => isPendingPaymentStatus(payment.status))
        .reduce((sum, payment) => sum + Math.round(Number(payment.amount) * 100), 0) / 100,
      refundedTotal: totals.refundedTotal,
    };

    return NextResponse.json({
      summary,
      items: payments.map((payment) => ({
        id: payment.id,
        paymentNumber: payment.paymentNumber,
        bookingId: payment.bookingId,
        bookingReference: payment.booking.reference,
        amount: Number(payment.amount),
        method: payment.method,
        status: payment.status,
        purpose: payment.purpose,
        createdAt: payment.createdAt.toISOString(),
        createdByName: payment.createdBy?.name ?? null,
      })),
    });
  } catch (error) {
    console.error("GET /api/payments/report failed", error);
    return apiErrorResponse("โหลดรายงานรับชำระไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
