import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { prisma } from "@/lib/prisma";
import { isZoneUuid, parseZoneInput, serializeZone } from "@/lib/settings/zones";
import { createClient } from "@/lib/supabase/server";
import { NextRequest, NextResponse } from "next/server";

const zoneListInclude = {
  _count: { select: { rooms: true } },
} as const;

export async function GET() {
  try {
    const zones = await prisma.zone.findMany({
      include: zoneListInclude,
      orderBy: [{ isActive: "desc" }, { name: "asc" }],
    });
    return NextResponse.json(zones.map(serializeZone));
  } catch (error) {
    console.error("GET /api/zones failed", error);
    return apiErrorResponse("ไม่สามารถโหลดโซนได้", 500, "INTERNAL_ERROR");
  }
}

export async function POST(request: NextRequest) {
  try {
    const authorization = await authorizeCurrentUser("settings.manage");
    if (authorization.status === "unauthenticated") {
      return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    }
    if (authorization.status !== "authorized") {
      return apiErrorResponse("ไม่มีสิทธิ์เพิ่มโซน", 403, "FORBIDDEN");
    }
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const validated = parseZoneInput(parsed.body, "create");
    if (!validated.ok) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลโซน", validated.issues);
    }

    const { name } = validated.data;
    if (name === undefined) {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลโซน", [
        { path: "name", message: "กรุณาระบุชื่อ" },
      ]);
    }

    // Use the user's authenticated Supabase session, not a server service key
    // or a broadly privileged Prisma connection. The DB repeats RBAC/session
    // checks and commits the new zone and its audit event in one operation.
    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_create_zone", { p_name: name });
    if (error?.code === "23505") {
      return validationErrorResponse("ชื่อโซนนี้มีอยู่แล้ว", [
        { path: "name", message: "ชื่อซ้ำ" },
      ]);
    }
    if (error?.code === "42501") {
      return apiErrorResponse("ไม่มีสิทธิ์เพิ่มโซน", 403, "FORBIDDEN");
    }
    if (error?.code === "22023") {
      return validationErrorResponse("กรุณาตรวจสอบข้อมูลโซน", [
        { path: "name", message: "กรุณาระบุชื่อ" },
      ]);
    }
    if (error) {
      console.error("Zone create RPC failed", error.code);
      return apiErrorResponse("เพิ่มโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
    }
    const result: unknown = data;
    if (!isRecord(result) || typeof result.id !== "string" || !isZoneUuid(result.id)
      || typeof result.name !== "string" || result.isActive !== true || result.roomCount !== 0) {
      return apiErrorResponse("เพิ่มโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ id: result.id, name: result.name, isActive: true, roomCount: 0 }, { status: 201 });
  } catch (error) {
    console.error("POST /api/zones failed", error);
    return apiErrorResponse("เพิ่มโซนไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
