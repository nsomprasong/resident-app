import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { parsePaymentChannelInput } from "@/lib/settings/payment-channels";
import { NextRequest, NextResponse } from "next/server";

export async function GET() {
  const channels = await prisma.paymentChannel.findMany({
    where: { isActive: true },
    orderBy: { createdAt: "asc" },
  });
  return NextResponse.json(
    channels.map((item) => ({
      id: item.id,
      name: item.name,
      method: item.method,
    })),
  );
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parsePaymentChannelInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาระบุชื่อและประเภทช่องทาง",
        validated.issues,
      );
    }

    const { name, method } = validated.data;
    if (name === undefined || method === undefined) {
      return validationErrorResponse("กรุณาระบุชื่อและประเภทช่องทาง", [
        { path: "body", message: "ข้อมูลไม่ครบ" },
      ]);
    }

    const result = await mutateMaster("payment_channel", "create", null, { name, method });
    if (!result.ok) return result.response;
    const saved = await prisma.paymentChannel.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json({ id: saved.id, name: saved.name, method: saved.method }, { status: 201 });
  } catch (error) {
    console.error("POST payment channel failed", error);
    return apiErrorResponse(
      "เพิ่มช่องทางรับชำระไม่สำเร็จ",
      500,
      "INTERNAL_ERROR",
    );
  }
}
