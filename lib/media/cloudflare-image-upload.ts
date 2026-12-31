import { apiErrorResponse, isRecord } from "@/lib/api/validation";
import { authorizeCurrentUser } from "@/lib/auth/authorization-server";
import { readSessionEpochFromClaims } from "@/lib/auth/session-epoch";
import { asUploadFile, extensionForImageMime, sniffImageMime } from "@/lib/media/image-mime";
import { createAdminClient } from "@/lib/supabase/admin";
import { createClient } from "@/lib/supabase/server";
import { NextRequest, NextResponse } from "next/server";

const configs = {
  "inspection-images": { permission: "inspection.write", max: 3 * 1024 * 1024 },
  "product-images": { permission: "catalog.manage", max: 3 * 1024 * 1024 },
  "pos-product-images": { permission: "pos.product.manage", max: 8 * 1024 * 1024 },
} as const;

export async function uploadCatalogImage(request: NextRequest, bucket: keyof typeof configs) {
  const config = configs[bucket];
  try {
    const auth = await authorizeCurrentUser(config.permission);
    if (auth.status === "unauthenticated") return apiErrorResponse("กรุณาเข้าสู่ระบบ", 401, "UNAUTHORIZED");
    if (auth.status !== "authorized" || auth.currentUser.employee?.mustResetPassword) return apiErrorResponse("ไม่มีสิทธิ์อัปโหลดรูป", 403, "FORBIDDEN");
    const session = await createClient();
    const { data: claimsData, error: claimsError } = await session.auth.getClaims();
    const claims = claimsData?.claims;
    const actorId = auth.currentUser.user.id;
    const epoch = readSessionEpochFromClaims(claims ?? null);
    const rawEpoch = claims?.app_metadata?.session_epoch;
    const validEpoch = rawEpoch === undefined || (typeof rawEpoch === "number" && Number.isInteger(rawEpoch) && rawEpoch >= 0 && rawEpoch <= 2147483647) || (typeof rawEpoch === "string" && /^[0-9]{1,10}$/.test(rawEpoch) && Number(rawEpoch) <= 2147483647);
    if (claimsError || !validEpoch || !claims || claims.sub !== actorId || claims.role !== "authenticated" || claims.is_anonymous === true || !auth.currentUser.employee || epoch !== auth.currentUser.employee.sessionEpoch) return apiErrorResponse("กรุณาเข้าสู่ระบบใหม่", 401, "UNAUTHENTICATED");
    const form = await request.formData();
    const file = asUploadFile(form.get("file"));
    if (!file || file.size <= 0) return apiErrorResponse("กรุณาเลือกรูปภาพ", 400, "VALIDATION_ERROR");
    if (file.size > config.max) return apiErrorResponse(`ขนาดรูปต้องไม่เกิน ${config.max / 1024 / 1024} MB`, 400, "VALIDATION_ERROR");
    const bytes = new Uint8Array(await file.arrayBuffer());
    const mime = sniffImageMime(bytes);
    const declared = file.type.toLowerCase();
    // Mobile capture may omit the MIME type; the binary signature remains authoritative.
    if (!mime || (declared && declared !== "application/octet-stream" && (declared === "image/jpg" ? "image/jpeg" : declared) !== mime)) return apiErrorResponse("รองรับเฉพาะไฟล์ JPG, PNG, WEBP หรือ GIF ที่ชนิดไฟล์ถูกต้อง", 400, "VALIDATION_ERROR");
    const admin = createAdminClient();
    const { data: existing, error: bucketError } = await admin.storage.getBucket(bucket);
    if (bucketError || !existing?.public) return apiErrorResponse("ยังไม่ได้ตั้งค่าพื้นที่จัดเก็บรูป", 503, "IMAGE_STORAGE_NOT_CONFIGURED");
    const path = `${Date.now()}-${crypto.randomUUID()}.${extensionForImageMime(mime)}`;
    const { error: uploadError } = await admin.storage.from(bucket).upload(path, bytes, { contentType: mime, upsert: false });
    if (uploadError) {
      console.error("Image upload failed", bucket, uploadError.name);
      return apiErrorResponse("อัปโหลดรูปไม่สำเร็จ", 500, "INTERNAL_ERROR");
    }
    const { data: result, error: auditError } = await admin.rpc("resident_finalize_image_upload", {
      p_bucket: bucket, p_path: path, p_content_type: mime, p_size: bytes.byteLength,
      p_actor_auth_id: actorId, p_session_epoch: epoch,
    });
    if (auditError || !isRecord(result) || result.ok !== true) {
      // Do not expose the URL or blindly delete on ambiguous network errors:
      // storage and SQL are separate services and the audit might have committed.
      console.error("Image audit finalization failed", bucket, auditError?.code);
      return apiErrorResponse("ไม่สามารถยืนยันการบันทึกรูป กรุณาลองใหม่", 500, "IMAGE_AUDIT_FAILED");
    }
    const { data } = admin.storage.from(bucket).getPublicUrl(path);
    return NextResponse.json({ imageUrl: data.publicUrl }, { status: 201 });
  } catch (error) {
    console.error("Image upload request failed", bucket, error instanceof Error ? error.name : "unknown");
    return apiErrorResponse("อัปโหลดรูปไม่สำเร็จ", 500, "INTERNAL_ERROR");
  }
}
