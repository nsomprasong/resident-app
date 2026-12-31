import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import {
  isPromptPayAccountUuid,
  parsePromptPayAccountInput,
  serializePromptPayAccount,
} from "@/lib/settings/promptpay-accounts";
import { NextRequest, NextResponse } from "next/server";

const accountInclude = {
  _count: { select: { payments: true } },
} as const;

type RouteContext = {
  params: Promise<{ accountId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { accountId } = await context.params;
    if (!isPromptPayAccountUuid(accountId)) {
      return apiErrorResponse("ไม่พบบัญชีพร้อมเพย์", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parsePromptPayAccountInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลบัญชีพร้อมเพย์",
        validated.issues,
      );
    }

    const result = await mutateMaster("promptpay_account", "update", accountId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.promptPayAccount.findUnique({ where: { id: result.id }, include: accountInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializePromptPayAccount(saved, { includeFullIdentifier: true }));
  } catch (error) {
    console.error("PATCH /api/promptpay-accounts/[accountId] failed", error);
    return apiErrorResponse("อัปเดตบัญชีพร้อมเพย์ไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
