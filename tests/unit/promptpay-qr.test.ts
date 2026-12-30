import assert from "node:assert/strict";
import test from "node:test";

import {
  buildPromptPayPayload,
  buildPromptPayQrDataUrl,
  extractCrcFromPayload,
  formatPromptPayAmount,
} from "../../lib/payments/promptpay-qr";
import {
  isValidPromptPayIdentifier,
  maskPromptPayIdentifier,
  normalizePromptPayIdentifier,
  toPromptPayTarget,
} from "../../lib/settings/promptpay-accounts";

test("normalize and validate phone identifiers", () => {
  assert.equal(normalizePromptPayIdentifier("081-234-5678"), "0812345678");
  assert.equal(isValidPromptPayIdentifier("0812345678", "PHONE"), true);
  assert.equal(isValidPromptPayIdentifier("123", "PHONE"), false);
  assert.equal(toPromptPayTarget("0812345678", "PHONE"), "66812345678");
});

test("mask phone identifier", () => {
  assert.equal(maskPromptPayIdentifier("0812345678", "PHONE"), "081-XXX-5678");
});

test("format amount to two decimals", () => {
  assert.equal(formatPromptPayAmount(100), "100.00");
  assert.equal(formatPromptPayAmount(99.9), "99.90");
  assert.throws(() => formatPromptPayAmount(0));
});

test("payload includes THB currency, amount and CRC", () => {
  const payload = buildPromptPayPayload({
    identifier: "0812345678",
    idType: "PHONE",
    amount: 12.34,
  });
  assert.match(payload, /^000201/);
  assert.match(payload, /5303764/);
  assert.match(payload, /540512\.34/);
  assert.match(payload, /5802TH/);
  const crc = extractCrcFromPayload(payload);
  assert.ok(crc);
  assert.equal(crc?.length, 4);
});

test("national id identifier validates 13 digits", () => {
  assert.equal(
    isValidPromptPayIdentifier("1234567890123", "NATIONAL_ID_OR_TAX_ID"),
    true,
  );
  const payload = buildPromptPayPayload({
    identifier: "1234567890123",
    idType: "NATIONAL_ID_OR_TAX_ID",
    amount: 1,
  });
  assert.ok(extractCrcFromPayload(payload));
});

test("synthetic QR renders a PNG for an exact two-decimal amount", async () => {
  const { dataUrl, payload } = await buildPromptPayQrDataUrl({
    identifier: "0000000000000", idType: "NATIONAL_ID_OR_TAX_ID", amount: 100.25,
  });
  assert.match(payload, /5406100\.25/);
  assert.ok(extractCrcFromPayload(payload));
  assert.ok(dataUrl.startsWith("data:image/png;base64,"));
  assert.equal(Buffer.from(dataUrl.split(",")[1]!, "base64").subarray(0, 8).toString("hex"), "89504e470d0a1a0a");
});

test("payment slip signatures match the declared format and size", async () => {
  const { matchesPaymentSlipSignature, PAYMENT_SLIP_MAX_BYTES } = await import("../../lib/payments/slip-validation");
  assert.equal(matchesPaymentSlipSignature(Uint8Array.from([0xff,0xd8,0xff,0xe0]), "image/jpeg"), true);
  assert.equal(matchesPaymentSlipSignature(Uint8Array.from([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]), "image/png"), true);
  assert.equal(matchesPaymentSlipSignature(Uint8Array.from([0x89,0x50,0x4e,0x47,0,0,0,0]), "image/png"), false);
  assert.equal(matchesPaymentSlipSignature(new TextEncoder().encode("%PDF-1.7"), "application/pdf"), true);
  assert.equal(matchesPaymentSlipSignature(new TextEncoder().encode("%PDF-1.7"), "image/png"), false);
  assert.equal(matchesPaymentSlipSignature(new TextEncoder().encode("RIFF0000WEBP"), "image/webp"), true);
  assert.equal(matchesPaymentSlipSignature(new Uint8Array(0), "image/jpeg"), false);
  assert.equal(matchesPaymentSlipSignature(new Uint8Array(PAYMENT_SLIP_MAX_BYTES + 1), "image/jpeg"), false);
  assert.equal(matchesPaymentSlipSignature(new TextEncoder().encode("GIF89a"), "image/gif"), false);
});
