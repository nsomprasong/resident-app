import {
  apiErrorResponse,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { mutateMaster } from "@/lib/settings/cloudflare-master-mutation";
import { prisma } from "@/lib/prisma";
import {
  isRaftUuid,
  parseRaftInput,
  serializeRaftMaster,
} from "@/lib/settings/rafts";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ raftId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { raftId } = await context.params;
    if (!isRaftUuid(raftId)) {
      return apiErrorResponse("ไม่พบแพ", 404, "NOT_FOUND");
    }

    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseRaftInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลแพ", validated.issues);
    }
    const result = await mutateMaster("raft", "update", raftId, validated.data);
    if (!result.ok) return result.response;
    const saved = await prisma.raft.findUnique({ where: { id: result.id } });
    if (!saved) return apiErrorResponse("บันทึกแล้วแต่ไม่สามารถโหลดข้อมูล กรุณาโหลดใหม่", 409, "MASTER_CHANGED");
    return NextResponse.json(serializeRaftMaster(saved));
  } catch (error) {
    console.error("PATCH /api/rafts/raftId failed", error);
    return apiErrorResponse("อัปเดตแพไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
