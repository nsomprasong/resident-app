import { apiErrorResponse, isRecord, validationErrorResponse } from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import type { Permission } from "@/lib/auth/authorization";
import { createClient } from "@/lib/supabase/server";

const permissions = {
  room_type: "settings.manage",
  room: "resource.manage",
  raft: "resource.manage",
  inspection_catalog: "catalog.manage",
  product: "catalog.manage",
  food_category: "catalog.manage",
  product_type: "catalog.manage",
  food_set: "catalog.manage",
  payment_channel: "payment_channel.manage",
  charge_template: "booking.write",
  promptpay_account: "payment.promptpay_settings.manage",
  pos_category: "pos.product.manage",
  pos_settings: "pos.settings.manage",
} as const satisfies Record<string, Permission>;

type MasterEntity = keyof typeof permissions;
type MasterAction = "create" | "update" | "delete";

export async function mutateMaster(
  entity: MasterEntity,
  action: MasterAction,
  id: string | null,
  data: object,
) {
  const authorization = await authorizeCurrentUser(permissions[entity]);
  if (authorization.status === "unauthenticated") return { ok: false as const, response: apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED") };
  if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) return { ok: false as const, response: apiErrorResponse("ไม่มีสิทธิ์จัดการข้อมูลพื้นฐาน", 403, "FORBIDDEN") };
  const supabase = await createClient();
  const { data: result, error } = await supabase.rpc(`resident_save_master_${entity}`, {
    p_id: id, p_action: action, p_data: data,
  });
  if (error) {
    if (error.code === "42501") return { ok: false as const, response: apiErrorResponse("ไม่มีสิทธิ์จัดการข้อมูลพื้นฐาน", 403, "FORBIDDEN") };
    if (error.code === "P0002") return { ok: false as const, response: apiErrorResponse("ไม่พบข้อมูล", 404, "NOT_FOUND") };
    if (error.code === "23505") return { ok: false as const, response: validationErrorResponse("ชื่อหรือหมายเลขนี้มีอยู่แล้ว", [{ path: entity === "room" || entity === "raft" ? "number" : "name", message: "ข้อมูลซ้ำ" }]) };
    if (error.code === "23503") return { ok: false as const, response: apiErrorResponse("ยังมีข้อมูลอ้างอิงหรือความสัมพันธ์เปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่", 409, "DEPENDENCY_BLOCKED") };
    const conflicts: Record<string, string> = {
      CATEGORY_IN_USE: "ลบไม่ได้ เพราะยังมีสินค้าในหมวดนี้",
      ROOM_TYPE_IN_USE: "ลบไม่ได้ เพราะยังมีห้องใช้ประเภทนี้ — กรุณาย้ายห้องก่อน",
      ROOM_OCCUPIED: "ไม่สามารถเปลี่ยนสถานะห้องที่กำลังมีผู้เข้าพัก",
      ROOM_INSPECTION_PENDING: "ห้องยังมีงานตรวจหลังเช็กเอาต์ที่ไม่เสร็จ",
    };
    if (error.code === "22023" || error.code === "22P02" || error.code === "22003") {
      if (conflicts[error.message]) return { ok: false as const, response: apiErrorResponse(conflicts[error.message], 409, error.message) };
      const relationFields: Record<string, string> = { INVALID_ZONE: "zoneId", INVALID_ROOM_TYPE: "roomTypeId", INVALID_PRODUCT_TYPE: "typeId", INVALID_CATEGORY: "categoryId", INVALID_ITEMS: "items", INVALID_IDENTIFIER: "identifier", INVALID_RECEIPT_PREFIX: "receiptPrefix" };
      if (relationFields[error.message]) return { ok: false as const, response: validationErrorResponse("ความสัมพันธ์ข้อมูลไม่ถูกต้อง", [{ path: relationFields[error.message], message: "ไม่พบข้อมูลหรือข้อมูลนี้ปิดใช้งานอยู่" }]) };
      return { ok: false as const, response: apiErrorResponse("ข้อมูลพื้นฐานไม่ถูกต้อง กรุณาตรวจสอบและลองใหม่", 400, "INVALID_INPUT") };
    }
  }
  if (error || !isRecord(result) || typeof result.id !== "string" || typeof result.created !== "boolean") {
    console.error("Master mutation RPC failed", entity, error?.code);
    return { ok: false as const, response: apiErrorResponse("ไม่สามารถยืนยันการบันทึก กรุณาโหลดข้อมูลใหม่ก่อนลองอีกครั้ง", 500, "INTERNAL_ERROR") };
  }
  return { ok: true as const, id: result.id, created: result.created };
}
