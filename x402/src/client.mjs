#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";
import { x402Client, x402HTTPClient } from "@x402/core/client";
import {
  normalizeCardanoNetwork,
  toClientCardanoSigner,
} from "@x402/cardano";
import { ExactCardanoScheme } from "@x402/cardano/exact/client";

const BLOCKFROST_BASE = {
  "cardano:mainnet": "https://cardano-mainnet.blockfrost.io/api/v0",
  "cardano:preprod": "https://cardano-preprod.blockfrost.io/api/v0",
  "cardano:preview": "https://cardano-preview.blockfrost.io/api/v0",
};

function usage() {
  return `NightPay x402 Cardano client

Usage:
  node src/client.mjs pay --url <url> [options]
  node src/client.mjs quote --url <url> [options]
  node src/client.mjs actions [--gateway <url>] [--json]
  node src/client.mjs execute --action <id> [--body <json>] [options]

Options:
  --method <verb>        HTTP method (default: POST when --body is set, else GET)
  --body <json>          JSON request body
  --body-file <path>     Read the request body from a file
  --header "K: V"        Extra request header (repeatable)
  --network <caip2>      Cardano network (default: X402_NETWORK or cardano:preprod)
  --max-usd <amount>     Per-payment USD cap for default assets (default: 1)
  --allow-any-asset      Permit non-default assets (removes the USD cap for them)
  --gateway <url>        Actions gateway (default: X402_GATEWAY_URL or NIGHTPAY_API_URL)
  --action <id>          Action catalog id for the execute command
  --agent-id <id>        Expected NightPay agent id label for the token
  --agent-token <token>  Verified X-Agent-Token (or NIGHTPAY_AGENT_TOKEN); required for identity-gated actions
  --accept-terms <hash>  Explicit terms hash (default: auto from the 402 challenge)
  --dry-run              Only print the 402 requirements; never sign
  --json                 Machine-readable output
  --timeout <ms>         HTTP timeout (default: 30000)
  --mnemonic-env <name>  Env var holding the BIP-39 mnemonic (default: CARDANO_MNEMONIC)

Provider (one of):
  BLOCKFROST_PROJECT_ID[_MAINNET|_PREPROD|_PREVIEW] and optionally BLOCKFROST_BASE_URL
  KOIOS_BASE_URL and KOIOS_TOKEN

A mnemonic is only needed when paying; never pass it on the command line.`;
}

function parseArgs(argv) {
  const args = {
    command: "pay",
    method: null,
    body: null,
    bodyFile: null,
    headers: [],
    network: process.env.X402_NETWORK || "cardano:preprod",
    maxUsd: "1",
    allowAnyAsset: false,
    dryRun: false,
    json: false,
    timeoutMs: 30_000,
    mnemonicEnv: "CARDANO_MNEMONIC",
    url: null,
    gateway:
      process.env.X402_GATEWAY_URL ||
      process.env.NIGHTPAY_API_URL ||
      "http://127.0.0.1:4020",
    action: null,
    agentId: process.env.NIGHTPAY_AGENT_ID || "",
    agentToken: process.env.NIGHTPAY_AGENT_TOKEN || "",
    acceptTerms: null,
  };
  const list = [...argv];
  const commands = new Set(["pay", "quote", "actions", "execute"]);
  if (commands.has(list[0])) {
    args.command = list.shift();
    if (args.command === "quote") args.dryRun = true;
  }

  for (let index = 0; index < list.length; index += 1) {
    const flag = list[index];
    const take = () => {
      const value = list[index + 1];
      if (value === undefined) throw new Error(`${flag} requires a value`);
      index += 1;
      return value;
    };
    switch (flag) {
      case "--url":
        args.url = take();
        break;
      case "--method":
        args.method = take().toUpperCase();
        break;
      case "--body":
        args.body = take();
        break;
      case "--body-file":
        args.bodyFile = take();
        break;
      case "--header": {
        const header = take();
        const colon = header.indexOf(":");
        if (colon <= 0) throw new Error(`--header must look like "Name: value": ${header}`);
        args.headers.push([header.slice(0, colon).trim(), header.slice(colon + 1).trim()]);
        break;
      }
      case "--network":
        args.network = take();
        break;
      case "--max-usd":
        args.maxUsd = take();
        break;
      case "--allow-any-asset":
        args.allowAnyAsset = true;
        break;
      case "--dry-run":
        args.dryRun = true;
        break;
      case "--json":
        args.json = true;
        break;
      case "--timeout":
        args.timeoutMs = Number.parseInt(take(), 10);
        if (!Number.isInteger(args.timeoutMs) || args.timeoutMs < 1000) {
          throw new Error("--timeout must be an integer >= 1000");
        }
        break;
      case "--mnemonic-env":
        args.mnemonicEnv = take();
        break;
      case "--gateway":
        args.gateway = take();
        break;
      case "--action":
        args.action = take();
        break;
      case "--agent-id":
        args.agentId = take();
        break;
      case "--agent-token":
        args.agentToken = take();
        break;
      case "--accept-terms":
        args.acceptTerms = take();
        break;
      case "--help":
      case "-h":
        args.help = true;
        break;
      default:
        throw new Error(`unknown argument: ${flag}`);
    }
  }

  args.gateway = String(args.gateway || "").replace(/\/+$/, "");
  if (args.help) return args;

  if (args.command === "actions") {
    return args;
  }
  if (args.command === "execute") {
    if (!args.action) throw new Error("--action is required for execute");
    args.url = `${args.gateway}/actions/${encodeURIComponent(args.action)}/execute`;
    args.method = (args.method || "POST").toUpperCase();
  } else if (!args.url) {
    throw new Error("--url is required");
  }

  args.network = normalizeCardanoNetwork(args.network);
  if (!args.method) {
    let pathname = "";
    try {
      pathname = new URL(args.url).pathname.replace(/\/+$/, "");
    } catch {
      // --url validation below produces the useful error
    }
    const paidPostRoutes = new Set(["/start_job", "/start_job/escrow", "/management/chat"]);
    args.method = args.body || args.bodyFile || paidPostRoutes.has(pathname) || pathname.startsWith("/actions/")
      ? "POST"
      : "GET";
  }
  return args;
}

function providerFor(network, env) {
  const key = network.split(":")[1]?.toUpperCase().replace(/[^A-Z0-9]/g, "_") || "CARDANO";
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
  if (!baseUrl) throw new Error(`no provider configured for ${network}`);
  if (!projectId && baseUrl.startsWith("https://cardano-")) {
    throw new Error(`BLOCKFROST_PROJECT_ID is required for ${network}`);
  }
  return { blockfrost: { baseUrl, projectId: projectId || undefined } };
}

function parseBody(text) {
  if (!text) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}

function printableQuote(required) {
  return {
    x402Version: required?.x402Version,
    error: required?.error,
    resource: required?.resource,
    accepts: (required?.accepts || []).map((accept) => ({
      scheme: accept.scheme,
      network: accept.network,
      asset: accept.asset,
      amount: accept.amount,
      payTo: accept.payTo,
      maxTimeoutSeconds: accept.maxTimeoutSeconds,
      transferMethod: accept.extra?.assetTransferMethod || "default",
      nightpay: accept.extra?.nightpay,
    })),
  };
}

async function main() {
  let args;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (error) {
    console.error(`[x402] ${error.message}`);
    console.error(usage());
    process.exit(2);
  }
  if (args.help) {
    console.log(usage());
    return;
  }

  if (args.command === "actions") {
    const response = await fetch(`${args.gateway}/actions`, {
      signal: AbortSignal.timeout(args.timeoutMs),
    });
    const data = await response.json();
    if (!response.ok) process.exitCode = 1;
    if (args.json) {
      console.log(JSON.stringify(data, null, 2));
    } else {
      for (const action of data.actions || []) {
        console.log(`${action.id}  ${action.price.amount} atomic  ${action.networks.join(",")}`);
        console.log(`  ${action.title}`);
        console.log(`  terms ${action.terms.hash}  execute ${action.execute_url}`);
      }
      if (data.hires?.length) {
        console.log("\nAgent hires (escrow):");
        for (const hire of data.hires) {
          console.log(`  ${hire.agent_id} — ${hire.name} (${hire.offers.length} offers)`);
        }
      }
    }
    return;
  }

  const bodyText = args.bodyFile ? await readFile(args.bodyFile, "utf8") : args.body;
  const bodyObject = parseBody(bodyText);
  const headers = {
    accept: "application/json",
    ...(args.method !== "GET" && args.method !== "HEAD" && bodyText
      ? { "content-type": "application/json" }
      : {}),
    ...(args.agentId ? { "x-nightpay-agent-id": args.agentId } : {}),
    ...(args.agentToken ? { "x-agent-token": args.agentToken } : {}),
    ...(args.acceptTerms ? { "x-nightpay-terms-accept": args.acceptTerms } : {}),
    ...Object.fromEntries(args.headers),
  };

  const requestOptions = {
    method: args.method,
    headers,
    body: ["GET", "HEAD"].includes(args.method) ? undefined : bodyText,
    redirect: "error",
    signal: AbortSignal.timeout(args.timeoutMs),
  };

  const first = await fetch(args.url, requestOptions);
  const firstText = await first.text();
  if (first.status !== 402) {
    if (args.json) {
      console.log(JSON.stringify({ status: first.status, body: parseBody(firstText) }, null, 2));
    } else {
      console.log(`HTTP ${first.status} (no payment required)`);
      if (firstText) console.log(firstText);
    }
    process.exitCode = first.ok ? 0 : 1;
    return;
  }

  const required = new x402HTTPClient(new x402Client()).getPaymentRequiredResponse(
    (name) => first.headers.get(name),
    parseBody(firstText),
  );
  if (args.dryRun) {
    const quote = { status: 402, paymentRequired: printableQuote(required) };
    console.log(JSON.stringify(quote, null, 2));
    return;
  }

  const actionMeta = (required.accepts || [])
    .map((accept) => accept.extra?.nightpay)
    .find((value) => value && typeof value === "object");
  if (actionMeta) {
    if (actionMeta.requires_agent_id && !args.agentToken) {
      console.error("[x402] this action requires a verified --agent-token (or NIGHTPAY_AGENT_TOKEN)");
      process.exit(2);
    }
    if (!args.acceptTerms && actionMeta.terms_hash) {
      args.acceptTerms = String(actionMeta.terms_hash);
      headers["x-nightpay-terms-accept"] = args.acceptTerms;
    }
  }

  const mnemonic = String(process.env[args.mnemonicEnv] || "").trim();
  if (!mnemonic) {
    console.error(`[x402] ${args.mnemonicEnv} is required to sign the payment`);
    process.exit(2);
  }
  if (!/^\d+(\.\d{1,6})?$/.test(args.maxUsd)) {
    console.error("[x402] --max-usd must be a decimal USD amount");
    process.exit(2);
  }

  const signer = toClientCardanoSigner({
    mnemonic,
    network: args.network,
    provider: providerFor(args.network, process.env),
    masumiRequestContent:
      bodyObject && typeof bodyObject === "object" && !Array.isArray(bodyObject)
        ? bodyObject
        : undefined,
  });

  const client = new x402Client();
  client.register(args.network, new ExactCardanoScheme(signer));
  client.setSpendControls({
    maxAmountPerPayment: `$${args.maxUsd}`,
    ...(args.allowAnyAsset ? { allowedAssets: true } : {}),
  });
  const httpClient = new x402HTTPClient(client);

  let payload;
  try {
    payload = await httpClient.createPaymentPayload(required);
  } catch (error) {
    console.error(`[x402] cannot build payment for ${args.network}: ${error.message}`);
    process.exit(1);
  }
  const signatureHeaders = httpClient.encodePaymentSignatureHeader(payload);

  const retry = await fetch(args.url, {
    ...requestOptions,
    headers: { ...headers, ...signatureHeaders },
  });
  const retryText = await retry.text();

  if (retry.status === 402) {
    const retryRequired = new x402HTTPClient(new x402Client()).getPaymentRequiredResponse(
      (name) => retry.headers.get(name),
      parseBody(retryText),
    );
    const failure = {
      ok: false,
      status: 402,
      error: parseBody(retryText)?.error || "payment_rejected",
      paymentRequired: printableQuote(retryRequired),
    };
    console.log(args.json ? JSON.stringify(failure, null, 2) : JSON.stringify(failure, null, 2));
    process.exitCode = 1;
    return;
  }

  let settle;
  if (retry.headers.get("PAYMENT-RESPONSE")) {
    try {
      settle = httpClient.getPaymentSettleResponse((name) => retry.headers.get(name));
    } catch {
      settle = undefined;
    }
  }

  const result = {
    ok: retry.ok,
    status: retry.status,
    settle,
    body: parseBody(retryText),
  };

  if (args.json) {
    console.log(JSON.stringify(result, null, 2));
  } else {
    if (settle) {
      console.log(
        `paid ${settle.network || args.network} tx=${settle.transaction || "?"} success=${settle.success}`,
      );
    }
    console.log(`HTTP ${retry.status}`);
    if (retryText) console.log(retryText);
  }

  if (!retry.ok) process.exitCode = 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((error) => {
    console.error(`[x402] ${String(error?.stack || error)}`);
    process.exit(1);
  });
}
