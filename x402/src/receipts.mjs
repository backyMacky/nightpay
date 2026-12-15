import { createHash } from "node:crypto";
import { appendFile, mkdir } from "node:fs/promises";
import path from "node:path";
import { buildSignedTerms, computeTermsDigest } from "@x402/cardano";

export function termsDigestFor(requirements) {
  const extra = requirements?.extra;
  if (!extra || extra.assetTransferMethod !== "masumi" || !extra.terms) return undefined;
  try {
    return computeTermsDigest(buildSignedTerms(extra, requirements));
  } catch {
    return undefined;
  }
}

const ALLOWED = new Set([
  "ts",
  "event",
  "route",
  "method",
  "network",
  "asset",
  "amount",
  "pay_to",
  "transfer_method",
  "payer_hash",
  "tx",
  "success",
  "status",
  "confirmations",
  "terms_digest",
  "blockchain_identifier",
  "job_id",
  "reason",
  "error",
]);

function clipped(value, max = 512) {
  return String(value).slice(0, max);
}

export function sanitizeRecord(record) {
  const out = {};
  for (const [key, value] of Object.entries(record)) {
    if (!ALLOWED.has(key) || value === undefined) continue;
    if (value === null || typeof value === "boolean" || typeof value === "number") {
      out[key] = value;
    } else {
      out[key] = clipped(value);
    }
  }
  return out;
}

/**
 * Append-only settlement audit log. One JSON object per line; no request
 * bodies, payment signatures or descriptions are recorded.
 */
export function createReceiptWriter(filePath) {
  const target = path.resolve(filePath);
  let chain = Promise.resolve();

  async function append(record) {
    await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
    await appendFile(target, `${JSON.stringify(sanitizeRecord(record))}\n`, {
      encoding: "utf8",
      mode: 0o600,
    });
  }

  return {
    filePath: target,
    write(record) {
      chain = chain.then(
        () => append(record),
        () => append(record),
      );
      return chain;
    },
    flush() {
      return chain;
    },
  };
}

export function settlementRecord({ event, requirements, result, transportContext, jobId }) {
  const request = transportContext?.request;
  return {
    ts: new Date().toISOString(),
    event,
    route: request?.path,
    method: request?.method,
    network: requirements?.network,
    asset: requirements?.asset,
    amount: requirements?.amount,
    pay_to: requirements?.payTo,
    transfer_method:
      typeof requirements?.extra?.assetTransferMethod === "string"
        ? requirements.extra.assetTransferMethod
        : "default",
    payer_hash: result?.payer
      ? createHash("sha256").update(String(result.payer).trim().toLowerCase()).digest("hex")
      : undefined,
    tx: result?.transaction,
    success: result?.success,
    status: result?.extra?.status,
    confirmations: result?.extra?.confirmations,
    terms_digest: termsDigestFor(requirements),
    blockchain_identifier: requirements?.extra?.blockchainIdentifier,
    job_id: jobId,
    reason: result?.errorReason,
    error: result?.errorMessage,
  };
}
