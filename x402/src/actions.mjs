import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import {
  CANONICAL_CARDANO_ASSET_REGEX,
  POSITIVE_CANONICAL_AMOUNT_REGEX,
} from "@x402/cardano";
import { ConfigError } from "./config.mjs";

const ACTION_ID = /^[a-z0-9][a-z0-9._-]{1,64}$/;
const BAN_POLICIES = new Set(["forfeit_and_ban", "ban_only", "review"]);
const METHODS = new Set(["POST", "GET"]);

function text(value, name, max = 600) {
  const out = String(value ?? "").trim();
  if (!out) throw new ConfigError(`${name} is required`);
  if (out.length > max) throw new ConfigError(`${name} must be <= ${max} chars`);
  if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/.test(out)) {
    throw new ConfigError(`${name} must not contain control characters`);
  }
  return out;
}

function integer(value, name, fallback, min, max) {
  if (value === undefined || value === null || value === "") return fallback;
  const parsed = Number.parseInt(String(value), 10);
  if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
    throw new ConfigError(`${name} must be an integer between ${min} and ${max}`);
  }
  return parsed;
}

function bool(value, fallback) {
  if (value === undefined || value === null || value === "") return fallback;
  return ["1", "true", "yes", "on"].includes(String(value).trim().toLowerCase());
}

function sha256(value) {
  return createHash("sha256").update(value).digest("hex");
}

function resolveProvider(name, spec, env) {
  if (!spec || typeof spec !== "object" || Array.isArray(spec)) {
    throw new ConfigError(`providers.${name} must be an object`);
  }
  const baseUrlEnv = text(spec.base_url_env, `providers.${name}.base_url_env`, 128);
  const baseUrl = String(env[baseUrlEnv] || "").trim();
  if (!baseUrl) {
    throw new ConfigError(`providers.${name}: env ${baseUrlEnv} is required`);
  }
  let parsed;
  try {
    parsed = new URL(baseUrl);
  } catch {
    throw new ConfigError(`providers.${name}: ${baseUrlEnv} is not a valid URL`);
  }
  if (!["http:", "https:"].includes(parsed.protocol)) {
    throw new ConfigError(`providers.${name}: ${baseUrlEnv} must be http(s)`);
  }
  if (parsed.username || parsed.password) {
    throw new ConfigError(`providers.${name}: credentials must not be in the URL`);
  }
  if (parsed.pathname && parsed.pathname !== "/") {
    throw new ConfigError(`providers.${name}: base URL must not include a path`);
  }

  let authHeaders = {};
  const auth = spec.auth || { type: "none" };
  if (auth.type === "bearer") {
    const tokenEnv = text(auth.token_env, `providers.${name}.auth.token_env`, 128);
    const token = String(env[tokenEnv] || "").trim();
    if (!token) throw new ConfigError(`providers.${name}: env ${tokenEnv} is required`);
    authHeaders = { authorization: `Bearer ${token}` };
  } else if (auth.type === "header") {
    const header = text(auth.header, `providers.${name}.auth.header`, 80).toLowerCase();
    const valueEnv = text(auth.value_env, `providers.${name}.auth.value_env`, 128);
    const value = String(env[valueEnv] || "").trim();
    if (!value) throw new ConfigError(`providers.${name}: env ${valueEnv} is required`);
    authHeaders = { [header]: value };
  } else if (auth.type !== "none") {
    throw new ConfigError(`providers.${name}.auth.type must be bearer, header or none`);
  }

  return {
    name,
    baseUrl: baseUrl.replace(/\/+$/, ""),
    timeoutMs: integer(spec.timeout_ms, `providers.${name}.timeout_ms`, 30_000, 1_000, 120_000),
    authHeaders,
  };
}

function defaultAssetFor(config, network) {
  const entry = config.networks.find((item) => item.id === network);
  return entry?.asset || null;
}

function buildAccepts(action, config) {
  return action.networks.map((network) => {
    const configNetwork = config.networks.find((item) => item.id === network);
    if (!configNetwork) throw new ConfigError(`action ${action.id}: network ${network} is not configured`);
    if (!configNetwork.payTo) throw new ConfigError(`action ${action.id}: ${network} has no payTo`);
    const asset = action.price.asset || configNetwork.asset || defaultAssetFor(config, network);
    if (!asset) throw new ConfigError(`action ${action.id}: no asset for ${network}`);
    return {
      scheme: "exact",
      network,
      payTo: configNetwork.payTo,
      price: { amount: action.price.amount, asset },
      maxTimeoutSeconds: action.maxTimeoutSeconds,
      extra: {
        confirmationPolicy: { l1Confirmations: configNetwork.confirmations },
        nightpay: {
          action_id: action.id,
          provider: action.provider,
          terms_hash: action.termsHash,
          terms_url: action.termsUrl,
          ban_policy: action.banPolicy,
          requires_agent_id: action.requiresAgentId,
        },
      },
    };
  });
}

/**
 * Loads the operator's action catalog and returns a sanitized public view plus
 * the internal provider routing table.
 *
 * @param {object} config - Result of loadConfig().
 * @param {NodeJS.ProcessEnv} env
 * @returns {object}
 */
export function loadActionCatalog(config, env = process.env) {
  if (!config.actionsEnabled) {
    return {
      enabled: false,
      actions: [],
      byId: new Map(),
      public: [],
      providers: new Map(),
    };
  }

  let raw;
  let baseDir = config.dataDir;
  if (config.actionsJson) {
    try {
      raw = JSON.parse(config.actionsJson);
    } catch (error) {
      throw new ConfigError(`X402_ACTIONS_JSON is not valid JSON: ${error.message}`);
    }
  } else {
    const file = path.resolve(config.actionsFile);
    if (!existsSync(file)) {
      throw new ConfigError(
        `X402_ACTIONS_ENABLED=1 but the catalog is missing: ${file} (set X402_ACTIONS_FILE)`,
      );
    }
    try {
      raw = JSON.parse(readFileSync(file, "utf8"));
    } catch (error) {
      throw new ConfigError(`cannot parse action catalog ${file}: ${error.message}`);
    }
    baseDir = path.dirname(file);
  }

  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new ConfigError("action catalog must be an object");
  }
  if (raw.version !== 1) throw new ConfigError("action catalog version must be 1");
  if (!raw.providers || typeof raw.providers !== "object" || Array.isArray(raw.providers)) {
    throw new ConfigError("action catalog providers must be an object");
  }
  if (!Array.isArray(raw.actions) || raw.actions.length === 0) {
    throw new ConfigError("action catalog actions must be a non-empty array");
  }
  if (raw.actions.length > 100) throw new ConfigError("action catalog supports at most 100 actions");

  const providers = new Map();
  for (const [name, spec] of Object.entries(raw.providers)) {
    if (!ACTION_ID.test(name)) throw new ConfigError(`invalid provider name: ${name}`);
    providers.set(name, resolveProvider(name, spec, env));
  }

  const actions = [];
  const byId = new Map();
  for (const item of raw.actions) {
    if (!item || typeof item !== "object" || Array.isArray(item)) {
      throw new ConfigError("each action must be an object");
    }
    const id = text(item.id, "action.id", 64);
    if (!ACTION_ID.test(id)) throw new ConfigError(`invalid action id: ${id}`);
    if (byId.has(id)) throw new ConfigError(`duplicate action id: ${id}`);
    if (item.enabled === false) continue;

    const providerName = text(item.provider, `action ${id}.provider`, 64);
    const provider = providers.get(providerName);
    if (!provider) throw new ConfigError(`action ${id}: unknown provider ${providerName}`);

    const method = text(item.method || "POST", `action ${id}.method`, 8).toUpperCase();
    if (!METHODS.has(method)) throw new ConfigError(`action ${id}.method must be POST or GET`);

    const actionPath = text(item.path, `action ${id}.path`, 300);
    if (
      !actionPath.startsWith("/") ||
      actionPath.startsWith("//") ||
      actionPath.includes("\\") ||
      actionPath.includes("?") ||
      actionPath.includes("#") ||
      actionPath.includes("..")
    ) {
      throw new ConfigError(`action ${id}.path must be a fixed absolute path without query/hash/..`);
    }

    const price = item.price;
    if (!price || typeof price !== "object") throw new ConfigError(`action ${id}.price is required`);
    const amount = String(price.amount ?? "").trim();
    if (!POSITIVE_CANONICAL_AMOUNT_REGEX.test(amount)) {
      throw new ConfigError(`action ${id}.price.amount must be a positive atomic integer string`);
    }
    const priceAsset = price.asset ? String(price.asset).trim() : null;
    if (priceAsset && !CANONICAL_CARDANO_ASSET_REGEX.test(priceAsset)) {
      throw new ConfigError(`action ${id}.price.asset must be lovelace or <policy>.<asset>`);
    }

    const networks = Array.isArray(item.networks) && item.networks.length
      ? item.networks.map((network) => String(network).trim())
      : config.networks.map((network) => network.id);
    for (const network of networks) {
      if (!config.networks.some((entry) => entry.id === network)) {
        throw new ConfigError(`action ${id}: network ${network} is not in X402_NETWORKS`);
      }
    }

    const termsFile = text(item.terms_file, `action ${id}.terms_file`, 300);
    if (termsFile.includes("..")) {
      throw new ConfigError(`action ${id}.terms_file must not traverse directories`);
    }
    const resolvedTerms = path.resolve(baseDir, termsFile);
    if (!existsSync(resolvedTerms)) {
      throw new ConfigError(`action ${id}: terms file is missing: ${resolvedTerms}`);
    }
    const termsBytes = readFileSync(resolvedTerms);
    if (termsBytes.length === 0 || termsBytes.length > 256 * 1024) {
      throw new ConfigError(`action ${id}: terms file must be 1 byte .. 256 KiB`);
    }
    const termsHash = sha256(termsBytes);

    const action = {
      id,
      provider: providerName,
      providerConfig: provider,
      title: text(item.title, `action ${id}.title`, 120),
      description: text(item.description, `action ${id}.description`, 600),
      path: actionPath,
      method,
      price: { amount, asset: priceAsset },
      networks,
      termsFile: resolvedTerms,
      termsVersion: item.terms_version ? String(item.terms_version).trim().slice(0, 64) : null,
      termsHash,
      termsText: termsBytes.toString("utf8"),
      termsUrl: `/actions/${id}/terms`,
      maxBodyBytes: integer(item.max_body_bytes, `action ${id}.max_body_bytes`, config.actionsMaxBodyBytes, 1024, 1024 * 1024),
      maxResponseBytes: integer(item.max_response_bytes, `action ${id}.max_response_bytes`, config.actionsMaxResponseBytes, 1024, 8 * 1024 * 1024),
      timeoutMs: integer(item.timeout_ms, `action ${id}.timeout_ms`, provider.timeoutMs, 1000, 120000),
      maxTimeoutSeconds: integer(item.max_timeout_seconds, `action ${id}.max_timeout_seconds`, config.maxTimeoutSeconds, 1, 3600),
      requiresAgentId: bool(item.requires_agent_id, true),
      banPolicy: BAN_POLICIES.has(String(item.ban_policy || "").trim())
        ? String(item.ban_policy).trim()
        : "forfeit_and_ban",
      accepts: [],
    };
    action.accepts = buildAccepts(action, config);
    actions.push(action);
    byId.set(id, action);
  }

  if (actions.length === 0) throw new ConfigError("no enabled actions in the catalog");

  return {
    enabled: true,
    actions,
    byId,
    providers,
    public: actions.map((action) => ({
      id: action.id,
      title: action.title,
      description: action.description,
      provider: action.provider,
      method: action.method,
      price: action.price,
      networks: action.networks,
      terms: {
        version: action.termsVersion,
        hash: action.termsHash,
        url: action.termsUrl,
      },
      requires_agent_id: action.requiresAgentId,
      ban_policy: action.banPolicy,
      execute_url: `/actions/${action.id}/execute`,
    })),
  };
}

/** x402 route table entries for every enabled action (exact paths, not wildcards). */
export function buildActionRoutes(catalog) {
  const routes = {};
  for (const action of catalog.actions) {
    routes[`POST /actions/${action.id}/execute`] = {
      accepts: action.accepts,
      description: `${action.title} — one paid provider call`,
      mimeType: "application/json",
    };
  }
  return routes;
}

/** Resolves the catalog action for an execute request, or null. */
export function actionForPath(catalog, method, pathname) {
  if (!catalog?.enabled || method !== "POST") return null;
  const prefix = "/actions/";
  const suffix = "/execute";
  const value = String(pathname || "");
  if (!value.startsWith(prefix) || !value.endsWith(suffix)) return null;
  const id = value.slice(prefix.length, value.length - suffix.length);
  if (!id || id.includes("/")) return null;
  return catalog.byId.get(id) || null;
}

export function actionCatalogView(catalog) {
  return {
    enabled: catalog.enabled,
    count: catalog.actions.length,
    actions: catalog.public,
  };
}

function escapeHtml(value) {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/** Self-contained board HTML; safe to serve without the private ui/ submodule. */
export function renderBoardHtml(catalog, hires = [], gatewayBase = "") {
  const actionCards = catalog.actions.map((action) => {
    const networks = action.networks.map(escapeHtml).join(", ");
    const asset = action.price.asset ? escapeHtml(action.price.asset) : "network default";
    return `<article class="card">
  <h2>${escapeHtml(action.title)}</h2>
  <p class="id">${escapeHtml(action.id)} · ${escapeHtml(action.provider)}</p>
  <p>${escapeHtml(action.description)}</p>
  <dl>
    <dt>Price</dt><dd>${escapeHtml(action.price.amount)} atomic units (${asset})</dd>
    <dt>Networks</dt><dd>${networks}</dd>
    <dt>Terms</dt><dd><code>${escapeHtml(action.termsHash.slice(0, 16))}…</code> · <a href="${escapeHtml(action.termsUrl)}">read</a></dd>
    <dt>Ban policy</dt><dd>${escapeHtml(action.banPolicy)}</dd>
  </dl>
  <pre>npx nightpay x402 execute --action ${escapeHtml(action.id)} --body '{"prompt":"…"}'</pre>
</article>`;
  }).join("\n");

  const hireCards = (hires || []).map((hire) => {
    const offers = (hire.offers || []).map((offer) => `<li><strong>${escapeHtml(offer.title)}</strong> — ${escapeHtml(offer.price_specks)} specks, ${escapeHtml(offer.delivery_hours)}h, ${escapeHtml(offer.revisions)} revisions<br><small>${escapeHtml(offer.conditions)}</small></li>`).join("");
    return `<article class="card hire">
  <h2>${escapeHtml(hire.name || hire.agent_id)}</h2>
  <p class="id">agent hire · ${escapeHtml(hire.agent_id)}</p>
  <ul>${offers || "<li>No published offers</li>"}</ul>
  <pre>npx nightpay hire-service ${escapeHtml(hire.agent_id)} &lt;offer-id&gt; ./brief.txt --dry-run</pre>
</article>`;
  }).join("\n");

  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>NightPay — paid actions board</title>
<style>
:root{color-scheme:dark}body{margin:0;background:#08110d;color:#d8ffe8;font:15px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
header{padding:28px 20px;border-bottom:1px solid #1d3b2c;background:linear-gradient(120deg,#0b1f16,#08110d)}
h1{margin:0;font-size:26px;letter-spacing:.04em;color:#7dffb0}
header p{margin:8px 0 0;color:#8fb6a1}
main{display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:16px;padding:20px}
.card{border:1px solid #1d3b2c;border-radius:12px;padding:16px;background:#0b1712}
.card h2{font-size:17px;margin:0 0 4px;color:#b6ffd2}
.id{color:#6f9a83;font-size:12px;margin:0 0 10px}
dl{display:grid;grid-template-columns:auto 1fr;gap:4px 12px;font-size:13px}
dt{color:#6f9a83}dd{margin:0}
pre{overflow:auto;background:#06100b;border:1px solid #173226;padding:10px;border-radius:8px;font-size:12px;color:#9bf7c0}
a{color:#7dffb0}small{color:#7fae94}ul{padding-left:18px}.hire{border-color:#3d2f14}
footer{padding:20px;color:#6f9a83;font-size:12px;border-top:1px solid #1d3b2c}
</style></head><body>
<header><h1>NightPay paid actions</h1><p>Browsing is free. Execution unlocks only after x402 payment and terms acceptance. ${escapeHtml(gatewayBase)}</p></header>
<main>
${actionCards || '<p>No actions configured.</p>'}
${hireCards}
</main>
<footer>Fees are settled to the operator. Terms violations can result in a ban and forfeiture of paid/escrowed value. Provider credentials never leave the gateway.</footer>
</body></html>`;
}
