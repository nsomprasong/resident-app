import { PaymentStatus } from "@/generated/prisma/client";

type MoneyValue = number | string | { toString(): string };

type ChargeLike = {
  amount: MoneyValue;
};

type OrderLike = {
  items: Array<{
    unitPrice: MoneyValue;
    quantity: number;
    isExtra: boolean;
  }>;
};

type PaymentLike = {
  id?: string;
  amount: MoneyValue;
  status: string;
};

type RefundLike = {
  paymentId?: string;
  amount: MoneyValue;
};

export type BookingFinancialSummaryInput = {
  charges: ChargeLike[];
  orders: OrderLike[];
  payments: PaymentLike[];
  /** Linked refunds for VERIFIED PromptPay payments (Phase 19) */
  paymentRefunds?: RefundLike[];
};

function moneyToCents(value: MoneyValue) {
  return Math.round(Number(value) * 100);
}

const VERIFIED_STATUSES = new Set<string>([
  PaymentStatus.PAID,
  PaymentStatus.VERIFIED,
  PaymentStatus.PARTIALLY_REFUNDED,
]);

const PENDING_STATUSES = new Set<string>([
  PaymentStatus.PENDING_VERIFICATION,
  PaymentStatus.AWAITING_PAYMENT,
]);

export function isVerifiedPaymentStatus(status: string) {
  return VERIFIED_STATUSES.has(status);
}

export function isPendingPaymentStatus(status: string) {
  return PENDING_STATUSES.has(status);
}

/** A fully refunded original receipt is still a positive receipt event.
 * Only standalone REFUNDED rows represent a negative event. */
export function isStandaloneRefund(status: string, hasLinkedRefund: boolean) {
  return status === PaymentStatus.REFUNDED && !hasLinkedRefund;
}

export function isReceivedPayment(status: string, hasLinkedRefund: boolean) {
  return isVerifiedPaymentStatus(status) || (status === PaymentStatus.REFUNDED && hasLinkedRefund);
}

/** Receipt and refund events can have different dates. Callers using a date
 * window must select linked refund events by their own createdAt. */
export function calculateReceiptTotals(
  payments: Array<PaymentLike & { hasLinkedRefund?: boolean }>,
  refundEvents: RefundLike[] = [],
) {
  let paid = 0;
  let refunded = 0;
  for (const payment of payments) {
    if (isReceivedPayment(payment.status, !!payment.hasLinkedRefund)) paid += moneyToCents(payment.amount);
    else if (isStandaloneRefund(payment.status, !!payment.hasLinkedRefund)) refunded += moneyToCents(payment.amount);
  }
  refunded += refundEvents.reduce((sum, refund) => sum + moneyToCents(refund.amount), 0);
  return { paidTotal: paid / 100, refundedTotal: refunded / 100, netPaidTotal: (paid - refunded) / 100 };
}

export function calculateBookingFinancialSummary({
  charges,
  orders,
  payments,
  paymentRefunds = [],
}: BookingFinancialSummaryInput) {
  const chargeCents = charges.reduce((sum, item) => sum + moneyToCents(item.amount), 0);
  const extraOrderCents = orders.reduce((sum, order) =>
    sum + order.items.reduce((sub, item) =>
      sub + (item.isExtra ? moneyToCents(item.unitPrice) * item.quantity : 0), 0), 0);
  const linked = new Set(paymentRefunds.flatMap((refund) => refund.paymentId ? [refund.paymentId] : []));
  const paymentTotals = calculateReceiptTotals(
    payments.map((payment) => ({ ...payment, hasLinkedRefund: !!payment.id && linked.has(payment.id) })),
    paymentRefunds,
  );
  const paidTotal = paymentTotals.paidTotal;
  const refundedTotal = paymentTotals.refundedTotal;
  const pendingTotal = payments.reduce((sum, payment) =>
    isPendingPaymentStatus(payment.status) ? sum + moneyToCents(payment.amount) : sum, 0) / 100;
  const netPaidTotal = paymentTotals.netPaidTotal;
  const grandTotal = (chargeCents + extraOrderCents) / 100;
  const chargeTotal = chargeCents / 100;
  const extraOrderTotal = extraOrderCents / 100;
  return {
    chargeTotal,
    extraOrderTotal,
    paidTotal,
    refundedTotal,
    pendingTotal,
    netPaidTotal,
    grandTotal,
    outstandingTotal: Math.max(0, chargeCents + extraOrderCents - moneyToCents(netPaidTotal)) / 100,
    refundableTotal: Math.max(0, netPaidTotal),
  };
}

/** Cancellation refunds written as standalone ledger entries only.
 * Linked QR receipts must be refunded through their own payment workflow.
 */
export function calculateManualRefundable(
  payments: Array<PaymentLike & { id: string }>,
  refunds: Array<RefundLike & { paymentId: string }>,
) {
  const cents = (value: MoneyValue) => Math.round(Number(value) * 100);
  const linked = new Set(refunds.map((refund) => refund.paymentId));
  const manualIds = new Set(payments.filter((payment) => payment.status === PaymentStatus.PAID).map((payment) => payment.id));
  let manual = 0;
  let total = 0;
  for (const payment of payments) {
    const amount = cents(payment.amount);
    if (payment.status === PaymentStatus.REFUNDED && !linked.has(payment.id)) {
      manual -= amount;
      total -= amount;
    } else if (isVerifiedPaymentStatus(payment.status) || (payment.status === PaymentStatus.REFUNDED && linked.has(payment.id))) {
      total += amount;
      if (manualIds.has(payment.id)) manual += amount;
    }
  }
  for (const refund of refunds) {
    const amount = cents(refund.amount);
    total -= amount;
    if (manualIds.has(refund.paymentId)) manual -= amount;
  }
  return Math.max(0, Math.min(manual, total)) / 100;
}
