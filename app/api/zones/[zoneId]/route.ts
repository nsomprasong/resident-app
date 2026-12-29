import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import {
  isZoneUuid,
  parseZoneInput,
} from "@/lib/settings/zones";
import { createClient } from "@/lib/supabase/server";
import { NextRequest, NextResponse } from "next/server";

type RouteContext = {
  params: Promise<{ zoneId: string }>;
};

export async function PATCH(request: NextRequest, context: RouteContext) {
  try {
    const { zoneId } = await context.params;
    if (!isZoneUuid(zoneId)) {
      return apiErrorResponse("ไม่พบโซน", 404, "NOT_FOUND");
    }

    const authorization = await authorizeCurrentUser("settings.manage");
    if (authorization.status === "unauthenticated") {
      return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    }
    if (authorization.status !== "authorized") {
      return apiErrorResponse("ไม่มีสิทธิ์แก้ไขโซน", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseZoneInput(parsed.body, "update");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลโซน", validated.issues);
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_update_zone", {
      p_zone_id: zoneId,
      p_name: validated.data.name ?? null,
      p_is_active: validated.data.isActive ?? null,
    });
    if (error?.code === "P0002") {
      return apiErrorResponse("ไม่พบโซน", 404, "NOT_FOUND");
    }
    if (error?.code === "23505") {
      return validationErrorResponse("ชื่อโซนนี้มีอยู่แล้ว", [
        { path: "name", message: "ชื่อซ้ำ" },
      ]);
    }
    if (error?.code === "42501") {
      return apiErrorResponse("ไม่มีสิทธิ์แก้ไขโซน", 403, "FORBIDDEN");
    }
    if (error?.code === "22023") {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลโซน", [{ path: "body", message: "ข้อมูลไม่ถูกต้อง" }]);
    }
    if (error) {
      console.error("Zone update RPC failed", error.code);
      return apiErrorResponse("อัปเดตโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
    }
    const result: unknown = data;
    if (!isRecord(result) || typeof result.id !== "string" || result.id.toLowerCase() !== zoneId.toLowerCase() || typeof result.name !== "string"
      || typeof result.isActive !== "boolean" || typeof result.roomCount !== "number"
      || !Number.isInteger(result.roomCount) || result.roomCount < 0) {
      return apiErrorResponse("อัปเดตโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ id: result.id, name: result.name, isActive: result.isActive, roomCount: result.roomCount });
  } catch (error) {
    console.error("PATCH /api/zones/[zoneId] failed", error);
    return apiErrorResponse("อัปเดตโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
