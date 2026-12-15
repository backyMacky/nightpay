import crypto from "node:crypto";
import express from "express";
import { x402HTTPResourceServer, paymentMiddlewareFromHTTPServer } from "@x402/express";
import { HTTPFacilitatorClient, x402ResourceServer } from "@x402/core/server";
import { publicConfig } from "./config.mjs";
import {
  actionAfterVerifyHook,
  actionPreflightHook,
  createActionExecutor,
  executionIdFromContext,
} from "./action-executor.mjs";
import {
  actionCatalogView,
  actionForPath,
  buildActionRoutes,
  loadActionCatalog,
  renderBoardHtml,
} from "./actions.mjs";
import { FileMasumiTermsStorage } from "./masumi-store.mjs";
import { fetchHires, updateActionExecution } from "./mip-actions.mjs";
import {
  claimFromTransport,
  finalizeClaim,
  jobPaymentClaimHook,
  releaseClaim,
} from "./payment-claims.mjs";
import { bindJob, createProxy, extractJobId } from "./proxy.mjs";
import { createReceiptWriter, settlementRecord } from "./receipts.mjs";
import { buildRoutes } from "./routes.mjs";
import { createCardanoScheme } from "./scheme.mjs";

function unsafeRequestPath(req) {
  const raw = String(req.originalUrl || req.url || "");
  const pathname = raw.split("?")[0];
  if (/%2e|%2f|%5c/i.test(pathname)) return true;
  if (pathname.includes("\\") || pathname.includes("//")) return true;
  let decoded;
  try {
    decoded = decodeURIComponent(pathname);
  } catch {
    return true;
  }
  if (decoded.includes("\\")) return true;
  return decoded.split("/").some((segment) => segment === "." || segment === "..");
}

function isLoopback(address) {
  return (
    address === "127.0.0.1" ||
    address === "::1" ||
    (typeof address === "string" && address.startsWith("::ffff:127."))
  );
}

function constantTimeEqual(a, b) {
  const left = Buffer.from(String(a));
  const right = Buffer.from(String(b));
  return left.length === right.length && crypto.timingSafeEqual(left, right);
}

export function isOperatorBypass(req, config) {
  if (!config.operatorBypass || !config.operatorToken) return false;
  if (!isLoopback(req.socket?.remoteAddress)) return false;
  // A reverse proxy (Caddy) also connects from loopback; only direct local
  // operator requests without forwarded headers may use the bypass.
  if (req.get("x-forwarded-for")) return false;
  const match = /^Bearer\s+(.+)$/i.exec(req.get("authorization") || "");
  return Boolean(match && constantTimeEqual(match[1], config.operatorToken));
}

function corsMiddleware(config) {
  const wildcard = config.corsOrigins.includes("*");
  return function cors(req, res, next) {
    const origin = req.get("origin");
    if (origin && (wildcard || config.corsOrigins.includes(origin))) {
      res.setHeader("Access-Control-Allow-Origin", wildcard ? "*" : origin);
      res.setHeader("Vary", "Origin");
    }
    res.setHeader("Access-Control-Expose-Headers", "PAYMENT-REQUIRED, PAYMENT-RESPONSE");
    if (req.method === "OPTIONS") {
      res.setHeader("Access-Control-Allow-Methods", "GET,POST,OPTIONS");
      res.setHeader(
        "Access-Control-Allow-Headers",
        req.get("access-control-request-headers") ||
          "content-type,authorization,payment-signature,x-payment,x-agent-token,idempotency-key",
      );
      return res.status(204).end();
    }
    return next();
  };
}

function facilitatorAuthHeaders(config) {
  if (!config.facilitatorApiKey) return undefined;
  const headers = { Authorization: `Bearer ${config.facilitatorApiKey}` };
  return { verify: headers, settle: headers, supported: headers };
}

function validateSupported(server, config) {
  for (const network of config.networks) {
    const kind = server.getSupportedKind(2, network.id, "exact");
    if (!kind) {
      throw new Error(`facilitator does not advertise exact on ${network.id}`);
    }
    if (config.masumi.enabled && config.masumi.network === network.id) {
      const methods = kind.extra?.assetTransferMethods;
      if (Array.isArray(methods) && !methods.includes("masumi")) {
        throw new Error(`facilitator on ${network.id} does not advertise the masumi transfer method`);
      }
    }
  }
}

async function safeBind(config, record) {
  try {
    await bindJob(config, record);
  } catch (error) {
    console.error(`[x402] job bind failed: ${String(error?.message || error)}`);
  }
}

function actionForTransport(catalog, context) {
  const transport = context?.transportContext;
  const request = transport?.request || transport;
  const method = request?.method || request?.adapter?.getMethod?.();
  const pathname = request?.path || request?.adapter?.getPath?.();
  return actionForPath(catalog, method, pathname);
}

/**
 * Builds the Express app, resource server and proxy. The facilitator must be
 * reachable during construction (`initialize()`), so a misconfigured rail fails
 * closed instead of serving unpaid traffic.
 *
 * @param {object} config
 * @param {object} [deps]
 * @param {object} [deps.facilitatorClient] - A facilitator client (tests inject a mock).
 * @param {(network: object) => object} [deps.schemeFactory] - Custom scheme factory.
 * @param {object} [deps.receiptWriter] - Custom receipt sink.
 * @param {object} [deps.storage] - Custom Masumi terms storage.
 * @param {object} [deps.routes] - Pre-built route table.
 * @param {Function} [deps.fetchImpl] - Proxy fetch implementation.
 * @returns {Promise<{app: import("express").Express, server: object, facilitator: object, routes: object, receipts: object}>}
 */
export async function createApp(config, deps = {}) {
  const storage =
    config.masumi.enabled && !deps.schemeFactory
      ? deps.storage ||
        (await FileMasumiTermsStorage.open({ filePath: config.masumi.storagePath }))
      : null;

  const facilitator =
    deps.facilitatorClient ||
    new HTTPFacilitatorClient({
      url: config.facilitatorUrl,
      timeoutMs: config.facilitatorTimeoutMs,
      createAuthHeaders: facilitatorAuthHeaders(config),
    });

  const server = new x402ResourceServer(facilitator);
  for (const network of config.networks) {
    const scheme = deps.schemeFactory
      ? deps.schemeFactory(network)
      : createCardanoScheme(config, network, storage);
    server.register(network.id, scheme);
  }

  await server.initialize();
  validateSupported(server, config);

  const receipts = deps.receiptWriter || createReceiptWriter(config.receiptsFile);
  if (config.actionsEnabled && !config.operatorToken) {
    throw new Error("X402_ACTIONS_ENABLED=1 requires X402_OPERATOR_TOKEN (or OPERATOR_SECRET_KEY)");
  }
  const catalog = deps.catalog || loadActionCatalog(config, deps.env || process.env);

  server.onAfterSettle(async (context) => {
    try {
      const action = actionForTransport(catalog, context);
      const jobId = action ? undefined : extractJobId(context.transportContext);
      const record = settlementRecord({
        event: "settled",
        requirements: context.requirements,
        result: context.result,
        transportContext: context.transportContext,
        jobId,
      });
      await receipts.write(record);
      if (jobId) {
        await safeBind(config, {
          job_id: jobId,
          status: "settled",
          transfer_method: record.transfer_method,
          network: record.network,
          asset: record.asset,
          amount: record.amount,
          terms_digest: record.terms_digest,
          blockchain_identifier: record.blockchain_identifier,
          tx_id: record.tx,
          payer: record.payer_hash,
        });
      }
      const executionId = executionIdFromContext(context);
      if (executionId) {
        await updateActionExecution(
          config,
          { execution_id: executionId, status: "settled", tx_id: record.tx },
          { fetchImpl: deps.mipFetchImpl || fetch },
        ).catch((error) => {
          console.error(`[x402] action settle record failed: ${error.message}`);
        });
      }
      const claim = claimFromTransport(context.transportContext);
      if (claim.signatureDigest) {
        await finalizeClaim(
          config,
          claim.signatureDigest,
          { status: "settled", txId: record.tx, payer: record.payer_hash },
          { fetchImpl: deps.mipFetchImpl || fetch },
        ).catch((error) => {
          console.error(`[x402] payment claim finalize failed: ${error.message}`);
        });
      }
    } catch (error) {
      // Never abort an already-settled payment because the audit sink failed.
      console.error(`[x402] after-settle bookkeeping failed: ${String(error?.message || error)}`);
    }
  });

  server.onSettleFailure(async (context) => {
    try {
      const action = actionForTransport(catalog, context);
      const jobId = action ? undefined : extractJobId(context.transportContext);
      const result = context.result || {
        success: false,
        errorReason: context.error?.name || "settlement_error",
        errorMessage: context.error?.message,
      };
      const record = settlementRecord({
        event: "settle_failed",
        requirements: context.requirements,
        result,
        transportContext: context.transportContext,
        jobId,
      });
      await receipts.write(record);
      if (jobId) {
        await safeBind(config, {
          job_id: jobId,
          status: "failed",
          transfer_method: record.transfer_method,
          network: record.network,
          asset: record.asset,
          amount: record.amount,
          terms_digest: record.terms_digest,
          tx_id: record.tx,
          payer: record.payer_hash,
          reason: record.reason || record.error,
        });
      }
      const executionId = executionIdFromContext(context);
      if (executionId) {
        await updateActionExecution(
          config,
          {
            execution_id: executionId,
            status: "settlement_failed",
            reason: record.reason || record.error,
          },
          { fetchImpl: deps.mipFetchImpl || fetch },
        ).catch((error) => {
          console.error(`[x402] action settlement failure record failed: ${error.message}`);
        });
      }
      const claim = claimFromTransport(context.transportContext);
      if (claim.signatureDigest) {
        await finalizeClaim(
          config,
          claim.signatureDigest,
          { status: "failed", txId: record.tx, payer: record.payer_hash },
          { fetchImpl: deps.mipFetchImpl || fetch },
        ).catch((error) => {
          console.error(`[x402] payment claim failure record failed: ${error.message}`);
        });
      }
    } catch (error) {
      console.error(`[x402] settle-failure bookkeeping failed: ${String(error?.message || error)}`);
    }
  });

  server.onVerifiedPaymentCanceled(async (context) => {
    const executionId = executionIdFromContext(context);
    if (executionId) {
      await updateActionExecution(
        config,
        {
          execution_id: executionId,
          status: "settlement_failed",
          reason: context.reason || "handler_failed",
        },
        { fetchImpl: deps.mipFetchImpl || fetch },
      ).catch((error) => {
        console.error(`[x402] canceled action record failed: ${error.message}`);
      });
      return;
    }
    const claim = claimFromTransport(context.transportContext);
    if (claim.signatureDigest) {
      await releaseClaim(config, claim.signatureDigest, {
        fetchImpl: deps.mipFetchImpl || fetch,
      }).catch((error) => {
        console.error(`[x402] payment claim release failed: ${error.message}`);
      });
    }
  });

  const routes = {
    ...(deps.routes || buildRoutes(config)),
    ...buildActionRoutes(catalog),
  };
  const httpServer = new x402HTTPResourceServer(server, routes);
  httpServer.onProtectedRequest(actionPreflightHook(config, catalog, deps));
  server.onAfterVerify(actionAfterVerifyHook(config, catalog, deps));
  server.onAfterVerify(jobPaymentClaimHook(config, catalog, deps));
  const middleware = paymentMiddlewareFromHTTPServer(httpServer, undefined, undefined, false);

  const app = express();
  app.disable("x-powered-by");
  app.use((req, res, next) => {
    if (unsafeRequestPath(req)) {
      return res.status(400).json({ error: "unsafe_path" });
    }
    return next();
  });
  app.use(corsMiddleware(config));
  app.use(
    express.json({
      limit: config.maxBodyBytes,
      strict: false,
      verify: (req, _res, buffer) => {
        req.rawBody = Buffer.from(buffer);
      },
    }),
  );

  let supportedCache = null;
  let supportedAt = 0;
  async function supported(force = false) {
    if (!force && supportedCache && Date.now() - supportedAt < 10_000) {
      return supportedCache;
    }
    supportedCache = await facilitator.getSupported();
    supportedAt = Date.now();
    return supportedCache;
  }

  app.get("/x402/health", async (_req, res) => {
    try {
      const supportedResponse = await supported();
      res.json({
        ok: true,
        service: "nightpay-x402",
        facilitator: {
          ok: true,
          kinds: supportedResponse.kinds.map((kind) => ({
            scheme: kind.scheme,
            network: kind.network,
          })),
        },
        networks: config.networks.map((network) => network.id),
        masumi: config.masumi.enabled
          ? { enabled: true, network: config.masumi.network }
          : { enabled: false },
      });
    } catch (error) {
      res.status(503).json({
        ok: false,
        service: "nightpay-x402",
        error: String(error?.message || error).slice(0, 200),
      });
    }
  });

  app.get("/x402/supported", async (_req, res) => {
    try {
      res.json(await supported());
    } catch (error) {
      res.status(503).json({ error: String(error?.message || error).slice(0, 200) });
    }
  });

  app.get("/x402/config", (_req, res) => {
    res.json(publicConfig(config));
  });

  let hiresCache = { at: 0, data: [] };
  async function getHires() {
    if (Date.now() - hiresCache.at < 30_000) return hiresCache.data;
    hiresCache = {
      at: Date.now(),
      data: await fetchHires(config, { fetchImpl: deps.mipFetchImpl || fetch }),
    };
    return hiresCache.data;
  }

  app.get("/actions", async (_req, res) => {
    res.json({ ...actionCatalogView(catalog), hires: await getHires() });
  });

  app.get("/actions/board", async (req, res) => {
    const base = `${req.protocol}://${req.get("host") || "localhost"}`;
    res.setHeader(
      "content-security-policy",
      "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'",
    );
    res.type("html").send(renderBoardHtml(catalog, await getHires(), base));
  });

  app.get("/actions/:id/terms", (req, res) => {
    const action = catalog.byId.get(String(req.params.id));
    if (!action) return res.status(404).json({ error: "action_not_found" });
    res.setHeader("x-nightpay-terms-hash", action.termsHash);
    return res.type("text/plain").send(action.termsText);
  });

  app.get("/actions/:id", (req, res) => {
    const action = catalog.byId.get(String(req.params.id));
    if (!action) return res.status(404).json({ error: "action_not_found" });
    const view = catalog.public.find((item) => item.id === action.id);
    return res.json(view);
  });

  const publicX402Paths = new Set([
    "/x402",
    "/x402/health",
    "/x402/supported",
    "/x402/config",
  ]);
  app.use((req, res, next) => {
    if (req.method === "GET" && publicX402Paths.has(req.path)) return next();
    if (actionForPath(catalog, req.method, req.path)) {
      // Paid actions are never operator-bypassed: the provider call must be paid.
      return middleware(req, res, next);
    }
    if (isOperatorBypass(req, config)) {
      res.setHeader("x-nightpay-x402-bypass", "operator");
      return next();
    }
    return middleware(req, res, next);
  });

  app.use(createActionExecutor(config, catalog, deps));
  app.use(createProxy(config, { fetchImpl: deps.fetchImpl }));

  app.use((error, _req, res, _next) => {
    if (res.headersSent) return;
    if (error?.type === "entity.too.large") {
      return res.status(413).json({ error: "request_too_large" });
    }
    if (error instanceof SyntaxError) {
      return res.status(400).json({ error: "invalid_json" });
    }
    console.error(`[x402] gateway error: ${String(error?.message || error)}`);
    return res.status(500).json({ error: "internal_error" });
  });

  return { app, server, facilitator, httpServer, routes, receipts, actions: catalog };
}
