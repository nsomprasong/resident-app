import {
  apiErrorResponse,
  isRecord,
  readJsonObject,
  validationErrorResponse,
  type ValidationIssue,
} from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { createClient } from "@/lib/supabase/server";
import { NextRequest, NextResponse } from "next/server";

export async function POST(request: NextRequest, { params }: { params: Promise<{ bookingId: string }> }) {
  try {
    const { bookingId } = await params;
    const authorization = await authorizeCurrentUser("resource.manage");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขห้องหรือแพ", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const roomIdsValue = parsed.body.roomIds;
    const raftIdsValue = parsed.body.raftIds;
    const roomIds: string[] | null =
      roomIdsValue === undefined
        ? []
        : Array.isArray(roomIdsValue) && roomIdsValue.every((id) => typeof id === "string" && id.trim())
          ? roomIdsValue.map((id) => id.trim())
          : null;
    const raftIds: string[] | null =
      raftIdsValue === undefined
        ? []
        : Array.isArray(raftIdsValue) && raftIdsValue.every((id) => typeof id === "string" && id.trim())
          ? raftIdsValue.map((id) => id.trim())
          : null;

    if (!roomIds) issues.push({ path: "roomIds", message: "Room ids must be strings" });
    if (!raftIds) issues.push({ path: "raftIds", message: "Raft ids must be strings" });
    if (roomIds && raftIds && !roomIds.length && !raftIds.length) {
      issues.push({
        path: "body",
        message: "At least one room or raft must be selected",
      });
    }
    if (issues.length)
      return validationErrorResponse(
        "กรุณาเลือกห้องหรือแพอย่างน้อย 1 รายการ",
        issues,
      );

    const selectedRoomIds = roomIds ?? [];
    const selectedRaftIds = raftIds ?? [];

    const supabase = await createClient();
    const { error } = await supabase.rpc("resident_add_booking_resources", {
      p_booking_id: bookingId,
      p_room_ids: selectedRoomIds,
      p_raft_ids: selectedRaftIds,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขห้องหรือแพ", 403, "FORBIDDEN");
    if (error?.code === "22P02") return apiErrorResponse("ไม่พบห้องหรือแพที่เลือก", 400, "NOT_FOUND_RESOURCE");
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error) {
      console.error("Booking resource addition RPC failed", error.code);
      return apiErrorResponse("ไม่สามารถเพิ่มห้องหรือแพได้", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ success: true }, { status: 201 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const labels: Record<string, [string, number]> = {
      NOT_FOUND: ["ไม่พบรายการจอง", 404],
      BOOKING_CLOSED: ["รายการจองนี้ปิดแล้ว", 400],
      ALREADY_ADDED: ["มีรายการที่เลือกอยู่ในการจองแล้ว", 400],
      NOT_FOUND_RESOURCE: ["ไม่พบห้องหรือแพที่เลือก", 400],
      ROOM_NOT_AVAILABLE: ["ห้องที่เลือกไม่พร้อมใช้งาน", 409],
      RAFT_NOT_AVAILABLE: ["แพที่เลือกไม่พร้อมใช้งาน", 409],
    };
    if (labels[message]) return apiErrorResponse(labels[message][0], labels[message][1], message);
    if (message.startsWith("ROOM_CONFLICT:")) return apiErrorResponse(`ห้อง ${message.split(":")[1]} ไม่ว่าง`, 409, "ROOM_CONFLICT");
    if (message.startsWith("RAFT_CONFLICT:")) return apiErrorResponse(`แพ ${message.split(":")[1]} ไม่ว่าง`, 409, "RAFT_CONFLICT");
    console.error("POST booking resources failed", error); return apiErrorResponse("ไม่สามารถเพิ่มห้องหรือแพได้", 500, "INTERNAL_ERROR");
  }
}

function parseIdList(
  value: unknown,
  path: string,
  issues: ValidationIssue[],
): string[] | null {
  if (!Array.isArray(value)) {
    issues.push({ path, message: `${path} must be an array of strings` });
    return null;
  }
  if (!value.every((id) => typeof id === "string" && id.trim())) {
    issues.push({ path, message: `${path} must be an array of strings` });
    return null;
  }
  return [...new Set(value.map((id) => (id as string).trim()))];
}

type ResourceInput = { id: string; isExtra: boolean };

function parseResourceInputs(
  value: unknown,
  path: string,
  issues: ValidationIssue[],
  legacyIds: string[] | null,
): ResourceInput[] | null {
  if (value === undefined) {
    if (!legacyIds) return null;
    return legacyIds.map((id) => ({ id, isExtra: true }));
  }
  if (!Array.isArray(value)) {
    issues.push({ path, message: `${path} must be an array` });
    return null;
  }

  const items: ResourceInput[] = [];
  value.forEach((entry, index) => {
    if (typeof entry === "string" && entry.trim()) {
      items.push({ id: entry.trim(), isExtra: true });
      return;
    }
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
      issues.push({
        path: `${path}.${index}`,
        message: "Resource entry must be an object",
      });
      return;
    }
    const record = entry as Record<string, unknown>;
    const id = typeof record.id === "string" ? record.id.trim() : "";
    if (!id) {
      issues.push({ path: `${path}.${index}.id`, message: "Id is required" });
      return;
    }
    if (typeof record.isExtra !== "boolean") {
      issues.push({
        path: `${path}.${index}.isExtra`,
        message: "isExtra must be boolean",
      });
      return;
    }
    items.push({ id, isExtra: record.isExtra });
  });

  const byId = new Map<string, ResourceInput>();
  for (const item of items) byId.set(item.id, item);
  return [...byId.values()];
}

export async function PATCH(
  request: NextRequest,
  { params }: { params: Promise<{ bookingId: string }> },
) {
  try {
    const { bookingId } = await params;
    const authorization = await authorizeCurrentUser("resource.manage");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขห้องหรือแพ", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const legacyRoomIds =
      parsed.body.roomIds === undefined
        ? null
        : parseIdList(parsed.body.roomIds, "roomIds", issues);
    const legacyRaftIds =
      parsed.body.raftIds === undefined
        ? null
        : parseIdList(parsed.body.raftIds, "raftIds", issues);
    const nextRooms = parseResourceInputs(
      parsed.body.rooms,
      "rooms",
      issues,
      legacyRoomIds,
    );
    const nextRafts = parseResourceInputs(
      parsed.body.rafts,
      "rafts",
      issues,
      legacyRaftIds,
    );

    if (nextRooms === null || nextRafts === null) {
      if (!issues.length) {
        issues.push({
          path: "body",
          message: "rooms and rafts are required",
        });
      }
    } else if (!nextRooms.length && !nextRafts.length) {
      issues.push({
        path: "body",
        message: "At least one room or raft is required",
      });
    }
    if (issues.length) {
      return validationErrorResponse(
        "กรุณาเลือกห้องหรือแพอย่างน้อย 1 รายการ",
        issues,
      );
    }

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_replace_booking_resources", {
      p_booking_id: bookingId,
      p_rooms: nextRooms,
      p_rafts: nextRafts,
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์แก้ไขห้องหรือแพ", 403, "FORBIDDEN");
    if (error?.code === "22P02") return apiErrorResponse("ไม่พบห้องหรือแพที่เลือก", 400, "NOT_FOUND_RESOURCE");
    if (error?.code === "P0002" || error?.code === "22023") throw new Error(error.message);
    if (error) {
      console.error("Booking resource replacement RPC failed", error.code);
      return apiErrorResponse("ไม่สามารถอัปเดตห้องหรือแพได้", 500, "INTERNAL_ERROR");
    }
    const result: unknown = data;
    const keys = ["removedRooms", "addedRooms", "removedRafts", "addedRafts", "pricingFlagChanges"] as const;
    if (!isRecord(result) || keys.some((key) => typeof result[key] !== "number" || !Number.isInteger(result[key]) || result[key] < 0)) {
      return apiErrorResponse("ไม่สามารถอัปเดตห้องหรือแพได้", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ success: true, ...Object.fromEntries(keys.map((key) => [key, result[key]])) });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const labels: Record<string, [string, number]> = {
      NOT_FOUND: ["ไม่พบรายการจอง", 404],
      BOOKING_CLOSED: ["รายการจองนี้ปิดแล้ว", 400],
      NOT_FOUND_RESOURCE: ["ไม่พบห้องหรือแพที่เลือก", 400],
      INSPECTION_HISTORY: ["ไม่สามารถถอดห้องที่มีประวัติการตรวจห้องหรือค่าใช้จ่ายแล้ว", 409],
      ROOM_NOT_AVAILABLE: ["ห้องที่เลือกไม่พร้อมใช้งาน", 409],
      RAFT_NOT_AVAILABLE: ["แพที่เลือกไม่พร้อมใช้งาน", 409],
    };
    if (labels[message]) {
      return apiErrorResponse(labels[message][0], labels[message][1], message);
    }
    if (message.startsWith("ROOM_CONFLICT:")) {
      return apiErrorResponse(
        `ห้อง ${message.split(":")[1]} ไม่ว่าง`,
        409,
        "ROOM_CONFLICT",
      );
    }
    if (message.startsWith("RAFT_CONFLICT:")) {
      return apiErrorResponse(
        `แพ ${message.split(":")[1]} ไม่ว่าง`,
        409,
        "RAFT_CONFLICT",
      );
    }
    console.error("PATCH booking resources failed", error);
    return apiErrorResponse(
      "ไม่สามารถอัปเดตห้องหรือแพได้",
      500,
      "INTERNAL_ERROR",
    );
  }
}

