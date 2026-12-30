import { sniffImageMime } from "@/lib/media/image-mime";

export const PAYMENT_SLIP_MAX_BYTES = 8 * 1024 * 1024;
export const PAYMENT_SLIP_ALLOWED_TYPES = [
  "image/jpeg",
  "image/png",
  "image/webp",
  "application/pdf",
] as const;

export function matchesPaymentSlipSignature(bytes: Uint8Array, type: string): boolean {
  if (!bytes.length || bytes.length > PAYMENT_SLIP_MAX_BYTES) return false;
  if (type === "application/pdf") {
    return bytes.length >= 5 && bytes[0] === 0x25 && bytes[1] === 0x50 &&
      bytes[2] === 0x44 && bytes[3] === 0x46 && bytes[4] === 0x2d;
  }
  if (!PAYMENT_SLIP_ALLOWED_TYPES.some((allowed) => allowed === type)) return false;
  // PNG has an eight-byte signature; enforce the complete signature here.
  if (type === "image/png") {
    return bytes.length >= 8 && [0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]
      .every((value,index) => bytes[index] === value);
  }
  return sniffImageMime(bytes) === type;
}
