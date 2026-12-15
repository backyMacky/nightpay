import assert from "node:assert/strict";
import http from "node:http";
import { mkdtemp, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { createApp } from "../src/app.mjs";
import { loadConfig } from "../src/config.mjs";
import { loadActionCatalog, renderBoardHtml } from "../src/actions.mjs";

const PAY_TO = "addr_test1vz9d7ydn7r0m6jv8h0n7x5zq3m4y6k2w8s9p0c1d2e3f4g5h6j7k8l9m0n";

function mockFacilitator() {
  const calls = { verify: 0, settle: 0 };
  return {
    calls,
    async getSupported() {
      return {
        kinds: [{
          x402Version: 2,
          scheme: "exact",
          network: "cardano:preprod",
          extra: {
            assetTransferMethods: ["default", "masumi"],
            l1Confirmations: { minimum: 0, maximum: 20 },
            areFeesSponsored: false,
          },
        }],
        extensions: [],
        signers: {},
      };
    },
    async verify() {
      calls.verify += 1;
      return { isValid: true, payer: "addr_test1payer" };
    },
    async settle(_payload, requirements) {
      calls.settle += 1;
      return {
        success: true,
        payer: "addr_test1payer",
        transaction: "tx_action_123",
        network: requirements.network,
        extra: { status: "confirmed", confirmations: 1 },
      };
    },
  };
}

async function startMipStub({ bannedAgents = new Set(), bannedPayers = new Set(), bannedTokens = new Set() } = {}) {
  const calls = { preflight: [], reserve: [], execution: [] };
  const seen = new Map();
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      const body = raw ? JSON.parse(raw) : {};
      const send = (status, payload) => {
        res.writeHead(status, { "content-type": "application/json" });
        res.end(JSON.stringify(payload));
      };
      const url = new URL(req.url, "http://localhost");
      if (url.pathname === "/operator/actions/preflight") {
        calls.preflight.push({ body, authorization: req.headers.authorization });
        if (bannedAgents.has(body.agent_id) || bannedPayers.has(body.payer) || bannedTokens.has(body.agent_token)) {
          return send(403, { allowed: false, reason: "actor is banned" });
        }
        return send(200, { allowed: true, agent_id: body.agent_id || null });
      }
      if (url.pathname === "/operator/actions/reserve") {
        calls.reserve.push({ body, authorization: req.headers.authorization });
        if (seen.has(body.signature_digest)) {
          return send(409, { error: "duplicate_payment" });
        }
        seen.set(body.signature_digest, body.execution_id);
        return send(200, { execution_id: body.execution_id, status: "authorized" });
      }
      if (url.pathname === "/operator/actions/execution") {
        calls.execution.push({ body, authorization: req.headers.authorization });
        return send(200, { execution_id: body.execution_id, status: body.status });
      }
      if (url.pathname === "/agents") {
        return send(200, {
          agents: [{
            agent_id: "artex",
            name: "ARTEX",
            service_offers: [{
              offer_id: "artex-commission",
              title: "Commissioned artwork",
              description: "A custom piece",
              conditions: "Public source only",
              price_specks: "5000",
              delivery_hours: "48",
              revisions: "1",
              version: "v1",
            }],
          }],
        });
      }
      return send(404, { error: "not_found" });
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    calls,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

async function startProvider({ status = 200, body = { artwork: "https://example.test/art.png" } } = {}) {
  const calls = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      calls.push({
        url: req.url,
        method: req.method,
        headers: req.headers,
        body: raw ? JSON.parse(raw) : undefined,
      });
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify(body));
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    calls,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

async function catalogFor(termsFile) {
  return {
    version: 1,
    providers: {
      artex: {
        base_url_env: "ARTEX_BASE_URL",
        auth: { type: "bearer", token_env: "ARTEX_API_KEY" },
        timeout_ms: 10000,
      },
    },
    actions: [{
      id: "artex.generate",
      provider: "artex",
      title: "ARTEX — generate artwork",
      description: "One paid ARTEX call.",
      path: "/v1/generate",
      method: "POST",
      price: { amount: "250000" },
      networks: ["cardano:preprod"],
      terms_file: termsFile,
      terms_version: "test-1",
      requires_agent_id: true,
      ban_policy: "forfeit_and_ban",
    }],
  };
}

async function startGateway({ provider, mip, facilitator = mockFacilitator() } = {}) {
  const temp = await mkdtemp(path.join(os.tmpdir(), "nightpay-actions-"));
  const termsFile = path.join(temp, "terms.md");
  await writeFile(termsFile, "# Test action terms\n\nThe fee is final.\n", "utf8");
  const actionsJson = JSON.stringify(await catalogFor(termsFile));
  const config = loadConfig({
    X402_ENABLED: "1",
    X402_NETWORKS: "cardano:preprod",
    X402_PAY_TO_PREPROD: PAY_TO,
    X402_OPERATOR_TOKEN: "operator-secret",
    X402_UPSTREAM_URL: mip.url,
    X402_ACTIONS_ENABLED: "1",
    X402_ACTIONS_JSON: actionsJson,
    NIGHTPAY_DATA_DIR: temp,
  });
  const env = { ARTEX_BASE_URL: provider.url, ARTEX_API_KEY: "artex-secret" };
  const { app, actions } = await createApp(config, {
    facilitatorClient: facilitator,
    env,
    receipts: undefined,
  });
  const server = http.createServer({ maxHeaderSize: config.maxHeaderBytes }, app);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    base: `http://127.0.0.1:${server.address().port}`,
    config,
    actions,
    facilitator,
    termsHash: actions.byId.get("artex.generate").termsHash,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

function decode(header) {
  return JSON.parse(Buffer.from(header, "base64").toString("utf8"));
}

function actionPayment(accept) {
  return {
    x402Version: 2,
    scheme: "exact",
    network: accept.network,
    resource: { url: "http://127.0.0.1/actions/artex.generate/execute" },
    accepted: accept,
    payload: { transaction: "AAAA", nonce: "bb#0" },
  };
}

async function requestAction(base, headers = {}) {
  return fetch(`${base}/actions/artex.generate/execute`, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify({ prompt: "a neon city" }),
  });
}

test("action catalog, board, terms, and hires are public", async () => {
  const provider = await startProvider();
  const mip = await startMipStub();
  const gateway = await startGateway({ provider, mip });
  try {
    const catalog = await fetch(`${gateway.base}/actions`);
    assert.equal(catalog.status, 200);
    const data = await catalog.json();
    assert.equal(data.actions[0].id, "artex.generate");
    assert.match(data.actions[0].terms.hash, /^[0-9a-f]{64}$/);
    assert.equal(data.hires[0].agent_id, "artex");

    const terms = await fetch(`${gateway.base}/actions/artex.generate/terms`);
    assert.equal(terms.status, 200);
    assert.match(await terms.text(), /fee is final/);
    assert.equal(terms.headers.get("x-nightpay-terms-hash"), gateway.termsHash);

    const board = await fetch(`${gateway.base}/actions/board`);
    assert.equal(board.status, 200);
    assert.match(await board.text(), /ARTEX/);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("unpaid action returns 402 with terms metadata", async () => {
  const provider = await startProvider();
  const mip = await startMipStub();
  const gateway = await startGateway({ provider, mip });
  try {
    const response = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    assert.equal(response.status, 402);
    const required = decode(response.headers.get("PAYMENT-REQUIRED"));
    assert.equal(required.accepts[0].amount, "250000");
    assert.equal(required.accepts[0].extra.nightpay.action_id, "artex.generate");
    assert.equal(required.accepts[0].extra.nightpay.terms_hash, gateway.termsHash);
    assert.equal(provider.calls.length, 0);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("paid action calls the provider with server credentials and records the execution", async () => {
  const provider = await startProvider();
  const mip = await startMipStub();
  const gateway = await startGateway({ provider, mip });
  try {
    const challenge = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    const required = decode(challenge.headers.get("PAYMENT-REQUIRED"));
    const payment = actionPayment(required.accepts[0]);
    const response = await requestAction(gateway.base, {
      "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      "X-NightPay-Terms-Accept": gateway.termsHash,
      "X-NightPay-Agent-Id": "artist.01",
      "X-Agent-Token": "artist-token",
      authorization: "Bearer client-should-not-reach-provider",
    });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { artwork: "https://example.test/art.png" });
    assert.equal(response.headers.get("PAYMENT-RESPONSE") !== null, true);

    assert.equal(provider.calls.length, 1);
    assert.equal(provider.calls[0].url, "/v1/generate");
    assert.equal(provider.calls[0].headers.authorization, "Bearer artex-secret");
    assert.equal(provider.calls[0].headers["x-nightpay-execution-id"], response.headers.get("x-nightpay-execution-id"));

    assert.equal(mip.calls.reserve.length, 1);
    assert.equal(mip.calls.reserve[0].body.action_id, "artex.generate");
    assert.equal(mip.calls.reserve[0].body.payer, "addr_test1payer");
    assert.equal(mip.calls.reserve[0].body.ban_policy, "forfeit_and_ban");
    assert.match(mip.calls.reserve[0].body.tx_hash, /^[0-9a-f]{64}$/);
    assert.equal(mip.calls.reserve[0].authorization, "Bearer operator-secret");
    const statuses = mip.calls.execution.map((call) => call.body.status);
    assert.ok(statuses.includes("executed"));
    assert.ok(statuses.includes("settled"));
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("missing terms acceptance aborts before settlement and provider execution", async () => {
  const provider = await startProvider();
  const mip = await startMipStub();
  const facilitator = mockFacilitator();
  const gateway = await startGateway({ provider, mip, facilitator });
  try {
    const challenge = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    const required = decode(challenge.headers.get("PAYMENT-REQUIRED"));
    const payment = actionPayment(required.accepts[0]);
    const response = await requestAction(gateway.base, {
      "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      "X-NightPay-Agent-Id": "artist.01",
      "X-Agent-Token": "artist-token",
    });
    assert.notEqual(response.status, 200);
    assert.equal(provider.calls.length, 0);
    assert.equal(facilitator.calls.settle, 0);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("raw agent id without a verified token is rejected before settlement", async () => {
  const provider = await startProvider();
  const mip = await startMipStub();
  const facilitator = mockFacilitator();
  const gateway = await startGateway({ provider, mip, facilitator });
  try {
    const challenge = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    const required = decode(challenge.headers.get("PAYMENT-REQUIRED"));
    const payment = actionPayment(required.accepts[0]);
    const response = await requestAction(gateway.base, {
      "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      "X-NightPay-Terms-Accept": gateway.termsHash,
      "X-NightPay-Agent-Id": "artist.01",
    });
    assert.notEqual(response.status, 200);
    assert.equal(provider.calls.length, 0);
    assert.equal(facilitator.calls.settle, 0);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("banned agent is rejected before a payment challenge", async () => {
  const provider = await startProvider();
  const mip = await startMipStub({ bannedTokens: new Set(["banned-token"]) });
  const gateway = await startGateway({ provider, mip });
  try {
    const response = await requestAction(gateway.base, {
      "X-NightPay-Agent-Id": "banned.agent",
      "X-Agent-Token": "banned-token",
    });
    assert.equal(response.status, 403);
    assert.equal(response.headers.get("PAYMENT-REQUIRED"), null);
    assert.equal(provider.calls.length, 0);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("banned payer aborts after verify, before settlement", async () => {
  const provider = await startProvider();
  const mip = await startMipStub({ bannedPayers: new Set(["addr_test1payer"]) });
  const facilitator = mockFacilitator();
  const gateway = await startGateway({ provider, mip, facilitator });
  try {
    const challenge = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    const required = decode(challenge.headers.get("PAYMENT-REQUIRED"));
    const payment = actionPayment(required.accepts[0]);
    const response = await requestAction(gateway.base, {
      "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      "X-NightPay-Terms-Accept": gateway.termsHash,
      "X-NightPay-Agent-Id": "artist.01",
      "X-Agent-Token": "artist-token",
    });
    assert.notEqual(response.status, 200);
    assert.equal(provider.calls.length, 0);
    assert.equal(facilitator.calls.settle, 0);
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("provider 4xx is recorded but not settled", async () => {
  const provider = await startProvider({ status: 400, body: { error: "bad prompt" } });
  const mip = await startMipStub();
  const facilitator = mockFacilitator();
  const gateway = await startGateway({ provider, mip, facilitator });
  try {
    const challenge = await fetch(`${gateway.base}/actions/artex.generate/execute`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ prompt: "x" }),
    });
    const required = decode(challenge.headers.get("PAYMENT-REQUIRED"));
    const payment = actionPayment(required.accepts[0]);
    const response = await requestAction(gateway.base, {
      "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      "X-NightPay-Terms-Accept": gateway.termsHash,
      "X-NightPay-Agent-Id": "artist.01",
      "X-Agent-Token": "artist-token",
    });
    assert.equal(response.status, 400);
    assert.equal(response.headers.get("PAYMENT-RESPONSE"), null);
    assert.equal(facilitator.calls.settle, 0);
    assert.ok(mip.calls.execution.some((call) => call.body.status === "failed"));
  } finally {
    await gateway.close();
    await provider.close();
    await mip.close();
  }
});

test("board HTML escapes catalog text", async () => {
  const temp = await mkdtemp(path.join(os.tmpdir(), "nightpay-board-"));
  const termsFile = path.join(temp, "terms.md");
  await writeFile(termsFile, "terms", "utf8");
  const config = loadConfig({
    X402_ENABLED: "1",
    X402_NETWORKS: "cardano:preprod",
    X402_PAY_TO_PREPROD: PAY_TO,
    X402_OPERATOR_TOKEN: "operator-secret",
    X402_ACTIONS_ENABLED: "1",
    X402_ACTIONS_JSON: JSON.stringify({
      version: 1,
      providers: { artex: { base_url_env: "ARTEX_BASE_URL", auth: { type: "none" } } },
      actions: [{
        id: "artex.xss",
        provider: "artex",
        title: "<script>alert(1)</script>",
        description: "<img src=x onerror=alert(1)>",
        path: "/v1/x",
        price: { amount: "1" },
        networks: ["cardano:preprod"],
        terms_file: termsFile,
      }],
    }),
  });
  const catalog = loadActionCatalog(config, { ARTEX_BASE_URL: "http://127.0.0.1:9" });
  const html = renderBoardHtml(catalog, [], "http://localhost");
  assert.equal(html.includes("<script>alert(1)</script>"), false);
  assert.equal(html.includes("&lt;script&gt;"), true);
  assert.equal(html.includes("<img src=x"), false);
});
