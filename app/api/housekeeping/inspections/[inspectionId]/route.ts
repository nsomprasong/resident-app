import {
  InspectionItemType,
} from "@/generated/prisma/client";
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

type InspectionItemInput = {
  catalogId: string;
  type: InspectionItemType;
  description: string;
  quantity: number;
  unitPrice: number;
  imageUrl: string | null;
};

function parseOptionalImageUrl(
  value: unknown,
  path: string,
  issues: ValidationIssue[],
): { ok: true; value: string | null } | { ok: false } {
  if (value === undefined || value === null || value === "") {
    return { ok: true, value: null };
  }
  if (typeof value !== "string") {
    issues.push({ path, message: "imageUrl must be a string" });
    return { ok: false };
  }
  const trimmed = value.trim();
  if (!trimmed) return { ok: true, value: null };
  if (!/^https?:\/\//i.test(trimmed) || trimmed.length > 2000) {
    issues.push({ path, message: "imageUrl must be a valid http(s) URL" });
    return { ok: false };
  }
  return { ok: true, value: trimmed };
}
export async function PATCH(
  request: NextRequest,
  { params }: { params: Promise<{ inspectionId: string }> },
) {
  try {
    const { inspectionId } = await params;
    const authorization = await authorizeCurrentUser("inspection.write");
    if (authorization.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHENTICATED");
    if (authorization.status !== "authorized" || authorization.currentUser.employee?.mustResetPassword) return apiErrorResponse("ไม่มีสิทธิ์บันทึกผลตรวจ", 403, "FORBIDDEN");
    const parsed = await readJsonObject(request);
    if (!parsed.ok) return parsed.response;

    const issues: ValidationIssue[] = [];
    const notes =
      parsed.body.notes === undefined
        ? undefined
        : typeof parsed.body.notes === "string"
          ? parsed.body.notes.trim()
          : null;
    const complete = parsed.body.complete;
    const itemsValue = parsed.body.items;
    const missing = parsed.body.missingInspection ?? false;
    if (typeof missing !== "boolean") return apiErrorResponse("ข้อมูลรายการตรวจไม่ถูกต้อง", 400, "INVALID_INPUT");
    const items: InspectionItemInput[] = [];

    if (notes === null) {
      issues.push({ path: "notes", message: "Inspection notes must be a string" });
    }
    if (complete !== undefined && typeof complete !== "boolean") {
      issues.push({ path: "complete", message: "Complete flag must be boolean" });
    }
    if (!Array.isArray(itemsValue)) {
      issues.push({ path: "items", message: "Inspection items must be an array" });
    }
    if (Array.isArray(itemsValue)) {
      itemsValue.forEach((item, index) => {
        if (typeof item !== "object" || item === null || Array.isArray(item)) {
          issues.push({
            path: `items.${index}`,
            message: "Inspection item must be an object",
          });
          return;
        }

        const itemRecord = item as Record<string, unknown>;
        const catalogId =
          typeof itemRecord.catalogId === "string" ? itemRecord.catalogId.trim() : "";
        const description =
          typeof itemRecord.description === "string"
            ? itemRecord.description.trim()
            : "";
        const quantity = Number(itemRecord.quantity);
        const unitPrice = Number(itemRecord.unitPrice);
        const type = itemRecord.type;
        const imageUrlParsed = parseOptionalImageUrl(
          itemRecord.imageUrl,
          `items.${index}.imageUrl`,
          issues,
        );

        if (!catalogId) {
          issues.push({
            path: `items.${index}.catalogId`,
            message: "Inspection catalog id is required",
          });
        }
        if (!description) {
          issues.push({
            path: `items.${index}.description`,
            message: "Inspection item description is required",
          });
        }
        if (!Number.isInteger(quantity) || quantity <= 0 || quantity > 2147483647) {
          issues.push({
            path: `items.${index}.quantity`,
            message: "Inspection item quantity must be greater than 0",
          });
        }
        if (!Number.isFinite(unitPrice) || unitPrice < 0) {
          issues.push({
            path: `items.${index}.unitPrice`,
            message: "Inspection item unit price must be 0 or greater",
          });
        }
        if (
          typeof type !== "string" ||
          !Object.values(InspectionItemType).includes(type as InspectionItemType)
        ) {
          issues.push({
            path: `items.${index}.type`,
            message: "Inspection item type is invalid",
          });
        }

        if (
          catalogId &&
          description &&
          Number.isInteger(quantity) &&
          quantity > 0 && quantity <= 2147483647 &&
          Number.isFinite(unitPrice) &&
          unitPrice >= 0 &&
          typeof type === "string" &&
          Object.values(InspectionItemType).includes(type as InspectionItemType) &&
          imageUrlParsed.ok
        ) {
          items.push({
            catalogId,
            description,
            quantity,
            unitPrice,
            type: type as InspectionItemType,
            imageUrl: imageUrlParsed.value,
          });
        }
      });
    }
    if (issues.length)
      return validationErrorResponse(
        "พบรายการที่ไม่มีในราคากลาง กรุณาเลือกใหม่",
        issues,
      );

    const supabase = await createClient();
    const { data, error } = await supabase.rpc("resident_save_checkout_inspection", {
      p_id: inspectionId,
      p_missing: missing,
      p_notes: notes ?? null,
      p_complete: complete === true,
      p_items: items.map(({ catalogId, quantity, imageUrl }) => ({ catalogId, quantity, imageUrl })),
    });
    if (error?.code === "42501") return apiErrorResponse("ไม่มีสิทธิ์บันทึกหรือปิดงานตรวจห้อง", 403, "FORBIDDEN");
    if (error?.code === "P0002") return apiErrorResponse("ไม่พบรายการตรวจห้อง", 404, "NOT_FOUND");
    if (error?.code === "22023" || error?.code === "22P02" || error?.code === "22003") {
      const messages: Record<string, string> = {
        INVALID_CATALOG: "พบรายการที่ไม่มีในราคากลาง กรุณาเลือกใหม่",
        BOOKING_CLOSED: "งานยังไม่เช็กเอาต์หรือปิดแล้ว ไม่สามารถแก้ไขผลตรวจได้",
        PAYMENT_RESERVED: "มีรายการ QR รอชำระหรือรอตรวจสอบ กรุณาตรวจสอบยอดก่อนลดค่าใช้จ่าย",
        INSPECTION_CHANGED: "รายการตรวจถูกเปลี่ยนแปลง กรุณาโหลดข้อมูลใหม่",
      };
      const conflict = ["BOOKING_CLOSED", "PAYMENT_RESERVED", "INSPECTION_CHANGED"].includes(error.message);
      return apiErrorResponse(messages[error.message] ?? "ข้อมูลรายการตรวจไม่ถูกต้อง", conflict ? 409 : 400, messages[error.message] ? error.message : "INVALID_INPUT");
    }
    if (error || !isRecord(data) || data.success !== true) {
      console.error("Inspection RPC failed", error?.code);
      return apiErrorResponse("ไม่สามารถยืนยันผลบันทึก กรุณาโหลดข้อมูลใหม่", 500, "INTERNAL_ERROR");
    }
    return NextResponse.json({ success: true });
  } catch (error) {
    console.error("PATCH inspection failed", error);
    return apiErrorResponse("ไม่สามารถบันทึกผลตรวจได้", 500, "INTERNAL_ERROR");
  }
}
