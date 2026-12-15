import { createHash, randomUUID } from "node:crypto";
import { decodeCardanoTransaction } from "@x402/cardano";
import { actionForPath } from "./actions.mjs";
import {
  MipActionError,
  preflightAction,
  reserveAction,
  updateActionExecution,
} from "./mip-actions.mjs";

const AGENT_ID = /^[A-Za-z0-9._:@-]{2,128}$/;

function sha256(buffer) {
  return createHash("sha256").update(buffer).digest("hex");
}

function decodePayment(raw) {
  const value = String(raw || "").trim();
  if (!value) return null;
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - (normalized.length % 4)) % 4);
  try {
    return JSON.parse(Buffer.from(padded, "base64").toString("utf8"));
  } catch {
    return null;
  }
}

function headerFromContext(context, name) {
  const transport = context?.transportContext || context;
  const adapter = transport?.adapter || transport?.request?.adapter;
  try {
    return String(adapter?.getHeader?.(name) || "");
  } catch {
    return "";
  }
}

function bodyFromContext(context) {
  const transport = context?.transportContext || context;
  const adapter = transport?.adapter || transport?.request?.adapter;
  try {
    return adapter?.getBody?.();
  } catch {
    return undefined;
  }
}

function pathFromContext(context) {
  const transport = context?.transportContext || context;
  return String(
    transport?.path ||
      transport?.adapter?.getPath?.() ||
      transport?.request?.path ||
      "",
  );
}

function actionFromContext(catalog, context) {
  const transport = context?.transportContext || context;
  const method = String(
    context?.method ||
      transport?.method ||
      transport?.request?.method ||
      transport?.adapter?.getMethod?.() ||
      transport?.request?.adapter?.getMethod?.() ||
      "POST",
  ).toUpperCase();
  return actionForPath(catalog, method, pathFromContext(context));
}

function sendError(res, error) {
  const status = error instanceof MipActionError ? error.status : 500;
  if (status === 409) return res.status(409).json({ error: "payment_already_used" });
  if (status === 403) return res.status(403).json({ error: "actor_banned" });
  if (status === 401) return res.status(401).json({ error: "agent_identity_invalid" });
  if (status === 400) return res.status(400).json({ error: "invalid_action_request" });
  return res.status(503).json({ error: "action_governance_unavailable" });
}

async function readCapped(response, maxBytes) {
  const declared = Number(response.headers.get("content-length") || 0);
  if (Number.isFinite(declared) && declared > maxBytes) {
    throw Object.assign(new Error("declared response too large"), { code: "too_large" });
  }
  if (response.body && typeof response.body.getReader === "function") {
    const reader = response.body.getReader();
    const chunks = [];
    let size = 0;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > maxBytes) {
          await reader.cancel().catch(() => {});
          throw Object.assign(new Error("response too large"), { code: "too_large" });
        }
        chunks.push(Buffer.from(value));
      }
    } finally {
      reader.releaseLock?.();
    }
    return Buffer.concat(chunks);
  }
  const buffer = Buffer.from(await response.arrayBuffer());
  if (buffer.length > maxBytes) {
    throw Object.assign(new Error("response too large"), { code: "too_large" });
  }
  return buffer;
}

function providerHeaders(action, executionId, contentType) {
  const headers = {
    accept: "application/json",
    "user-agent": "nightpay-x402/0.6.0",
    "x-nightpay-action-id": action.id,
    "x-nightpay-execution-id": executionId,
    ...action.providerConfig.authHeaders,
  };
  if (contentType) headers["content-type"] = contentType;
  return headers;
}

/**
 * Pre-payment hook: reject a banned/identified agent before any 402 challenge.
 * An anonymous first request is allowed through so it can learn the price/terms;
 * the after-verify hook then requires the agent identity and checks the payer.
 */
export function actionPreflightHook(config, catalog, deps = {}) {
  const mipOptions = { fetchImpl: deps.mipFetchImpl || fetch };
  return async function onProtectedRequest(context) {
    const action = actionFromContext(catalog, context);
    if (!action) return;
    const agentId = headerFromContext(context, "x-nightpay-agent-id").trim();
    const agentToken = headerFromContext(context, "x-agent-token").trim();
    const termsHash = headerFromContext(context, "x-nightpay-terms-accept").trim();
    if (termsHash && termsHash !== action.termsHash) {
      return { abort: true, reason: "terms_mismatch" };
    }
    if (!agentToken) return;
    if (agentId && !AGENT_ID.test(agentId)) {
      return { abort: true, reason: "invalid_agent_id" };
    }
    try {
      const result = await preflightAction(
        config,
        { action_id: action.id, agent_id: agentId || undefined, agent_token: agentToken },
        mipOptions,
      );
      if (!result.allowed) {
        return { abort: true, reason: result.reason || "banned_actor" };
      }
    } catch (error) {
      if (error instanceof MipActionError && error.status === 403) {
        return { abort: true, reason: "banned_actor" };
      }
      if (error instanceof MipActionError && error.status === 401) {
        return { abort: true, reason: "agent_identity_invalid" };
      }
      if (config.actionsBanFailMode === "open") {
        console.error(`[x402] action preflight failed open: ${error.message}`);
        return;
      }
      return { abort: true, reason: "preflight_unavailable" };
    }
  };
}

/** Post-verify hook: enforce terms and payer/agent bans before settlement. */
export function actionAfterVerifyHook(config, catalog, deps = {}) {
  const mipOptions = { fetchImpl: deps.mipFetchImpl || fetch };
  return async function onAfterVerify(context) {
    const action = actionFromContext(catalog, context);
    if (!action) return;
    const agentId = headerFromContext(context, "x-nightpay-agent-id").trim();
    const agentToken = headerFromContext(context, "x-agent-token").trim();
    const headerTerms = headerFromContext(context, "x-nightpay-terms-accept").trim();
    const body = bodyFromContext(context);
    const bodyTerms = body && typeof body === "object" ? String(body.accept_terms || "").trim() : "";
    const acceptedTerms = headerTerms || bodyTerms;
    if (acceptedTerms !== action.termsHash) {
      return { abort: true, reason: "terms_not_accepted" };
    }
    if (action.requiresAgentId && !agentToken) {
      return { abort: true, reason: "agent_identity_required" };
    }
    const payer = String(context.result?.payer || "");
    const transport = context.transportContext;
    const adapter = transport?.adapter || transport?.request?.adapter;
    if (adapter?.req && payer) adapter.req.nightpayX402Payer = payer;
    try {
      const result = await preflightAction(
        config,
        {
          action_id: action.id,
          agent_id: agentToken ? agentId || undefined : undefined,
          agent_token: agentToken || undefined,
          payer: payer || undefined,
        },
        mipOptions,
      );
      if (!result.allowed) {
        return { abort: true, reason: result.reason || "banned_actor" };
      }
    } catch (error) {
      if (error instanceof MipActionError && error.status === 403) {
        return { abort: true, reason: "banned_actor" };
      }
      if (error instanceof MipActionError && error.status === 401) {
        return { abort: true, reason: "agent_identity_invalid" };
      }
      if (config.actionsBanFailMode === "open") {
        console.error(`[x402] action verify preflight failed open: ${error.message}`);
        return;
      }
      return { abort: true, reason: "preflight_unavailable" };
    }
  };
}

/**
 * Executes a paid action after the x402 middleware has verified/authorized it.
 * The provider credential and URL stay in this process; client auth is never
 * forwarded. The payment signature is reserved before the provider call.
 */
export function createActionExecutor(config, catalog, deps = {}) {
  const providerFetch = deps.fetchImpl || fetch;
  const mipOptions = { fetchImpl: deps.mipFetchImpl || fetch };

  return async function actionExecutor(req, res, next) {
    const action = actionForPath(catalog, req.method, req.path);
    if (!action) return next();

    let executionId = randomUUID();
    const payer = String(req.nightpayX402Payer || "").trim();
    const agentId = String(req.get("x-nightpay-agent-id") || "").trim();
    const agentToken = String(req.get("x-agent-token") || "").trim();
    const bodyTerms =
      req.body && typeof req.body === "object"
        ? String(req.body.accept_terms || "").trim()
        : "";
    const termsHash = String(req.get("x-nightpay-terms-accept") || "").trim() || bodyTerms;
    if (termsHash !== action.termsHash) {
      return res.status(400).json({ error: "terms_not_accepted" });
    }
    if (action.requiresAgentId && !agentToken) {
      return res.status(400).json({ error: "agent_identity_required" });
    }

    const signature = String(req.get("PAYMENT-SIGNATURE") || "").trim();
    const payment = decodePayment(signature);
    if (!payment || !payment.accepted) {
      return res.status(402).json({ error: "payment_required" });
    }
    const accepted = payment.accepted;
    const nonce = String(payment.payload?.nonce || "").trim();
    if (!nonce) {
      return res.status(400).json({ error: "payment_nonce_required" });
    }
    let txHash;
    try {
      const tx = String(payment.payload?.transaction || "");
      if (!tx) throw new Error("missing transaction");
      try {
        txHash = String(decodeCardanoTransaction(tx).txHash || "").toLowerCase();
      } catch {
        // Synthetic fixtures may not decode as full CBOR; hashing the exact
        // signed bytes still makes alternate-nonce replay impossible.
        txHash = sha256(Buffer.from(tx, "base64"));
      }
      if (!/^[0-9a-f]{64}$/.test(txHash)) throw new Error("invalid tx hash");
    } catch {
      return res.status(400).json({ error: "invalid_payment_transaction" });
    }
    const requirement = action.accepts.find((item) => item.network === accepted.network);
    if (
      !requirement ||
      String(accepted.asset) !== String(requirement.price.asset) ||
      String(accepted.amount) !== String(requirement.price.amount) ||
      String(accepted.payTo) !== String(requirement.payTo)
    ) {
      return res.status(400).json({ error: "accepted_requirements_mismatch" });
    }

    const body = req.rawBody && req.rawBody.length
      ? req.rawBody
      : req.body
        ? Buffer.from(JSON.stringify(req.body))
        : Buffer.alloc(0);
    if (body.length > action.maxBodyBytes) {
      return res.status(413).json({ error: "action_request_too_large" });
    }
    const requestHash = sha256(body);

    let reservation;
    try {
      reservation = await reserveAction(
        config,
        {
          execution_id: executionId,
          action_id: action.id,
          signature_digest: sha256(Buffer.from(signature)),
          tx_hash: txHash,
          nonce: nonce.slice(0, 256),
          agent_id: agentToken ? agentId || undefined : undefined,
          agent_token: agentToken || undefined,
          payer: payer || undefined,
          network: accepted.network,
          asset: accepted.asset,
          amount: accepted.amount,
          terms_hash: action.termsHash,
          ban_policy: action.banPolicy,
        },
        mipOptions,
      );
    } catch (error) {
      return sendError(res, error);
    }
    // A retried payment may reuse a failed execution row; always trust the id
    // MIP actually reserved so downstream updates/headers stay consistent.
    executionId = String(reservation?.execution_id || executionId);
    res.setHeader("x-nightpay-execution-id", executionId);

    const providerOrigin = new URL(action.providerConfig.baseUrl).origin;
    const target = new URL(action.path, action.providerConfig.baseUrl);
    if (target.origin !== providerOrigin) {
      await updateActionExecution(
        config,
        {
          execution_id: executionId,
          status: "failed",
          request_hash: requestHash,
          reason: "provider_origin_mismatch",
        },
        mipOptions,
      ).catch(() => {});
      return res.status(500).json({ error: "action_provider_misconfigured" });
    }
    let providerResponse;
    try {
      providerResponse = await providerFetch(target, {
        method: action.method,
        headers: providerHeaders(
          action,
          executionId,
          action.method === "GET" ? null : "application/json",
        ),
        body: action.method === "GET" ? undefined : body,
        redirect: "error",
        signal: AbortSignal.timeout(action.timeoutMs),
      });
    } catch (error) {
      await updateActionExecution(
        config,
        {
          execution_id: executionId,
          status: "failed",
          request_hash: requestHash,
          reason: `provider_unreachable:${String(error?.message || error).slice(0, 120)}`,
        },
        mipOptions,
      ).catch(() => {});
      return res.status(502).json({ error: "action_provider_unreachable" });
    }

    let responseBuffer;
    try {
      responseBuffer = await readCapped(providerResponse, action.maxResponseBytes);
    } catch (error) {
      await updateActionExecution(
        config,
        {
          execution_id: executionId,
          status: "failed",
          upstream_status: providerResponse.status,
          request_hash: requestHash,
          reason: error?.code === "too_large"
            ? "provider_response_too_large"
            : "provider_response_read_failed",
        },
        mipOptions,
      ).catch(() => {});
      return res.status(502).json({
        error: error?.code === "too_large"
          ? "action_response_too_large"
          : "action_response_read_failed",
      });
    }

    const responseHash = sha256(responseBuffer);
    const success = providerResponse.status >= 200 && providerResponse.status < 400;
    try {
      await updateActionExecution(
        config,
        {
          execution_id: executionId,
          status: success ? "executed" : "failed",
          upstream_status: providerResponse.status,
          request_hash: requestHash,
          response_hash: responseHash,
          reason: success ? undefined : `provider_status_${providerResponse.status}`,
        },
        mipOptions,
      );
    } catch (error) {
      if (success) {
        // Fail closed: do not settle a paid action we could not record.
        return sendError(res, error);
      }
      console.error(`[x402] failed action record rejected: ${error.message}`);
    }

    res.status(providerResponse.status);
    res.setHeader(
      "content-type",
      providerResponse.headers.get("content-type") || "application/json",
    );
    res.setHeader("x-nightpay-action-id", action.id);
    res.end(responseBuffer);
  };
}

export function executionIdFromContext(context) {
  const headers = context?.transportContext?.responseHeaders || {};
  for (const [key, value] of Object.entries(headers)) {
    if (key.toLowerCase() === "x-nightpay-execution-id") return String(value);
  }
  return undefined;
}
