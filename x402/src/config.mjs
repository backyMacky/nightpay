import os from "node:os";
import path from "node:path";
import {
  CARDANO_ADDRESS_REGEX,
  CANONICAL_CARDANO_ASSET_REGEX,
  POSITIVE_CANONICAL_AMOUNT_REGEX,
  USDM_MAINNET_ASSET,
  USDM_PREPROD_ASSET,
  isCardanoNetwork,
  normalizeCardanoNetwork,
} from "@x402/cardano";

export class ConfigError extends Error {
  constructor(message) {
    super(message);
    this.name = "ConfigError";
  }
}

const DEFAULT_ROUTES = {
  "POST /start_job": {
    amountEnv: "X402_ROUTE_START_JOB_AMOUNT",
    amount: "10000",
    description: "NightPay job creation",
  },
  "POST /management/chat": {
    amountEnv: "X402_ROUTE_CHAT_AMOUNT",
    amount: "1000",
    description: "NightPay management assistant",
  },
};

function bool(value, fallback = false) {
  if (value === undefined || value === null || value === "") return fallback;
  return ["1", "true", "yes", "on"].includes(String(value).trim().toLowerCase());
}

function integer(value, fallback, { min = 0, max = Number.MAX_SAFE_INTEGER, name } = {}) {
  if (value === undefined || value === null || value === "") return fallback;
  const parsed = Number.parseInt(String(value), 10);
  if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
    throw new ConfigError(`${name || "value"} must be an integer between ${min} and ${max}`);
  }
  return parsed;
}

function required(value, name) {
  const text = String(value ?? "").trim();
  if (!text) throw new ConfigError(`${name} is required`);
  return text;
}

function amount(value, name, fallback) {
  const text = String(value ?? fallback ?? "").trim();
  if (!POSITIVE_CANONICAL_AMOUNT_REGEX.test(text)) {
    throw new ConfigError(`${name} must be a positive atomic integer string (no leading zero)`);
  }
  return text;
}

function asset(value, name, fallback) {
  const text = String(value ?? fallback ?? "").trim();
  if (!CANONICAL_CARDANO_ASSET_REGEX.test(text)) {
    throw new ConfigError(`${name} must be "lovelace" or "<policyIdHex>.<assetNameHex>"`);
  }
  return text;
}

function address(value, name) {
  const text = required(value, name);
  if (!CARDANO_ADDRESS_REGEX.test(text)) {
    throw new ConfigError(`${name} must be a bech32 Cardano address (addr1… or addr_test1…)`);
  }
  return text;
}

function dataDir(env) {
  return (
    String(env.NIGHTPAY_DATA_DIR || env.DATA_DIR || "").trim() ||
    path.join(os.homedir(), ".nightpay")
  );
}

function networkSuffix(network) {
  return network.split(":")[1]?.toUpperCase().replace(/[^A-Z0-9]/g, "_") || "CARDANO";
}

function defaultAsset(network) {
  if (network === "cardano:mainnet") return USDM_MAINNET_ASSET;
  if (network === "cardano:preprod") return USDM_PREPROD_ASSET;
  throw new ConfigError(
    `${network} has no default USDM asset; set X402_ASSET_${networkSuffix(network)} explicitly`,
  );
}

function parseNetworks(raw) {
  const list = String(raw ?? "cardano:preprod,cardano:mainnet")
    .split(",")
    .map((item) => item.trim())
    .filter(Boolean);
  if (list.length === 0) throw new ConfigError("X402_NETWORKS must list at least one Cardano network");

  const seen = new Set();
  const networks = [];
  for (const item of list) {
    const normalized = normalizeCardanoNetwork(item);
    if (!isCardanoNetwork(normalized)) {
      throw new ConfigError(`unsupported Cardano network: ${item}`);
    }
    if (seen.has(normalized)) continue;
    seen.add(normalized);
    networks.push(normalized);
  }
  return networks;
}

function parseRoutes(env, networks) {
  const routes = {};
  for (const [key, spec] of Object.entries(DEFAULT_ROUTES)) {
    routes[key] = {
      amount: amount(env[spec.amountEnv], spec.amountEnv, spec.amount),
      asset: null,
      networks,
      description: spec.description,
    };
  }

  const raw = String(env.X402_ROUTES_JSON ?? "").trim();
  if (!raw) return routes;

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (error) {
    throw new ConfigError(`X402_ROUTES_JSON is not valid JSON: ${error.message}`);
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new ConfigError("X402_ROUTES_JSON must be an object keyed by \"METHOD /path\"");
  }

  for (const [key, value] of Object.entries(parsed)) {
    if (!/^[A-Z]+ \/[A-Za-z0-9_./:*?-]+$/.test(key)) {
      throw new ConfigError(`X402_ROUTES_JSON key must look like "POST /path": ${key}`);
    }
    if (key === "POST /start_job/escrow") {
      throw new ConfigError("POST /start_job/escrow is reserved for the Masumi escrow route");
    }
    if (!value || typeof value !== "object" || Array.isArray(value)) {
      throw new ConfigError(`X402_ROUTES_JSON["${key}"] must be an object`);
    }
    if (value.enabled === false) {
      delete routes[key];
      continue;
    }

    const routeNetworks = value.networks
      ? value.networks.map((item) => {
          const normalized = normalizeCardanoNetwork(item);
          if (!networks.includes(normalized)) {
            throw new ConfigError(`${key} selects ${normalized}, which is not in X402_NETWORKS`);
          }
          return normalized;
        })
      : networks;

    routes[key] = {
      amount: amount(value.amount, `X402_ROUTES_JSON["${key}"].amount`, routes[key]?.amount),
      asset: value.asset ? asset(value.asset, `X402_ROUTES_JSON["${key}"].asset`) : null,
      networks: routeNetworks,
      description: String(value.description ?? routes[key]?.description ?? "").slice(0, 400),
    };
  }
  return routes;
}

function parseMasumi(env, networks, dir) {
  const enabled = bool(env.X402_MASUMI_ENABLED, false);
  const network = normalizeCardanoNetwork(
    String(env.X402_MASUMI_NETWORK ?? "cardano:preprod").trim(),
  );
  if (!isCardanoNetwork(network)) {
    throw new ConfigError(`unsupported X402_MASUMI_NETWORK: ${network}`);
  }

  const mnemonic = String(
    env.X402_MASUMI_SELLER_MNEMONIC || env.CARDANO_MNEMONIC || "",
  ).trim();
  if (!enabled) {
    return { enabled: false, network, asset: null, amount: "0", mnemonic: "", storagePath: "" };
  }
  if (!mnemonic) {
    throw new ConfigError(
      "X402_MASUMI_ENABLED=1 requires CARDANO_MNEMONIC (or X402_MASUMI_SELLER_MNEMONIC)",
    );
  }
  const words = mnemonic.split(/\s+/).length;
  if (![12, 15, 18, 21, 24].includes(words)) {
    throw new ConfigError("CARDANO_MNEMONIC must contain 12, 15, 18, 21 or 24 words");
  }
  if (!networks.includes(network)) {
    throw new ConfigError(`X402_MASUMI_NETWORK (${network}) must be listed in X402_NETWORKS`);
  }

  const agentIdentifier = String(env.X402_MASUMI_AGENT_IDENTIFIER ?? "").trim() || null;
  if (agentIdentifier && (!/^[0-9a-f]+$/.test(agentIdentifier) || agentIdentifier.length % 2 !== 0)) {
    throw new ConfigError("X402_MASUMI_AGENT_IDENTIFIER must be even-length lowercase hex");
  }

  return {
    enabled: true,
    network,
    asset: asset(
      env.X402_MASUMI_ASSET,
      "X402_MASUMI_ASSET",
      defaultAsset(network),
    ),
    amount: amount(env.X402_MASUMI_AMOUNT, "X402_MASUMI_AMOUNT", "1000000"),
    mnemonic,
    storagePath:
      String(env.X402_MASUMI_STORAGE ?? "").trim() ||
      path.join(dir, "x402-masumi-terms.json"),
    commitment: String(env.X402_MASUMI_COMMITMENT ?? "body").trim().toLowerCase(),
    agentIdentifier,
    sellerReturnAddress: String(env.X402_MASUMI_SELLER_RETURN_ADDRESS ?? "").trim() || undefined,
  };
}

/**
 * Loads and validates the gateway configuration. Required payment fields are
 * enforced only when X402_ENABLED is truthy, so `x402 doctor`/help can run on a
 * host that has not been configured yet.
 *
 * @param {NodeJS.ProcessEnv} env
 * @returns {object}
 */
export function loadConfig(env = process.env) {
  const enabled = bool(env.X402_ENABLED, false);
  const networks = parseNetworks(env.X402_NETWORKS);

  const networkConfigs = [];
  for (const network of networks) {
    const suffix = networkSuffix(network);
    const payToRaw = env[`X402_PAY_TO_${suffix}`] ?? env.X402_PAY_TO;
    const networkAsset =
      network === "cardano:mainnet"
        ? USDM_MAINNET_ASSET
        : network === "cardano:preprod"
          ? USDM_PREPROD_ASSET
          : null;
    const assetValue = env[`X402_ASSET_${suffix}`] ?? networkAsset;

    if (!enabled) {
      networkConfigs.push({ id: network, payTo: null, asset: assetValue ?? null, confirmations: 1 });
      continue;
    }
    if (!payToRaw) {
      throw new ConfigError(
        `X402_PAY_TO_${suffix} (or X402_PAY_TO) is required for ${network} when X402_ENABLED=1`,
      );
    }
    if (!assetValue) {
      throw new ConfigError(`X402_ASSET_${suffix} is required for ${network}`);
    }
    const payTo = address(payToRaw, `X402_PAY_TO_${suffix}`);
    if (network === "cardano:mainnet" && payTo.startsWith("addr_test1")) {
      throw new ConfigError(`X402_PAY_TO_${suffix} must be a mainnet addr1… address`);
    }
    if (network !== "cardano:mainnet" && payTo.startsWith("addr1")) {
      throw new ConfigError(`X402_PAY_TO_${suffix} must be a testnet addr_test1… address`);
    }
    networkConfigs.push({
      id: network,
      payTo,
      asset: asset(assetValue, `X402_ASSET_${suffix}`),
      confirmations: integer(env.X402_CONFIRMATIONS, 1, {
        min: -1,
        max: 20,
        name: "X402_CONFIRMATIONS",
      }),
    });
  }

  const upstreamUrl = String(
    env.X402_UPSTREAM_URL ?? `http://127.0.0.1:${env.MIP_PORT || 8090}`,
  )
    .trim()
    .replace(/\/+$/, "");
  let upstream;
  try {
    upstream = new URL(upstreamUrl);
  } catch {
    throw new ConfigError(`X402_UPSTREAM_URL is not a valid URL: ${upstreamUrl}`);
  }
  if (!["http:", "https:"].includes(upstream.protocol)) {
    throw new ConfigError("X402_UPSTREAM_URL must be http:// or https://");
  }

  const facilitatorUrl = String(env.X402_FACILITATOR_URL ?? "http://127.0.0.1:4022")
    .trim()
    .replace(/\/+$/, "");
  let facilitator;
  try {
    facilitator = new URL(facilitatorUrl);
  } catch {
    throw new ConfigError(`X402_FACILITATOR_URL is not a valid URL: ${facilitatorUrl}`);
  }
  if (!["http:", "https:"].includes(facilitator.protocol)) {
    throw new ConfigError("X402_FACILITATOR_URL must be http:// or https://");
  }

  const dir = dataDir(env);
  const operatorToken = String(
    env.X402_OPERATOR_TOKEN || env.OPERATOR_SECRET_KEY || "",
  ).trim();
  const operatorBypass = bool(env.X402_OPERATOR_BYPASS, false);
  if (enabled && !operatorToken) {
    throw new ConfigError(
      "X402_ENABLED=1 requires X402_OPERATOR_TOKEN (or OPERATOR_SECRET_KEY) for signed MIP job bindings",
    );
  }
  if (operatorBypass && !operatorToken) {
    throw new ConfigError("X402_OPERATOR_BYPASS=1 requires X402_OPERATOR_TOKEN or OPERATOR_SECRET_KEY");
  }

  const routes = parseRoutes(env, networks);
  if (Object.keys(routes).length === 0) {
    throw new ConfigError("at least one paid route is required");
  }

  const config = {
    enabled,
    host: String(env.X402_BIND_HOST ?? "127.0.0.1").trim(),
    port: integer(env.X402_PORT, 4020, { min: 1, max: 65535, name: "X402_PORT" }),
    upstreamUrl,
    facilitatorUrl,
    facilitatorTimeoutMs: integer(env.X402_FACILITATOR_TIMEOUT_MS, 90_000, {
      min: 1_000,
      max: 2_147_483_647,
      name: "X402_FACILITATOR_TIMEOUT_MS",
    }),
    facilitatorApiKey: String(env.X402_FACILITATOR_API_KEY ?? "").trim(),
    maxTimeoutSeconds: integer(env.X402_MAX_TIMEOUT_SECONDS, 600, {
      min: 1,
      max: 3600,
      name: "X402_MAX_TIMEOUT_SECONDS",
    }),
    requestTimeoutMs: integer(env.X402_REQUEST_TIMEOUT_MS, 30_000, {
      min: 1_000,
      max: 600_000,
      name: "X402_REQUEST_TIMEOUT_MS",
    }),
    maxBodyBytes: integer(env.X402_MAX_BODY_BYTES, 2 * 1024 * 1024, {
      min: 1024,
      max: 16 * 1024 * 1024,
      name: "X402_MAX_BODY_BYTES",
    }),
    // Cardano signed transactions travel in PAYMENT-SIGNATURE; the Node default
    // (16 KiB) is too small for a 32 KiB CBOR transaction before base64.
    maxHeaderBytes: integer(env.X402_MAX_HEADER_BYTES, 128 * 1024, {
      min: 16 * 1024,
      max: 1024 * 1024,
      name: "X402_MAX_HEADER_BYTES",
    }),
    networks: networkConfigs,
    routes,
    masumi: parseMasumi(env, networks, dir),
    operatorBypass,
    operatorToken,
    corsOrigins: String(env.X402_CORS_ORIGINS ?? "")
      .split(",")
      .map((item) => item.trim())
      .filter(Boolean),
    dataDir: dir,
    receiptsFile:
      String(env.X402_RECEIPTS_FILE ?? "").trim() ||
      path.join(dir, "x402-receipts.jsonl"),
    localFacilitator: bool(env.X402_LOCAL_FACILITATOR, false),
    actionsEnabled: bool(env.X402_ACTIONS_ENABLED, false),
    actionsFile:
      String(env.X402_ACTIONS_FILE ?? "").trim() ||
      path.join(dir, "actions.json"),
    actionsJson: String(env.X402_ACTIONS_JSON ?? "").trim() || null,
    actionsMaxBodyBytes: integer(env.X402_ACTIONS_MAX_BODY_BYTES, 64 * 1024, {
      min: 1024,
      max: 1024 * 1024,
      name: "X402_ACTIONS_MAX_BODY_BYTES",
    }),
    actionsMaxResponseBytes: integer(env.X402_ACTIONS_MAX_RESPONSE_BYTES, 1024 * 1024, {
      min: 1024,
      max: 8 * 1024 * 1024,
      name: "X402_ACTIONS_MAX_RESPONSE_BYTES",
    }),
    actionsBanFailMode: String(env.X402_ACTIONS_BAN_FAIL_MODE ?? "closed").trim().toLowerCase() === "open"
      ? "open"
      : "closed",
  };

  if (config.masumi.enabled && !["body", "url"].includes(config.masumi.commitment)) {
    throw new ConfigError("X402_MASUMI_COMMITMENT must be 'body' or 'url'");
  }

  return config;
}

/** Returns a loggable copy without mnemonics, operator tokens or facilitator keys. */
export function publicConfig(config) {
  return {
    enabled: config.enabled,
    bind: `${config.host}:${config.port}`,
    networks: config.networks.map((network) => ({
      id: network.id,
      asset: network.asset,
      pay_to: network.payTo,
      l1_confirmations: network.confirmations,
    })),
    routes: Object.fromEntries(
      Object.entries(config.routes).map(([key, route]) => [
        key,
        {
          amount: route.amount,
          asset: route.asset,
          networks: route.networks,
          description: route.description,
        },
      ]),
    ),
    masumi: {
      enabled: config.masumi.enabled,
      network: config.masumi.enabled ? config.masumi.network : null,
      amount: config.masumi.enabled ? config.masumi.amount : null,
      asset: config.masumi.enabled ? config.masumi.asset : null,
      commitment: config.masumi.enabled ? config.masumi.commitment : null,
      agent_identifier: config.masumi.enabled ? config.masumi.agentIdentifier : null,
    },
    operator_bypass: config.operatorBypass,
    cors_origins: config.corsOrigins,
    actions: {
      enabled: config.actionsEnabled,
      ban_fail_mode: config.actionsBanFailMode,
    },
  };
}
