import { createHash } from "node:crypto";
import { decodeCardanoTransaction } from "@x402/cardano";
import { actionForPath } from "./actions.mjs";
import { MipActionError, mipOperatorRequest } from "./mip-actions.mjs";

function sha256(value) {
  return createHash("sha256").update(value).digest("hex");
}

export function signatureDigest(rawSignature) {
  return sha256(Buffer.from(String(rawSignature || "")));
}

export function paymentTxHash(paymentPayload) {
  const tx = String(paymentPayload?.payload?.transaction || "");
  if (!tx) return null;
  try {
    const decoded = decodeCardanoTransaction(tx);
    if (decoded?.txHash && /^[0-9a-f]{64}$/i.test(decoded.txHash)) {
      return decoded.txHash.toLowerCase();
    }
  } catch {
    // Synthetic fixtures may not decode as full CBOR; the exact signed bytes
    // still provide a stable transaction identity for replay prevention.
  }
  const fallback = sha256(Buffer.from(tx, "base64"));
  return /^[0-9a-f]{64}$/.test(fallback) ? fallback : null;
}

function transportParts(context) {
  const transport = context?.transportContext || context;
  const http = transport?.request || transport;
  const adapter = http?.adapter || transport?.adapter;
  const req = adapter?.req;
  const pathname = String(http?.path || adapter?.getPath?.() || "");
  const method = String(http?.method || adapter?.getMethod?.() || "").toUpperCase();
  return { http, adapter, req, pathname, method };
}

/** Request fields set by the after-verify hook and read by settle hooks. */
export function claimFromTransport(transportContext) {
  const transport = transportContext?.request || transportContext;
  const adapter = transport?.adapter || transportContext?.adapter;
  const req = adapter?.req;
  return {
    signatureDigest: req?.nightpayClaimSig || "",
    txHash: req?.nightpayClaimTxHash || "",
  };
}

/**
 * Post-verify hook for all paid non-action routes. Reserves the payment in MIP
 * before the handler runs, so concurrent/replayed signatures and alternate
 * nonces over the same signed transaction cannot create duplicate side effects.
 */
export function jobPaymentClaimHook(config, catalog, deps = {}) {
  const mipOptions = { fetchImpl: deps.mipFetchImpl || fetch };
  return async function onAfterVerify(context) {
    const { adapter, req, pathname, method } = transportParts(context);
    if (actionForPath(catalog, method, pathname)) return;
    if (!req) return;
    const rawSignature = String(
      adapter?.getHeader?.("payment-signature") ||
        adapter?.getHeader?.("x-payment") ||
        "",
    ).trim();
    if (!rawSignature) return;

    const paymentPayload = context.paymentPayload || {};
    const txHash = paymentTxHash(paymentPayload);
    if (!txHash) {
      return { abort: true, reason: "invalid_payment_transaction" };
    }
    const sigDigest = signatureDigest(rawSignature);
    const requirements = context.requirements || {};
    try {
      await mipOperatorRequest(
        config,
        "/operator/x402/reserve",
        {
          signature_digest: sigDigest,
          tx_hash: txHash,
          nonce: String(paymentPayload?.payload?.nonce || "").slice(0, 256),
          network: String(requirements.network || ""),
          asset: String(requirements.asset || ""),
          amount: String(requirements.amount || ""),
          route: pathname,
          payer: String(context.result?.payer || ""),
        },
        { ...mipOptions, timeoutMs: 10_000 },
      );
    } catch (error) {
      if (error instanceof MipActionError && error.status === 409) {
        return { abort: true, reason: "duplicate_payment" };
      }
      return { abort: true, reason: "payment_claim_unavailable" };
    }
    req.nightpayClaimSig = sigDigest;
    req.nightpayClaimTxHash = txHash;
  };
}

export async function finalizeClaim(config, signature, { status, txId, payer }, deps = {}) {
  if (!signature) return;
  await mipOperatorRequest(
    config,
    "/operator/x402/finalize",
    {
      signature_digest: signature,
      status,
      tx_id: txId || "",
      payer: payer || "",
    },
    { fetchImpl: deps.mipFetchImpl || fetch, timeoutMs: 10_000 },
  );
}

export async function releaseClaim(config, signature, deps = {}) {
  if (!signature) return;
  await mipOperatorRequest(
    config,
    "/operator/x402/release",
    { signature_digest: signature },
    { fetchImpl: deps.mipFetchImpl || fetch, timeoutMs: 10_000 },
  );
}
