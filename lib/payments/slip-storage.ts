import { createAdminClient } from "@/lib/supabase/admin";

export const PAYMENT_SLIPS_BUCKET = "payment-slips";
import { PAYMENT_SLIP_ALLOWED_TYPES, PAYMENT_SLIP_MAX_BYTES } from "@/lib/payments/slip-validation";
export { PAYMENT_SLIP_ALLOWED_TYPES, PAYMENT_SLIP_MAX_BYTES } from "@/lib/payments/slip-validation";

export async function ensurePrivatePaymentSlipsBucket() {
  const admin = createAdminClient();
  const { data: buckets, error: listError } = await admin.storage.listBuckets();
  if (listError) {
    throw new Error(listError.message);
  }
  const existing = buckets?.find((bucket) => bucket.name === PAYMENT_SLIPS_BUCKET);
  if (existing?.public) throw new Error("Payment slip bucket must be private");
  if (!existing) {
    const { error: createError } = await admin.storage.createBucket(
      PAYMENT_SLIPS_BUCKET,
      {
        public: false,
        fileSizeLimit: PAYMENT_SLIP_MAX_BYTES,
        allowedMimeTypes: [...PAYMENT_SLIP_ALLOWED_TYPES],
      },
    );
    if (createError) {
      throw new Error(createError.message);
    }
  }
  return admin;
}

export async function uploadPaymentSlipObject(input: {
  objectPath: string;
  bytes: Uint8Array;
  contentType: string;
}) {
  const admin = await ensurePrivatePaymentSlipsBucket();
  const { error } = await admin.storage
    .from(PAYMENT_SLIPS_BUCKET)
    .upload(input.objectPath, input.bytes, {
      contentType: input.contentType,
      upsert: false,
    });
  if (error) {
    throw new Error(error.message);
  }
  return admin;
}

export async function removeNewPaymentSlipObject(objectPath: string) {
  const admin = await ensurePrivatePaymentSlipsBucket();
  const { error } = await admin.storage.from(PAYMENT_SLIPS_BUCKET).remove([objectPath]);
  if (error) throw new Error("Payment slip cleanup failed");
}

export async function createPaymentSlipSignedUrl(
  storagePath: string,
  expiresInSeconds = 60,
) {
  const admin = await ensurePrivatePaymentSlipsBucket();
  const { data, error } = await admin.storage
    .from(PAYMENT_SLIPS_BUCKET)
    .createSignedUrl(storagePath, expiresInSeconds);
  if (error || !data?.signedUrl) {
    throw new Error(error?.message ?? "สร้างลิงก์ดูสลิปไม่สำเร็จ");
  }
  return data.signedUrl;
}
