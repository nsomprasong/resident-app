import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import {
  isPaymentChannelUuid,
  parsePaymentChannelInput,
  serializePaymentChannelMaster,
} from "@/lib/settings/payment-channels";
import { NextRequest, NextResponse } from "next/server";

const channelInclude = {
  _count: { select: { payments: true } },
} as const;

type RouteContext = {
  params: Promise<{ channelId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { channelId } = await context.params;
    if (!isPaymentChannelUuid(channelId)) {
      return apiErrorResponse("ไม่พบช่องทางรับชำระ", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parsePaymentChannelInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลช่องทางรับชำระ",
        validated.issues,
      );
    }

    const result = await mutateMaster("payment_channel", "update", channelId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.paymentChannel.findUnique({ where: { id: result.id }, include: channelInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializePaymentChannelMaster(saved));
  } catch (error) {
    console.error("PATCH /api/payment-channels/[channelId] failed", error);
    return apiErrorResponse(
      "อัปเดตช่องทางรับชำระไม่สำเร็จ",
      500,
      "INTERNAL_ERROR",
    );
  }
}
