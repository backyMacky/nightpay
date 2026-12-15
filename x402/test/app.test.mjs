import assert from "node:assert/strict";
import http from "node:http";
import { mkdtemp, readFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { USDM_PREPROD_ASSET } from "@x402/cardano";
import { createApp } from "../src/app.mjs";
import { ConfigError, loadConfig, publicConfig } from "../src/config.mjs";
import { bindingFromPaymentHeader } from "../src/proxy.mjs";
import { MASUMI_ROUTE, buildRoutes, isMasumiRoutePath } from "../src/routes.mjs";

const PREPROD_PAY_TO = "addr_test1vz9d7ydn7r0m6jv8h0n7x5zq3m4y6k2w8s9p0c1d2e3f4g5h6j7k8l9m0n";
const TEST_MNEMONIC = "test test test test test test test test test test test junk";

function configFor(overrides = {}) {
  return loadConfig({
    X402_ENABLED: "1",
    X402_NETWORKS: "cardano:preprod",
    X402_PAY_TO_PREPROD: PREPROD_PAY_TO,
    X402_ROUTE_START_JOB_AMOUNT: "10000",
    X402_ROUTE_CHAT_AMOUNT: "1000",
    X402_OPERATOR_TOKEN: "operator-secret",
    ...overrides,
  });
}

function mockFacilitator({ valid = true, settle = true } = {}) {
  const calls = { verify: 0, settle: 0, supported: 0 };
  return {
    calls,
    async getSupported() {
      calls.supported += 1;
      return {
        kinds: [
          {
            x402Version: 2,
            scheme: "exact",
            network: "cardano:preprod",
            extra: {
              assetTransferMethods: ["default", "masumi"],
              l1Confirmations: { minimum: 0, maximum: 20 },
              areFeesSponsored: false,
            },
          },
        ],
        extensions: [],
        signers: {},
      };
    },
    async verify() {
      calls.verify += 1;
      return valid
        ? { isValid: true, payer: "addr_test1payer" }
        : { isValid: false, invalidReason: "invalid_payment", payer: "" };
    },
    async settle(_payload, requirements) {
      calls.settle += 1;
      return settle
        ? {
            success: true,
            payer: "addr_test1payer",
            transaction: "tx_test_123",
            network: requirements.network,
            extra: { status: "confirmed", confirmations: 1 },
          }
        : {
            success: false,
            errorReason: "settlement_pending",
            transaction: "tx_test_123",
            network: requirements.network,
            extra: { status: "pending" },
          };
    },
  };
}

async function startStubUpstream({ status = 200, body = { job_id: "job_test", status: "running" } } = {}) {
  const calls = [];
  const claims = new Set();
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      const parsed = raw ? JSON.parse(raw) : undefined;
      calls.push({
        url: req.url,
        method: req.method,
        headers: req.headers,
        body: parsed,
      });
      if (req.url === "/operator/x402/reserve") {
        if (!parsed?.signature_digest || claims.has(parsed.signature_digest)) {
          res.writeHead(409, { "content-type": "application/json" });
          res.end(JSON.stringify({ error: "duplicate_payment" }));
          return;
        }
        claims.add(parsed.signature_digest);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ reserved: true }));
        return;
      }
      if (req.url === "/operator/x402/finalize" || req.url === "/operator/x402/release") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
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

async function startGateway(config, facilitator = mockFacilitator()) {
  const temp = await mkdtemp(path.join(os.tmpdir(), "nightpay-x402-"));
  config = {
    ...config,
    receiptsFile: path.join(temp, "receipts.jsonl"),
    masumi: { ...config.masumi, storagePath: path.join(temp, "masumi.json") },
  };
  const { app, server } = await createApp(config, { facilitatorClient: facilitator });
  const httpServer = http.createServer({ maxHeaderSize: config.maxHeaderBytes }, app);
  await new Promise((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
  return {
    base: `http://127.0.0.1:${httpServer.address().port}`,
    config,
    facilitator,
    receiptsFile: config.receiptsFile,
    close: () => new Promise((resolve) => httpServer.close(resolve)),
  };
}

function decode(header) {
  return JSON.parse(Buffer.from(header, "base64").toString("utf8"));
}

function paidPayload(requirements) {
  return {
    x402Version: 2,
    scheme: "exact",
    network: requirements.network,
    resource: { url: "http://127.0.0.1/start_job", description: "test" },
    accepted: requirements,
    payload: { transaction: "AAAA", nonce: "aa#0" },
  };
}

async function requestPayment(base, body = {}) {
  const first = await fetch(`${base}/start_job`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  assert.equal(first.status, 402);
  const required = decode(first.headers.get("PAYMENT-REQUIRED"));
  return { required, first };
}

function rawPost(base, pathname, body = "{}") {
  const url = new URL(base);
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: url.hostname,
        port: url.port,
        path: pathname,
        method: "POST",
        headers: {
          "content-type": "application/json",
          "content-length": Buffer.byteLength(body),
        },
      },
      (res) => {
        let text = "";
        res.on("data", (chunk) => {
          text += chunk;
        });
        res.on("end", () => resolve({ status: res.statusCode, body: text }));
      },
    );
    req.on("error", reject);
    req.end(body);
  });
}

test("dot-segment and encoded traversal paths cannot bypass payment", async () => {
  const upstream = await startStubUpstream();
  const gateway = await startGateway(configFor({ X402_UPSTREAM_URL: upstream.url }));
  try {
    for (const pathname of ["/x402/../start_job", "/foo/../start_job", "/%2e%2e/start_job"]) {
      const response = await rawPost(gateway.base, pathname);
      assert.equal(response.status, 400, pathname);
    }
    assert.equal(upstream.calls.length, 0);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("configuration fails closed without a Cardano payTo", () => {
  assert.throws(
    () =>
      loadConfig({
        X402_ENABLED: "1",
        X402_NETWORKS: "cardano:preprod",
      }),
    ConfigError,
  );
});

test("configuration rejects a testnet payTo on mainnet", () => {
  assert.throws(
    () =>
      configFor({
        X402_NETWORKS: "cardano:mainnet",
        X402_PAY_TO_MAINNET: PREPROD_PAY_TO,
      }),
    /mainnet addr1/,
  );
});

test("configuration requires a seller mnemonic for Masumi", () => {
  assert.throws(
    () =>
      loadConfig({
        X402_ENABLED: "1",
        X402_NETWORKS: "cardano:preprod",
        X402_PAY_TO_PREPROD: PREPROD_PAY_TO,
        X402_OPERATOR_TOKEN: "operator-secret",
        X402_MASUMI_ENABLED: "1",
      }),
    /CARDANO_MNEMONIC/,
  );
});

test("Masumi route uses the derived escrow address and one network", () => {
  const config = configFor({
    X402_MASUMI_ENABLED: "1",
    X402_MASUMI_NETWORK: "cardano:preprod",
    CARDANO_MNEMONIC: TEST_MNEMONIC,
  });
  const routes = buildRoutes(config);
  const route = routes[MASUMI_ROUTE];
  assert.ok(route);
  assert.equal(route.accepts.length, 1);
  assert.equal(route.accepts[0].network, "cardano:preprod");
  assert.equal(route.accepts[0].extra.assetTransferMethod, "masumi");
  assert.match(route.accepts[0].payTo, /^addr_test1/);
  assert.notEqual(route.accepts[0].payTo, PREPROD_PAY_TO);

  const publicView = publicConfig(config);
  assert.equal(JSON.stringify(publicView).includes(TEST_MNEMONIC), false);
  assert.equal(JSON.stringify(publicView).includes("operator-secret"), false);
});

test("the escrow path rewrites only for POST /start_job/escrow", () => {
  assert.equal(isMasumiRoutePath("POST", "/start_job/escrow"), true);
  assert.equal(isMasumiRoutePath("POST", "/start_job/escrow/"), true);
  assert.equal(isMasumiRoutePath("GET", "/start_job/escrow"), false);
  assert.equal(isMasumiRoutePath("POST", "/start_job"), false);
});

test("unpaid request returns x402 v2 Cardano requirements", async () => {
  const upstream = await startStubUpstream();
  const gateway = await startGateway(configFor({ X402_UPSTREAM_URL: upstream.url }));
  try {
    const { required } = await requestPayment(gateway.base);
    assert.equal(required.x402Version, 2);
    assert.equal(required.accepts.length, 1);
    const accept = required.accepts[0];
    assert.equal(accept.scheme, "exact");
    assert.equal(accept.network, "cardano:preprod");
    assert.equal(accept.asset, "e675b46e4d2242c991a8932a99db3044e80515ae14b4c4ccf6b3f4c9.0014df10745553444d");
    assert.equal(accept.amount, "10000");
    assert.equal(accept.payTo, PREPROD_PAY_TO);
    assert.equal(accept.extra.assetTransferMethod, undefined);
    assert.deepEqual(accept.extra.confirmationPolicy, { l1Confirmations: 1 });
    assert.equal(upstream.calls.length, 0);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("paid request proxies to MIP, settles, and binds the job", async () => {
  const upstream = await startStubUpstream();
  const facilitator = mockFacilitator();
  const gateway = await startGateway(configFor({ X402_UPSTREAM_URL: upstream.url }), facilitator);
  try {
    const { required } = await requestPayment(gateway.base);
    const payment = paidPayload(required.accepts[0]);
    const response = await fetch(`${gateway.base}/start_job`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      },
      body: JSON.stringify({ title: "test job" }),
    });

    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { job_id: "job_test", status: "running" });
    const settle = decode(response.headers.get("PAYMENT-RESPONSE"));
    assert.equal(settle.success, true);
    assert.equal(settle.transaction, "tx_test_123");
    assert.equal(facilitator.calls.verify, 1);
    assert.equal(facilitator.calls.settle, 1);

    const start = upstream.calls.find((call) => call.url === "/start_job");
    assert.ok(start);
    assert.equal(start.headers["x-nightpay-x402-transfer-method"], "default");
    assert.equal(start.headers["x-nightpay-x402-network"], "cardano:preprod");
    assert.equal(start.headers["x-nightpay-x402-amount"], "10000");
    assert.equal(start.headers["payment-signature"], undefined);

    const bind = upstream.calls.find((call) => call.url === "/operator/x402/bind");
    assert.ok(bind);
    assert.equal(bind.headers.authorization, "Bearer operator-secret");
    assert.equal(bind.body.job_id, "job_test");
    assert.equal(bind.body.status, "settled");
    assert.equal(bind.body.tx_id, "tx_test_123");

    const receipts = await readFile(gateway.receiptsFile, "utf8");
    assert.match(receipts, /"event":"settled"/);
    assert.match(receipts, /"tx":"tx_test_123"/);
    assert.equal(receipts.includes("test job"), false);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("Masumi escrow route issues a signed quote, rewrites to /start_job, and binds terms", async () => {
  const upstream = await startStubUpstream();
  const facilitator = mockFacilitator();
  const gateway = await startGateway(
    configFor({
      X402_UPSTREAM_URL: upstream.url,
      X402_MASUMI_ENABLED: "1",
      X402_MASUMI_NETWORK: "cardano:preprod",
      CARDANO_MNEMONIC: TEST_MNEMONIC,
    }),
    facilitator,
  );
  try {
    const first = await fetch(`${gateway.base}/start_job/escrow`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ title: "escrowed job" }),
    });
    assert.equal(first.status, 402);
    const required = decode(first.headers.get("PAYMENT-REQUIRED"));
    const accept = required.accepts[0];
    assert.equal(accept.extra.assetTransferMethod, "masumi");
    assert.match(accept.payTo, /^addr_test1/);
    assert.equal(accept.asset, USDM_PREPROD_ASSET);
    assert.ok(accept.extra.terms);
    assert.ok(accept.extra.referenceSignature);
    assert.ok(accept.extra.referenceKey);
    assert.ok(accept.extra.blockchainIdentifier);
    const bodyPart = accept.extra.inputCommitment?.parts?.find((part) => part.name === "body");
    assert.ok(bodyPart, "Masumi quote commits to the request body");
    assert.match(bodyPart.digest, /^[0-9a-f]{64}$/);
    const secondChallenge = await fetch(`${gateway.base}/start_job/escrow`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ title: "different escrowed job" }),
    });
    const secondAccept = decode(secondChallenge.headers.get("PAYMENT-REQUIRED")).accepts[0];
    const secondBodyPart = secondAccept.extra.inputCommitment?.parts?.find((part) => part.name === "body");
    assert.notEqual(secondBodyPart.digest, bodyPart.digest, "different bodies must produce different commitments");

    // A paid Masumi retry needs a real signed Cardano transaction, so exercise
    // the binding extraction and quote persistence here; the default-transfer
    // test above covers the middleware/proxy/settlement path.
    const binding = bindingFromPaymentHeader(
      Buffer.from(
        JSON.stringify({
          x402Version: 2,
          accepted: accept,
          payload: { transaction: "AA==", nonce: "aa#0" },
        }),
      ).toString("base64"),
      "req-masumi",
    );
    assert.equal(binding["x-nightpay-x402-transfer-method"], "masumi");
    assert.match(binding["x-nightpay-x402-terms-digest"], /^[0-9a-f]{64}$/);
    assert.equal(
      binding["x-nightpay-x402-blockchain-identifier"],
      accept.extra.blockchainIdentifier,
    );

    const stored = JSON.parse(await readFile(gateway.config.masumi.storagePath, "utf8"));
    assert.ok(
      stored.entries.some(
        (entry) => entry.terms?.requirements?.extra?.assetTransferMethod === "masumi",
      ),
    );
    assert.equal(upstream.calls.length, 0);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("a paid job payment cannot be replayed or run concurrently", async () => {
  const upstream = await startStubUpstream();
  const gateway = await startGateway(configFor({ X402_UPSTREAM_URL: upstream.url }));
  try {
    const { required } = await requestPayment(gateway.base);
    const payment = paidPayload(required.accepts[0]);
    const header = Buffer.from(JSON.stringify(payment)).toString("base64");
    const send = () =>
      fetch(`${gateway.base}/start_job`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "PAYMENT-SIGNATURE": header,
        },
        body: JSON.stringify({}),
      });
    const [first, second] = await Promise.all([send(), send()]);
    const statuses = [first.status, second.status];
    assert.equal(statuses.filter((status) => status === 200).length, 1);
    assert.equal(
      upstream.calls.filter((call) => call.url === "/start_job").length,
      1,
      "only one request may create a job",
    );
    const replay = await send();
    assert.equal(replay.status, 402);
    assert.equal(upstream.calls.filter((call) => call.url === "/start_job").length, 1);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("upstream 4xx cancels settlement", async () => {
  const upstream = await startStubUpstream({ status: 400, body: { error: "invalid" } });
  const facilitator = mockFacilitator();
  const gateway = await startGateway(configFor({ X402_UPSTREAM_URL: upstream.url }), facilitator);
  try {
    const { required } = await requestPayment(gateway.base);
    const payment = paidPayload(required.accepts[0]);
    const response = await fetch(`${gateway.base}/start_job`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "PAYMENT-SIGNATURE": Buffer.from(JSON.stringify(payment)).toString("base64"),
      },
      body: JSON.stringify({}),
    });
    assert.equal(response.status, 400);
    assert.equal(response.headers.get("PAYMENT-RESPONSE"), null);
    assert.equal(facilitator.calls.settle, 0);
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("operator bypass works only on loopback with the operator bearer", async () => {
  const upstream = await startStubUpstream();
  const gateway = await startGateway(
    configFor({
      X402_UPSTREAM_URL: upstream.url,
      X402_OPERATOR_BYPASS: "1",
    }),
  );
  try {
    const allowed = await fetch(`${gateway.base}/start_job`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: "Bearer operator-secret",
      },
      body: JSON.stringify({}),
    });
    assert.equal(allowed.status, 200);
    assert.equal(allowed.headers.get("x-nightpay-x402-bypass"), "operator");

    const denied = await fetch(`${gateway.base}/start_job`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: "Bearer wrong",
      },
      body: JSON.stringify({}),
    });
    assert.equal(denied.status, 402);

    const proxied = await fetch(`${gateway.base}/start_job`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: "Bearer operator-secret",
        "x-forwarded-for": "203.0.113.10",
      },
      body: JSON.stringify({}),
    });
    assert.equal(proxied.status, 402, "proxy-forwarded requests cannot use operator bypass");
  } finally {
    await gateway.close();
    await upstream.close();
  }
});

test("binding header extraction stays non-secret and computes the Masumi digest", () => {
  const accepted = {
    scheme: "exact",
    network: "cardano:preprod",
    asset: "lovelace",
    amount: "5",
    payTo: PREPROD_PAY_TO,
    maxTimeoutSeconds: 60,
    extra: {
      assetTransferMethod: "masumi",
      terms: {
        version: "1",
        paymentType: "Web3CardanoV2",
        sellerAddress: PREPROD_PAY_TO,
        sellerNonce: "11".repeat(32),
        buyerNonce: "",
        inputHash: "22".repeat(32),
        payByTime: "1700000000000",
        submitResultTime: "1700000900000",
        unlockTime: "1700001800000",
        externalDisputeUnlockTime: "1700002700000",
      },
      referenceKey: "a0",
      referenceSignature: "a1",
      blockchainIdentifier: "abcd",
    },
  };
  const header = Buffer.from(
    JSON.stringify({ x402Version: 2, accepted, payload: { transaction: "AA==", nonce: "aa#0" } }),
  ).toString("base64");
  const binding = bindingFromPaymentHeader(header, "req-1");
  assert.equal(binding["x-nightpay-x402-transfer-method"], "masumi");
  assert.equal(binding["x-nightpay-x402-network"], "cardano:preprod");
  assert.equal(binding["x-nightpay-x402-blockchain-identifier"], "abcd");
  assert.match(binding["x-nightpay-x402-terms-digest"], /^[0-9a-f]{64}$/);
  assert.equal(JSON.stringify(binding).includes("AA=="), false);
});
