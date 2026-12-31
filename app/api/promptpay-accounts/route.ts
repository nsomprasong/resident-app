import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { prisma } from "@/lib/prisma";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import {
  parsePromptPayAccountInput,
  serializePromptPayAccount,
} from "@/lib/settings/promptpay-accounts";
import { NextRequest, NextResponse } from "next/server";

const accountInclude = {
  _count: { select: { payments: true } },
} as const;

export async function GET() {
  try {
    const accounts = await prisma.promptPayAccount.findMany({
      where: { isActive: true },
      include: accountInclude,
      orderBy: [{ isPrimary: "desc" }, { displayName: "asc" }],
    });
    return NextResponse.json(
      accounts.map((account) => serializePromptPayAccount(account)),
    );
  } catch (error) {
    console.error("GET /api/promptpay-accounts failed", error);
    return apiErrorResponse(
      "ไม่สามารถโหลดบัญชีพร้อมเพย์ได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

export async function POST(request: NextRequest) {
  try {
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parsePromptPayAccountInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse(
        "กรุณาตรวจสอบข้อมูลบัญชีพร้อมเพย์",
        validated.issues,
      );
    }

    const result = await mutateMaster("promptpay_account", "create", null, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.promptPayAccount.findUnique({ where: { id: result.id }, include: accountInclude });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializePromptPayAccount(saved, { includeFullIdentifier: true }), { status: 201 });
  } catch (error) {
    console.error("POST /api/promptpay-accounts failed", error);
    return apiErrorResponse("สร้างบัญชีพร้อมเพย์ไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
