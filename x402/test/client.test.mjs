import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import http from "node:http";
import { promisify } from "node:util";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { USDM_PREPROD_ASSET } from "@x402/cardano";
import { createLocalFacilitator } from "../src/facilitator.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const PAY_TO = "addr_test1vz9d7ydn7r0m6jv8h0n7x5zq3m4y6k2w8s9p0c1d2e3f4g5h6j7k8l9m0n";

function paymentRequired(url) {
  return {
    x402Version: 2,
    error: "payment required",
    resource: { url, description: "NightPay job creation", mimeType: "application/json" },
    accepts: [
      {
        scheme: "exact",
        network: "cardano:preprod",
        asset: USDM_PREPROD_ASSET,
        amount: "10000",
        payTo: PAY_TO,
        maxTimeoutSeconds: 600,
        extra: { confirmationPolicy: { l1Confirmations: 1 } },
      },
    ],
    extensions: {},
  };
}

async function stubServer(handler) {
  const server = http.createServer(handler);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

const execFileAsync = promisify(execFile);

async function runClient(args, env = {}) {
  try {
    const { stdout, stderr } = await execFileAsync(
      process.execPath,
      ["src/client.mjs", ...args],
      {
        cwd: ROOT,
        encoding: "utf8",
        timeout: 30_000,
        env: { ...process.env, CARDANO_MNEMONIC: "", X402_NETWORK: "", ...env },
      },
    );
    return { status: 0, stdout, stderr };
  } catch (error) {
    return {
      status: typeof error.code === "number" ? error.code : 1,
      stdout: error.stdout || "",
      stderr: error.stderr || "",
    };
  }
}

test("quote prints the 402 requirements without a mnemonic", async () => {
  const required = paymentRequired("http://127.0.0.1/start_job");
  let seenMethod;
  const server = await stubServer((req, res) => {
    seenMethod = req.method;
    res.writeHead(402, {
      "content-type": "application/json",
      "PAYMENT-REQUIRED": Buffer.from(JSON.stringify(required)).toString("base64"),
    });
    res.end("{}");
  });
  try {
    const result = await runClient(["quote", "--url", `${server.url}/start_job`, "--json"]);
    assert.equal(result.status, 0, result.stderr);
    const output = JSON.parse(result.stdout);
    assert.equal(output.status, 402);
    assert.equal(output.paymentRequired.x402Version, 2);
    assert.equal(output.paymentRequired.accepts[0].network, "cardano:preprod");
    assert.equal(output.paymentRequired.accepts[0].asset, USDM_PREPROD_ASSET);
    assert.equal(seenMethod, "POST", "known paid routes infer POST");
    assert.equal(result.stdout.includes("mnemonic"), false);
  } finally {
    await server.close();
  }
});

test("actions lists the catalog and execute infers POST/dry-run terms", async () => {
  const termsHash = "a".repeat(64);
  let seenMethod;
  let seenPath;
  const server = await stubServer((req, res) => {
    seenMethod = req.method;
    seenPath = req.url;
    if (req.url === "/actions") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        actions: [{
          id: "artex.generate",
          title: "ARTEX",
          price: { amount: "250000" },
          networks: ["cardano:preprod"],
          terms: { hash: termsHash, url: "/actions/artex.generate/terms" },
          execute_url: "/actions/artex.generate/execute",
        }],
        hires: [],
      }));
      return;
    }
    const required = paymentRequired(`${server.url}/actions/artex.generate/execute`);
    required.accepts[0].extra.nightpay = {
      action_id: "artex.generate",
      terms_hash: termsHash,
      requires_agent_id: true,
    };
    res.writeHead(402, {
      "content-type": "application/json",
      "PAYMENT-REQUIRED": Buffer.from(JSON.stringify(required)).toString("base64"),
    });
    res.end("{}");
  });
  try {
    const listed = await runClient(["actions", "--gateway", server.url, "--json"]);
    assert.equal(listed.status, 0, listed.stderr);
    assert.equal(JSON.parse(listed.stdout).actions[0].id, "artex.generate");

    const quoted = await runClient([
      "execute",
      "--action", "artex.generate",
      "--gateway", server.url,
      "--dry-run",
      "--json",
    ]);
    assert.equal(quoted.status, 0, quoted.stderr);
    const output = JSON.parse(quoted.stdout);
    assert.equal(output.paymentRequired.accepts[0].nightpay.terms_hash, termsHash);
    assert.equal(seenMethod, "POST");
    assert.equal(seenPath, "/actions/artex.generate/execute");
  } finally {
    await server.close();
  }
});

test("pay refuses to sign without a mnemonic", async () => {
  const required = paymentRequired("http://127.0.0.1/start_job");
  const server = await stubServer((_req, res) => {
    res.writeHead(402, {
      "content-type": "application/json",
      "PAYMENT-REQUIRED": Buffer.from(JSON.stringify(required)).toString("base64"),
    });
    res.end("{}");
  });
  try {
    const result = await runClient(["pay", "--url", `${server.url}/start_job`]);
    assert.equal(result.status, 2);
    assert.match(result.stderr, /CARDANO_MNEMONIC/);
  } finally {
    await server.close();
  }
});

test("client passes through a non-402 response", async () => {
  const server = await stubServer((_req, res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true }));
  });
  try {
    const result = await runClient(["pay", "--url", server.url, "--json"]);
    assert.equal(result.status, 0, result.stderr);
    const output = JSON.parse(result.stdout);
    assert.equal(output.status, 200);
    assert.deepEqual(output.body, { ok: true });
  } finally {
    await server.close();
  }
});

test("client exits nonzero on a non-402 error response", async () => {
  const server = await stubServer((_req, res) => {
    res.writeHead(500, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "boom" }));
  });
  try {
    const result = await runClient(["pay", "--url", server.url, "--json"]);
    assert.equal(result.status, 1);
  } finally {
    await server.close();
  }
});

test("local facilitator fails closed without a chain provider", () => {
  assert.throws(() => createLocalFacilitator({}), /BLOCKFROST_PROJECT_ID|provider/);
});
