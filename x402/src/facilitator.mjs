import http from "node:http";
import { pathToFileURL } from "node:url";
import { x402Facilitator } from "@x402/core/facilitator";
import { toFacilitatorCardanoSigner } from "@x402/cardano";
import { ExactCardanoScheme } from "@x402/cardano/exact/facilitator";
import { normalizeCardanoNetwork, isCardanoNetwork } from "@x402/cardano";

const BLOCKFROST_BASE = {
  "cardano:mainnet": "https://cardano-mainnet.blockfrost.io/api/v0",
  "cardano:preprod": "https://cardano-preprod.blockfrost.io/api/v0",
  "cardano:preview": "https://cardano-preview.blockfrost.io/api/v0",
};

function suffix(network) {
  return network.split(":")[1]?.toUpperCase().replace(/[^A-Z0-9]/g, "_") || "CARDANO";
}

function bool(value, fallback = false) {
  if (value === undefined || value === null || value === "") return fallback;
  return ["1", "true", "yes", "on"].includes(String(value).trim().toLowerCase());
}

function int(value, fallback) {
  const parsed = Number.parseInt(String(value ?? ""), 10);
  return Number.isInteger(parsed) ? parsed : fallback;
}

function providerFor(network, env) {
  const key = suffix(network);
  const projectId = String(
    env[`BLOCKFROST_PROJECT_ID_${key}`] || env.BLOCKFROST_PROJECT_ID || "",
  ).trim();
  const explicitBlockfrost = String(
    env[`BLOCKFROST_BASE_URL_${key}`] || env.BLOCKFROST_BASE_URL || "",
  ).trim();
  const koios = String(env[`KOIOS_BASE_URL_${key}`] || env.KOIOS_BASE_URL || "").trim();

  if (koios && !explicitBlockfrost && !projectId) {
    return {
      koios: {
        baseUrl: koios,
        token: String(env[`KOIOS_TOKEN_${key}`] || env.KOIOS_TOKEN || "").trim() || undefined,
      },
    };
  }

  const baseUrl = explicitBlockfrost || BLOCKFROST_BASE[network];
  if (!baseUrl) throw new Error(`no Blockfrost or Koios provider configured for ${network}`);
  if (!projectId && baseUrl.startsWith("https://cardano-")) {
    throw new Error(`BLOCKFROST_PROJECT_ID is required for hosted ${network}`);
  }
  return { blockfrost: { baseUrl, projectId: projectId || undefined } };
}

function readJson(req, maxBytes = 65_536) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > maxBytes) {
        reject(Object.assign(new Error("request too large"), { statusCode: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        const text = Buffer.concat(chunks).toString("utf8");
        resolve(text ? JSON.parse(text) : {});
      } catch {
        reject(Object.assign(new Error("invalid JSON"), { statusCode: 400 }));
      }
    });
    req.on("error", reject);
  });
}

function send(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(body),
  });
  res.end(body);
}

/**
 * Creates an in-process Cardano x402 facilitator. This is the local development
 * alternative to the Cardano Foundation Java facilitator; production should
 * usually point `X402_FACILITATOR_URL` at the audited service.
 */
export function createLocalFacilitator(env = process.env) {
  const networks = String(env.FACILITATOR_NETWORKS || "cardano:preprod")
    .split(",")
    .map((item) => normalizeCardanoNetwork(item.trim()))
    .filter(Boolean);
  if (networks.length === 0) throw new Error("FACILITATOR_NETWORKS must list at least one network");
  for (const network of networks) {
    if (!isCardanoNetwork(network)) throw new Error(`unsupported Cardano network: ${network}`);
  }

  const facilitator = new x402Facilitator();
  for (const network of networks) {
    const signer = toFacilitatorCardanoSigner({
      network,
      provider: providerFor(network, env),
      awaitConfirmation: true,
    });
    facilitator.register(
      network,
      new ExactCardanoScheme(signer, {
        acceptMempool: bool(env.X402_ACCEPT_MEMPOOL, false),
        confirmationTimeoutMs: int(env.X402_CONFIRMATION_TIMEOUT_MS, 75_000),
        confirmationPollMs: int(env.X402_CONFIRMATION_POLL_MS, 5_000),
      }),
    );
  }
  return { facilitator, networks };
}

export async function startLocalFacilitator(env = process.env) {
  const { facilitator, networks } = createLocalFacilitator(env);
  const host = String(env.FACILITATOR_BIND_HOST || "127.0.0.1").trim();
  const port = int(env.FACILITATOR_PORT, 4022);

  const server = http.createServer({ maxHeaderSize: 128 * 1024 }, async (req, res) => {
    try {
      const url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
      if (req.method === "GET" && url.pathname === "/supported") {
        return send(res, 200, facilitator.getSupported());
      }
      if (req.method === "GET" && (url.pathname === "/health" || url.pathname === "/actuator/health")) {
        return send(res, 200, { ok: true, networks });
      }
      if (req.method === "POST" && (url.pathname === "/verify" || url.pathname === "/settle")) {
        const body = await readJson(req);
        if (!body?.paymentPayload || !body?.paymentRequirements) {
          return send(res, 400, { error: "paymentPayload and paymentRequirements are required" });
        }
        const result =
          url.pathname === "/verify"
            ? await facilitator.verify(body.paymentPayload, body.paymentRequirements)
            : await facilitator.settle(body.paymentPayload, body.paymentRequirements);
        return send(res, 200, result);
      }
      return send(res, 404, { error: "not_found" });
    } catch (error) {
      const status = error?.statusCode || 500;
      return send(res, status, {
        error: String(error?.message || error).slice(0, 300),
      });
    }
  });

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, resolve);
  });

  return {
    server,
    host,
    port: server.address().port,
    facilitator,
    networks,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  startLocalFacilitator()
    .then(({ host, port, networks }) => {
      console.log(`[x402] local facilitator on http://${host}:${port} (${networks.join(", ")})`);
    })
    .catch((error) => {
      console.error(`[x402] facilitator failed to start: ${String(error?.stack || error)}`);
      process.exit(1);
    });
}
