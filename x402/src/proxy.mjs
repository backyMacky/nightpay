import { createHmac, randomUUID } from "node:crypto";
import { buildSignedTerms, computeTermsDigest } from "@x402/cardano";
import { isMasumiRoutePath } from "./routes.mjs";

const HOP_BY_HOP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "host",
  "content-length",
]);

const X402_REQUEST_HEADERS = new Set([
  "payment-signature",
  "payment-required",
  "payment-response",
  "x-payment",
  "x-payment-signature",
  "x-payment-response",
]);

const X402_RESPONSE_HEADERS = new Set([
  "content-encoding",
  "content-length",
  "transfer-encoding",
  "connection",
]);

function decodeBase64Json(raw) {
  const value = String(raw || "").trim();
  if (!value) return null;
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - (normalized.length % 4)) % 4);
  const text = Buffer.from(padded, "base64").toString("utf8");
  return JSON.parse(text);
}

function termsDigest(requirements) {
  const extra = requirements?.extra;
  if (!extra || extra.assetTransferMethod !== "masumi" || !extra.terms) return undefined;
  try {
    return computeTermsDigest(buildSignedTerms(extra, requirements));
  } catch {
    return undefined;
  }
}

/**
 * Turns the client's PAYMENT-SIGNATURE into the binding headers MIP-003 stores
 * against the created job. The middleware has already verified this payload;
 * this only extracts non-secret identifiers.
 */
export function bindingFromPaymentHeader(raw, requestId = randomUUID()) {
  const headers = {
    "x-nightpay-x402-request-id": requestId,
  };
  if (!raw) return headers;

  let payload;
  try {
    payload = decodeBase64Json(raw);
  } catch {
    return headers;
  }
  const accepted = payload?.accepted || payload?.paymentRequirements || payload?.requirements;
  const extra = accepted?.extra && typeof accepted.extra === "object" ? accepted.extra : {};
  const method =
    typeof extra.assetTransferMethod === "string" ? extra.assetTransferMethod : "default";

  headers["x-nightpay-x402-transfer-method"] = method.slice(0, 32);
  if (accepted?.network) headers["x-nightpay-x402-network"] = String(accepted.network).slice(0, 64);
  if (accepted?.asset) headers["x-nightpay-x402-asset"] = String(accepted.asset).slice(0, 160);
  if (accepted?.amount) headers["x-nightpay-x402-amount"] = String(accepted.amount).slice(0, 64);
  if (typeof extra.blockchainIdentifier === "string") {
    headers["x-nightpay-x402-blockchain-identifier"] = extra.blockchainIdentifier.slice(0, 4096);
  }
  const digest = termsDigest(accepted);
  if (digest) headers["x-nightpay-x402-terms-digest"] = digest;
  return headers;
}

function upstreamPath(req) {
  const raw = String(req.originalUrl || req.url || "/");
  const query = raw.includes("?") ? raw.slice(raw.indexOf("?")) : "";
  if (isMasumiRoutePath(req.method, req.path)) return `/start_job${query}`;
  return `${req.path || "/"}${query}`;
}

function forwardedHeaders(req, config, requestId) {
  const headers = {};
  for (const [key, value] of Object.entries(req.headers)) {
    const lower = key.toLowerCase();
    if (HOP_BY_HOP.has(lower) || X402_REQUEST_HEADERS.has(lower)) continue;
    if (lower === "cookie" || lower.startsWith("x-forwarded-")) continue;
    // Never trust client-supplied NightPay binding headers; only the values
    // derived from the verified payment payload are forwarded below.
    if (lower.startsWith("x-nightpay-")) continue;
    if (value === undefined) continue;
    headers[lower] = Array.isArray(value) ? value.join(", ") : String(value);
  }
  const remote = req.socket?.remoteAddress || "";
  headers["x-forwarded-for"] = remote;
  headers["x-forwarded-proto"] = req.protocol || "http";
  headers["x-forwarded-host"] = req.get("host") || "";
  headers.accept = headers.accept || "application/json";
  const binding = bindingFromPaymentHeader(req.get("PAYMENT-SIGNATURE"), requestId);
  Object.assign(headers, binding);
  if (config.operatorToken) {
    const canonical = [
      binding["x-nightpay-x402-transfer-method"] || "",
      binding["x-nightpay-x402-network"] || "",
      binding["x-nightpay-x402-asset"] || "",
      binding["x-nightpay-x402-amount"] || "",
      binding["x-nightpay-x402-terms-digest"] || "",
      binding["x-nightpay-x402-blockchain-identifier"] || "",
      binding["x-nightpay-x402-request-id"] || "",
    ].join("|");
    headers["x-nightpay-x402-binding-sig"] = createHmac("sha256", config.operatorToken)
      .update(canonical)
      .digest("hex");
  }
  return headers;
}

function requestBody(req) {
  if (["GET", "HEAD"].includes(req.method)) return undefined;
  if (req.rawBody && req.rawBody.length) return req.rawBody;
  if (req.body === undefined || req.body === null) return undefined;
  if (Buffer.isBuffer(req.body)) return req.body;
  if (typeof req.body === "string") return req.body;
  return JSON.stringify(req.body);
}

/**
 * Forwards a request to MIP-003 after payment has been authorized. The client's
 * x402 headers are consumed here and replaced with non-secret binding headers.
 */
export function createProxy(config, { fetchImpl = fetch } = {}) {
  return async function proxy(req, res, next) {
    const requestId = randomUUID();
    const target = new URL(upstreamPath(req), config.upstreamUrl);
    if (target.origin !== new URL(config.upstreamUrl).origin) {
      return res.status(400).json({ error: "invalid_upstream_path" });
    }
    const headers = forwardedHeaders(req, config, requestId);
    const body = requestBody(req);

    try {
      const upstream = await fetchImpl(target, {
        method: req.method,
        headers,
        body,
        redirect: "manual",
        signal: AbortSignal.timeout(config.requestTimeoutMs),
      });

      for (const [key, value] of upstream.headers.entries()) {
        if (X402_RESPONSE_HEADERS.has(key.toLowerCase())) continue;
        res.setHeader(key, value);
      }
      res.status(upstream.status);
      const buffer = Buffer.from(await upstream.arrayBuffer());
      res.end(buffer);
    } catch (error) {
      if (res.headersSent) {
        return next(error);
      }
      res.status(502).json({
        error: "upstream_unreachable",
        detail: String(error?.message || error).slice(0, 200),
      });
    }
  };
}

export function extractJobId(transportContext) {
  const raw = transportContext?.responseBody;
  if (!raw) return undefined;
  try {
    const parsed = JSON.parse(Buffer.from(raw).toString("utf8"));
    return parsed?.job_id || parsed?.jobId || parsed?.id;
  } catch {
    return undefined;
  }
}

/**
 * Records the final settlement state on the MIP-003 job. Best effort: a bind
 * failure is logged but never changes the payment outcome already reported to
 * the client.
 */
export async function bindJob(config, record, { fetchImpl = fetch } = {}) {
  if (!config.operatorToken) {
    console.error("[x402] operator token is not set; job x402 binding skipped");
    return { ok: false, skipped: true };
  }
  if (!record.job_id) return { ok: false, skipped: true };

  const target = new URL("/operator/x402/bind", config.upstreamUrl);
  try {
    const response = await fetchImpl(target, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${config.operatorToken}`,
      },
      body: JSON.stringify(record),
      signal: AbortSignal.timeout(10_000),
    });
    if (!response.ok) {
      console.error(`[x402] bind job ${record.job_id} failed HTTP ${response.status}`);
      return { ok: false, status: response.status };
    }
    return { ok: true };
  } catch (error) {
    console.error(`[x402] bind job ${record.job_id} failed: ${String(error?.message || error)}`);
    return { ok: false, error };
  }
}
