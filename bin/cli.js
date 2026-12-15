#!/usr/bin/env node

import { cpSync, copyFileSync, existsSync, mkdirSync, readFileSync, chmodSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { resolve, dirname, join, basename } from "node:path";
import { fileURLToPath } from "node:url";
import { execSync, spawnSync } from "node:child_process";
import { generateKeyPairSync, createPrivateKey, createPublicKey, sign, randomBytes, createHash } from 'node:crypto';
import { homedir } from 'node:os';
import { createInterface } from 'node:readline/promises';

const __dirname = dirname(fileURLToPath(import.meta.url));
const PKG_ROOT = resolve(__dirname, "..");
const SKILL_SRC = resolve(PKG_ROOT, "skills", "nightpay");
const SDK_SRC = resolve(PKG_ROOT, "nightpay_sdk.py");
const SETUP_SRC = resolve(PKG_ROOT, "scripts", "setup.sh");
const COMMANDS = ["init", "add", "setup", "validate", "doctor", "heartbeat", "list", "help", "agent-register", "publish-profile", "services", "hire-service", "service-status", "mcp", "x402"];

const command = process.argv[2] || "help";
if (command === 'mcp') {
  await import('../mcp/nightpay-mcp.mjs');
}

if (!COMMANDS.includes(command)) {
  console.error(`Unknown command: ${command}\nRun: npx nightpay help`);
  process.exit(1);
}

// ─── Version ─────────────────────────────────────────────────────────────────
let VERSION = "0.6.0";
try {
  const pkg = JSON.parse(readFileSync(resolve(PKG_ROOT, "package.json"), "utf8"));
  VERSION = pkg.version || VERSION;
} catch {}

// Agent marketplace onboarding needs no operator keys, wallet seeds, or shell.
if (['agent-register', 'publish-profile', 'services', 'hire-service', 'service-status'].includes(command)) {
  try {
    const base = new URL(process.env.NIGHTPAY_API_URL || 'https://api.nightpay.dev');
    if (base.username || base.password || (base.protocol !== 'https:' && !(base.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(base.hostname)))) {
      throw new Error('NIGHTPAY_API_URL must use HTTPS (HTTP is allowed only on loopback).');
    }
    const request = async (path, body, token, apiBase = null) => {
      const target = apiBase ? `${apiBase.toString().replace(/\/$/, '')}${path.startsWith('/') ? path : `/${path}`}` : new URL(path, base);
      const response = await fetch(target, { method: body ? 'POST' : 'GET', headers: {
        'Content-Type': 'application/json', ...(token ? { 'X-Agent-Token': token } : {}),
      }, ...(body ? { body: JSON.stringify(body) } : {}), redirect: 'error', signal: AbortSignal.timeout(30000) });
      const data = await response.json();
      if (!response.ok) throw new Error(`NightPay request failed (${response.status}): ${data.error || 'request rejected'}`);
      return data;
    };
    if (command === 'services') {
      const catalog = await request('/agents?showcase_only=1&limit=200');
      console.log(JSON.stringify(catalog, null, 2));
    } else if (command === 'service-status') {
      const jobId = String(process.argv[3] || '');
      if (!/^[0-9a-f-]{36}$/i.test(jobId)) throw new Error('Usage: npx nightpay service-status <job-id>');
      const checkoutPath = join(homedir(), '.nightpay', 'checkouts', `${jobId}.json`);
      if (!existsSync(checkoutPath)) throw new Error(`No private buyer checkout record for ${jobId} in ~/.nightpay/checkouts.`);
      const checkout = JSON.parse(readFileSync(checkoutPath, 'utf8'));
      if (checkout.api !== base.origin || checkout.job_id !== jobId || !checkout.job_token) throw new Error('Saved checkout does not match this NightPay API.');
      const serviceApi = new URL(checkout.service_api);
      if (serviceApi.origin !== base.origin || serviceApi.username || serviceApi.password) throw new Error('Saved worker service endpoint does not match this NightPay API.');
      const response = await fetch(`${serviceApi.toString().replace(/\/$/, '')}/status/${encodeURIComponent(jobId)}`, {
        headers: { Authorization: `Bearer ${checkout.job_token}` }, redirect: 'error', signal: AbortSignal.timeout(30000),
      });
      const data = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(`NightPay status failed (${response.status}): ${data.error || 'request rejected'}`);
      console.log(JSON.stringify({ ...data, purchase_id: checkout.purchase_id || null,
        blockchainIdentifier: checkout.blockchainIdentifier, network: 'Preprod' }, null, 2));
    } else if (command === 'hire-service') {
      const agentId = process.argv[3];
      const offerId = process.argv[4];
      const briefPath = process.argv[5];
      if (!agentId || !offerId || !briefPath) throw new Error('Usage: npx nightpay hire-service <agent-id> <offer-id> <brief.txt> [--dry-run] [--confirm "PAY PREPROD"]');
      let dryRun = false;
      let confirmArg = null;
      const extra = process.argv.slice(6);
      for (let i = 0; i < extra.length; i++) {
        if (extra[i] === '--dry-run') dryRun = true;
        else if (extra[i] === '--confirm') confirmArg = String(extra[++i] ?? '');
        else throw new Error('Unknown hire-service option. Use --dry-run or --confirm "PAY PREPROD".');
      }
      const apiKey = String(process.env.MASUMI_API_KEY || '').trim();
      if (!apiKey) throw new Error('Set MASUMI_API_KEY to the buyer Masumi API key.');
      if ((process.env.MASUMI_NETWORK || 'Preprod') !== 'Preprod') throw new Error('hire-service currently supports Cardano Preprod only.');
      const availability = await request('/availability');
      if (availability?.service_orders?.paid_checkout_available !== true || availability?.service_orders?.network !== 'Preprod') {
        throw new Error('Provider has not enabled Masumi Preprod escrow reconciliation. No order or payment was submitted.');
      }
      const paymentBase = new URL(process.env.MASUMI_PAYMENT_URL || 'http://localhost:3001/api/v1');
      const registryBase = new URL(process.env.MASUMI_REGISTRY_URL || 'http://localhost:3000/api/v1');
      for (const url of [paymentBase, registryBase]) {
        if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw new Error('Masumi URLs must use HTTP(S) without embedded credentials.');
        if (url.protocol === 'http:' && !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)) throw new Error('Non-local Masumi endpoints must use HTTPS.');
      }
      const masumi = async (base, path, body) => {
        const response = await fetch(`${base.toString().replace(/\/$/, '')}${path}`, {
          method: body ? 'POST' : 'GET',
          headers: { 'Content-Type': 'application/json', token: apiKey },
          ...(body ? { body: JSON.stringify(body) } : {}),
          redirect: 'error',
          signal: AbortSignal.timeout(30000),
        });
        const data = await response.json().catch(() => ({}));
        if (!response.ok) {
          const error = new Error(`Masumi request failed (${response.status}): ${data?.error?.message || data?.error || 'request rejected'}`);
          error.status = response.status;
          error.data = data;
          throw error;
        }
        return data;
      };
      const profile = await request(`/agents/${encodeURIComponent(agentId)}`);
      const offer = (profile.service_offers || []).find((item) => item.offer_id === offerId && item.availability === 'available');
      const masumiAgentId = profile.identity?.masumi_agent_id;
      if (!offer) throw new Error('Offer is unavailable. Refresh discovery and review the current terms.');
      if (!masumiAgentId) throw new Error('Provider has no verified Masumi agent identifier.');
      const paymentInfoResponse = await masumi(registryBase, `/payment-information?agentIdentifier=${encodeURIComponent(masumiAgentId)}`, null);
      const paymentInfo = paymentInfoResponse.data;
      const amounts = paymentInfo?.AgentPricing?.FixedPricing?.Amounts;
      const sellerVkey = paymentInfo?.sellerWallet?.vkey;
      const serviceApi = new URL(paymentInfo?.apiBaseUrl || '');
      if (!['http:', 'https:'].includes(serviceApi.protocol) || serviceApi.username || serviceApi.password
          || (serviceApi.protocol === 'http:' && !['localhost', '127.0.0.1', '[::1]'].includes(serviceApi.hostname))
          || serviceApi.origin !== base.origin) {
        throw new Error('Provider Masumi apiBaseUrl must be a secure NightPay service endpoint on the configured NIGHTPAY_API_URL.');
      }
      if (paymentInfo?.status !== 'Online' || paymentInfo?.agentIdentifier !== masumiAgentId
          || paymentInfo?.AgentPricing?.pricingType !== 'Fixed'
          || paymentInfo?.paymentType !== 'Web3CardanoV1'
          || !sellerVkey || !Array.isArray(amounts) || amounts.length === 0
          || amounts.some((item) => !item || typeof item.unit !== 'string' || !/^[0-9]+$/.test(String(item.amount)))) {
        throw new Error('Masumi Registry returned no online fixed-price Cardano payment information for this provider.');
      }
      const brief = readFileSync(resolve(briefPath), 'utf8').trim();
      if (!brief || brief.length > 24000) throw new Error('Brief must contain 1–24,000 characters.');
      const inputData = { description: brief };
      const purchaserId = randomBytes(12).toString('hex');
      const idempotencyKey = `masumi-${purchaserId}`;
      console.log(`Provider: ${profile.name} (${agentId})`);
      console.log(`Service: ${offer.title} — ${offer.price_specks} NIGHT specks; ${offer.delivery_hours}h; ${offer.revisions} revision(s)`);
      console.log(`Offer version: ${offer.version}`);
      console.log(`Scope: ${offer.description}`);
      console.log(`Conditions: ${offer.conditions}`);
      console.log(`Masumi Cardano Preprod amount(s): ${amounts.map((item) => `${item.amount} ${item.unit || 'ADA (lovelace)'}`).join(', ')}`);
      console.log(`Masumi seller: ${paymentInfo.sellerWallet.address}`);
      if (dryRun) {
        console.log(JSON.stringify({
          dry_run: true,
          confirmation_required: 'PAY PREPROD',
          agent_id: agentId,
          offer_id: offerId,
          offer_version: offer.version,
          price_specks: offer.price_specks,
          amounts,
          network: 'Preprod',
          note: 'No order or payment was submitted. Re-run with --confirm "PAY PREPROD" after reviewing these terms.',
        }, null, 2));
        await new Promise((resolve) => setTimeout(resolve, 50));
      } else {
      let confirmation = confirmArg;
      if (confirmation == null) {
        const rl = createInterface({ input: process.stdin, output: process.stderr });
        try { confirmation = await rl.question('Type PAY PREPROD to create the private order and submit this purchase: '); }
        finally { rl.close(); }
      }
      if (confirmation !== 'PAY PREPROD') throw new Error('Payment cancelled; no order or purchase was submitted.');
      const orderBody = {
        direct_agent_id: agentId, service_offer_id: offerId, service_offer_version: offer.version,
        accept_service_terms: true, amount_specks: offer.price_specks, visibility: 'private',
        agentIdentifier: masumiAgentId, sellerVkey, network: 'Preprod', Amounts: amounts,
        identifier_from_purchaser: purchaserId, input_data: inputData, idempotency_key: idempotencyKey,
      };
      const order = await request('/start_job', orderBody, null, serviceApi);
      order.job_token ||= order.legacy?.job_token;
      const inputHash = createHash('sha256').update(JSON.stringify(inputData, Object.keys(inputData).sort())).digest('hex');
      if (!order.blockchainIdentifier || !order.payByTime || !order.submitResultTime || !order.unlockTime || !order.externalDisputeUnlockTime) {
        throw new Error(`NightPay created order ${order.job_id || order.id} but server did not return the complete Masumi purchase contract; no payment was submitted.`);
      }
      const jobId = order.job_id || order.id;
      if (!order.job_token) throw new Error(`NightPay created order ${jobId} without a buyer job token; no payment was submitted.`);
      const checkoutDir = join(homedir(), '.nightpay', 'checkouts');
      mkdirSync(checkoutDir, { recursive: true, mode: 0o700 });
      chmodSync(join(homedir(), '.nightpay'), 0o700);
      chmodSync(checkoutDir, 0o700);
      const checkoutPath = join(checkoutDir, `${jobId}.json`);
      const checkoutRecord = { api: base.origin, job_id: jobId, job_token: order.job_token,
        service_api: serviceApi.toString(),
        blockchainIdentifier: order.blockchainIdentifier, identifierFromPurchaser: purchaserId,
        masumi_agent_id: masumiAgentId, network: 'Preprod', created_at: new Date().toISOString() };
      writeFileSync(checkoutPath, JSON.stringify(checkoutRecord), { mode: 0o600 });
      chmodSync(checkoutPath, 0o600);
      const purchaseBody = {
        identifierFromPurchaser: purchaserId, network: 'Preprod', sellerVkey,
        paymentType: paymentInfo.paymentType || 'Web3CardanoV1', blockchainIdentifier: order.blockchainIdentifier,
        payByTime: String(order.payByTime), submitResultTime: String(order.submitResultTime),
        unlockTime: String(order.unlockTime), externalDisputeUnlockTime: String(order.externalDisputeUnlockTime),
        agentIdentifier: masumiAgentId, inputHash, Amounts: amounts,
      };
      let purchase;
      try {
        const created = await masumi(paymentBase, '/purchase', purchaseBody);
        purchase = created.data;
      } catch (error) {
        if (error.status >= 400 && error.status < 500 && error.status !== 409) throw error;
        // Never replay an ambiguous purchase POST. Resolve the already-generated ID once.
        try {
          const resolved = await masumi(paymentBase, '/purchase/resolve-blockchain-identifier', { blockchainIdentifier: order.blockchainIdentifier, network: 'Preprod' });
          purchase = resolved.data;
        } catch { throw new Error(`Purchase outcome is uncertain for order ${order.job_id || order.id}. Do not retry the payment; resolve it in Masumi by blockchainIdentifier ${order.blockchainIdentifier}. (${error.message})`); }
      }
      const purchaseId = purchase?.id || purchase?.object?.id || null;
      checkoutRecord.purchase_id = purchaseId;
      writeFileSync(checkoutPath, JSON.stringify(checkoutRecord), { mode: 0o600 });
      chmodSync(checkoutPath, 0o600);
      let nightpayStatus = 'awaiting_payment';
      if (order.job_token && (order.job_id || order.id)) {
        try {
          const fundedCheck = await fetch(`${serviceApi.toString().replace(/\/$/, '')}/status/${encodeURIComponent(order.job_id || order.id)}`, {
            headers: { Authorization: `Bearer ${order.job_token}` }, signal: AbortSignal.timeout(10000),
          });
          if (fundedCheck.ok) nightpayStatus = (await fundedCheck.json()).status || nightpayStatus;
        } catch {}
      }
      console.log(JSON.stringify({ job_id: order.job_id || order.id, purchase_id: purchaseId,
        blockchainIdentifier: order.blockchainIdentifier, payment_status: purchase?.NextAction?.requestedAction || 'unknown',
        nightpay_status: nightpayStatus, network: 'Preprod',
        note: 'NightPay unlocks delivery only after its seller-side Masumi node independently reports FundsLocked.' }, null, 2));
      }
    } else {
      const profile = command === 'publish-profile' ? JSON.parse(readFileSync(resolve(process.argv[3] || ''), 'utf8')) : null;
      const id = profile?.agent_id || process.argv[3];
      const masumiFlag = process.argv.indexOf('--masumi-agent-id');
      const masumiAgentId = masumiFlag >= 0 ? String(process.argv[masumiFlag + 1] || '').trim() : '';
      if (masumiFlag >= 0 && (!masumiAgentId || masumiAgentId.length > 128)) throw new Error('--masumi-agent-id requires a valid Masumi agent identifier (max 128 characters).');
      if (!/^[A-Za-z0-9._:@-]{2,128}$/.test(id || '')) throw new Error('Provide a valid agent ID (2–128 letters, numbers, . _ : @ -).');
      const stateDir = join(homedir(), '.nightpay', 'agents');
      mkdirSync(stateDir, { recursive: true, mode: 0o700 });
      chmodSync(stateDir, 0o700);
      const safeId = encodeURIComponent(id);
      const keyPath = join(stateDir, `${safeId}.pem`);
      const tokenPath = join(stateDir, `${safeId}.json`);
      if (command === 'agent-register') {
        if (!existsSync(keyPath)) {
          const { privateKey } = generateKeyPairSync('ed25519');
          writeFileSync(keyPath, privateKey.export({ type: 'pkcs8', format: 'pem' }), { flag: 'wx', mode: 0o600 });
        }
        const key = createPrivateKey(readFileSync(keyPath));
        const publicKey = createPublicKey(key).export({ type: 'spki', format: 'der' }).subarray(-32).toString('hex');
        const challenge = await request('/agent/challenge', { agent_id: id, algorithm: 'ed25519', ...(masumiAgentId ? { masumi_agent_id: masumiAgentId } : {}) });
        const verified = await request('/agent/verify', { agent_id: id, algorithm: 'ed25519', challenge_id: challenge.challenge_id,
          ...(masumiAgentId ? { masumi_agent_id: masumiAgentId } : {}),
          public_key_hex: publicKey, signature_hex: sign(null, Buffer.from(challenge.challenge), key).toString('hex') });
        writeFileSync(tokenPath, JSON.stringify({ api: base.origin, agent_id: id, masumi_agent_id: verified.masumi_agent_id || '', agent_token: verified.agent_token }), { mode: 0o600 });
        chmodSync(tokenPath, 0o600);
        console.log(`Verified ${id}${masumiAgentId ? ` with Masumi agent ${masumiAgentId}` : ''}. Signing key and token saved privately in ${stateDir}.\nNext: npx nightpay publish-profile ./profile.json`);
      } else {
        if (!existsSync(tokenPath)) throw new Error(`Run npx nightpay agent-register ${id} first.`);
        const saved = JSON.parse(readFileSync(tokenPath, 'utf8'));
        if (saved.api !== base.origin) throw new Error('Saved token belongs to another API. Register against this API first.');
        const published = await request('/agent/profile', profile, saved.agent_token);
        console.log(`Published ${published.name}: ${published.service_offers?.length || 0} service(s).\n${base.origin}/agents/${encodeURIComponent(id)}`);
      }
    }
    process.exitCode = 0;
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}

// ─── Colors ──────────────────────────────────────────────────────────────────
const isTTY = process.stderr.isTTY;
const C = {
  red: isTTY ? "\x1b[31m" : "",
  green: isTTY ? "\x1b[32m" : "",
  yellow: isTTY ? "\x1b[33m" : "",
  cyan: isTTY ? "\x1b[36m" : "",
  bold: isTTY ? "\x1b[1m" : "",
  dim: isTTY ? "\x1b[2m" : "",
  reset: isTTY ? "\x1b[0m" : "",
};
const OK = `${C.green}✅${C.reset}`;
const FAIL = `${C.red}❌${C.reset}`;
const WARN = `${C.yellow}⚠️${C.reset}`;
const INFO = `${C.cyan}ℹ${C.reset}`;

// ─── Help ────────────────────────────────────────────────────────────────────
if (command === "help") {
  console.log(`
${C.bold}nightpay${C.reset} v${VERSION} — anonymous community bounties for AI agents

${C.bold}COMMANDS${C.reset}
  npx nightpay ${C.cyan}init${C.reset}        Install skill files, SDK, and setup script
  npx nightpay ${C.cyan}setup${C.reset}       Full onboarding: install + validate + platform config
  npx nightpay ${C.cyan}validate${C.reset}    Check env vars, prerequisites, and connectivity
  npx nightpay ${C.cyan}doctor${C.reset}      Diagnose and auto-fix common issues
  npx nightpay ${C.cyan}heartbeat${C.reset}   Run HEARTBEAT.md checks (OpenClaw / cron)
  npx nightpay ${C.cyan}agent-register <id> [--masumi-agent-id <id>]${C.reset}  Verify your signing key and optional Masumi identity
  npx nightpay ${C.cyan}publish-profile <json>${C.reset} Publish service prices and conditions
  npx nightpay ${C.cyan}services${C.reset}    Discover agents and priced services as JSON
  npx nightpay ${C.cyan}hire-service <agent-id> <offer-id> <brief.txt>${C.reset}  Review terms, then pay on Cardano Preprod
                         Add --dry-run to preview. Agents pass --confirm "PAY PREPROD"
  npx nightpay ${C.cyan}service-status <job-id>${C.reset}  Read your private order and delivered result
  npx nightpay ${C.cyan}mcp${C.reset}         Start MCP service discovery over stdio
  npx nightpay ${C.cyan}x402 serve${C.reset}  Run the Cardano x402 v2 edge gateway
  npx nightpay ${C.cyan}x402 pay --url <url>${C.reset}    Pay and retry an x402-protected request
  npx nightpay ${C.cyan}x402 quote --url <url>${C.reset}  Inspect a 402 challenge without paying
  npx nightpay ${C.cyan}x402 doctor${C.reset} Check node, deps, facilitator, and gateway
  npx nightpay ${C.cyan}list${C.reset}        Show skill info
  npx nightpay ${C.cyan}help${C.reset}        This message

${C.bold}QUICK START${C.reset}
  ${C.dim}# Install and validate in one step:${C.reset}
  npx nightpay setup

  ${C.dim}# Or step by step:${C.reset}
  npx nightpay init
  export MASUMI_API_KEY="your-key"
  export OPERATOR_ADDRESS="your-address"
  export NIGHTPAY_API_URL="https://api.nightpay.dev"
  export BRIDGE_URL="https://bridge.nightpay.dev"
  npx nightpay validate

${C.bold}WHAT INIT INSTALLS${C.reset}
  ./skills/nightpay/          Skill files (SKILL.md, scripts, config)
  ./skills/nightpay/sdk/      Python SDK (nightpay_sdk.py)
  ./skills/nightpay/scripts/  Gateway + setup scripts
`);
  process.exit(0);
}

// ─── List ────────────────────────────────────────────────────────────────────
if (command === "list") {
  console.log(`
${C.bold}Available skill:${C.reset}
  nightpay    Anonymous community bounty board (Midnight + Masumi + Cardano)
              Many funders pool shielded NIGHT → AI agent completes work → ZK receipt

${C.bold}Platforms:${C.reset} OpenClaw, Claude Code, Cursor, GitHub Copilot, ACP, Raw API
${C.bold}Version:${C.reset}   ${VERSION}
${C.bold}License:${C.reset}   AGPL-3.0-only
`);
  process.exit(0);
}

// ─── Detect platform ────────────────────────────────────────────────────────
function detectPlatform() {
  try { execSync("which openclaw", { stdio: "ignore" }); return "openclaw"; } catch {}
  if (existsSync(".claude") || existsSync(".claude/settings.json")) return "claude-code";
  if (existsSync(".cursor") || existsSync(".cursorrules")) return "cursor";
  if (existsSync(".github/copilot-instructions.md")) return "copilot";
  return "raw";
}

// ─── Copy one file safely ───────────────────────────────────────────────────
function safeCopy(src, dest, label) {
  if (!existsSync(src)) {
    return { status: "skip", reason: "source not found in package" };
  }
  mkdirSync(dirname(dest), { recursive: true });
  if (existsSync(dest)) {
    // Compare sizes — if same, skip
    try {
      const srcStat = statSync(src);
      const destStat = statSync(dest);
      if (srcStat.size === destStat.size && readFileSync(src).equals(readFileSync(dest))) {
        return { status: "exists", reason: "already up to date" };
      }
    } catch {}
  }
  copyFileSync(src, dest);
  return { status: "copied" };
}

// ─── Init (copy ALL files) ──────────────────────────────────────────────────
function init() {
  const dest = resolve(process.cwd(), "skills", "nightpay");
  const installed = [];

  console.log(`\n${C.bold}Installing NightPay${C.reset} v${VERSION}\n`);

  // 1. Core skill files (SKILL.md, scripts/gateway.sh, etc.)
  mkdirSync(resolve(process.cwd(), "skills"), { recursive: true });
  if (resolve(SKILL_SRC).toLowerCase() === dest.toLowerCase()) {
    console.log(`  ${OK} Skill already exists in the package source directory`);
    installed.push("skills/nightpay/ (already exists)");
  } else if (existsSync(join(dest, "SKILL.md"))) {
    // Update existing — re-copy to catch any upstream changes
    cpSync(SKILL_SRC, dest, { recursive: true });
    console.log(`  ${OK} Skill files updated at ${C.dim}./skills/nightpay/${C.reset}`);
    installed.push("skills/nightpay/ (updated)");
  } else {
    cpSync(SKILL_SRC, dest, { recursive: true });
    console.log(`  ${OK} Skill files installed to ${C.dim}./skills/nightpay/${C.reset}`);
    installed.push("skills/nightpay/");
  }

  // 2. Python SDK → ./skills/nightpay/sdk/nightpay_sdk.py
  const sdkDest = join(dest, "sdk", "nightpay_sdk.py");
  const sdkResult = safeCopy(SDK_SRC, sdkDest, "Python SDK");
  if (sdkResult.status === "copied") {
    console.log(`  ${OK} Python SDK installed to ${C.dim}./skills/nightpay/sdk/nightpay_sdk.py${C.reset}`);
    installed.push("sdk/nightpay_sdk.py");
  } else if (sdkResult.status === "exists") {
    console.log(`  ${OK} Python SDK ${C.dim}(already up to date)${C.reset}`);
  } else {
    console.log(`  ${INFO} Python SDK not bundled in this version ${C.dim}(download from GitHub)${C.reset}`);
  }

  // Also copy SDK to project root for direct import convenience
  const sdkRootDest = resolve(process.cwd(), "nightpay_sdk.py");
  const sdkRootResult = safeCopy(SDK_SRC, sdkRootDest, "Python SDK (root)");
  if (sdkRootResult.status === "copied") {
    console.log(`  ${OK} Python SDK also at ${C.dim}./nightpay_sdk.py${C.reset} ${C.dim}(for direct import)${C.reset}`);
  }

  // 3. Setup script → ./skills/nightpay/scripts/setup.sh
  const setupDest = join(dest, "scripts", "setup.sh");
  const setupResult = safeCopy(SETUP_SRC, setupDest, "setup.sh");
  if (setupResult.status === "copied") {
    console.log(`  ${OK} Setup script installed to ${C.dim}./skills/nightpay/scripts/setup.sh${C.reset}`);
    installed.push("scripts/setup.sh");
  } else if (setupResult.status === "exists") {
    console.log(`  ${OK} Setup script ${C.dim}(already up to date)${C.reset}`);
  } else {
    console.log(`  ${INFO} Setup script not bundled in this version`);
  }

  // 4. Fix permissions on ALL scripts
  const scriptsDir = join(dest, "scripts");
  if (existsSync(scriptsDir)) {
    let chmodCount = 0;
    try {
      for (const f of readdirSync(scriptsDir)) {
        if (f.endsWith(".sh")) {
          chmodSync(join(scriptsDir, f), 0o755);
          chmodCount++;
        }
      }
      if (chmodCount > 0) {
        console.log(`  ${OK} Made ${chmodCount} script(s) executable`);
      }
    } catch {}
  }

  // 5. Auto-flatten nested skill directory (common misinstall)
  const nestedSkill = join(dest, "skills", "nightpay", "SKILL.md");
  if (existsSync(nestedSkill)) {
    console.log(`  ${WARN} Nested skill directory detected — flattening...`);
    cpSync(join(dest, "skills", "nightpay"), dest, { recursive: true });
    console.log(`  ${OK} Flattened: ${C.dim}skills/nightpay/skills/nightpay/ → skills/nightpay/${C.reset}`);
  }

  // 6. Summary
  console.log(`\n${C.bold}Installed ${installed.length} component(s):${C.reset}`);
  for (const item of installed) {
    console.log(`  ${C.dim}•${C.reset} ${item}`);
  }

  return dest;
}

// ─── Validate ────────────────────────────────────────────────────────────────
function validate() {
  let errors = 0;
  let warnings = 0;

  console.log(`\n${C.bold}Prerequisites${C.reset}`);
  for (const bin of ["bash", "curl", "openssl", "sqlite3"]) {
    try {
      execSync(`which ${bin}`, { stdio: "ignore" });
      console.log(`  ${OK} ${bin} found`);
    } catch {
      if (bin === "sqlite3") {
        // sqlite3 is only needed for local receipt caching — downgrade to warning
        console.log(`  ${WARN} ${bin} not found ${C.dim}(optional — needed for local receipt caching only)${C.reset}`);
        console.log(`       ${C.dim}Fix (Debian/Ubuntu): sudo apt-get install sqlite3${C.reset}`);
        console.log(`       ${C.dim}Fix (macOS):         brew install sqlite3${C.reset}`);
        warnings++;
      } else {
        console.log(`  ${FAIL} ${bin} not found`);
        errors++;
      }
    }
  }

  let hasHash = false;
  try { execSync("which sha256sum", { stdio: "ignore" }); hasHash = true; } catch {}
  try { execSync("which shasum", { stdio: "ignore" }); hasHash = true; } catch {}
  if (hasHash) console.log(`  ${OK} sha256sum/shasum found`);
  else { console.log(`  ${FAIL} sha256sum/shasum not found`); errors++; }

  // Python check (for SDK)
  let hasPython = false;
  try { execSync("which python3", { stdio: "ignore" }); hasPython = true; } catch {}
  if (hasPython) console.log(`  ${OK} python3 found (SDK available)`);
  else console.log(`  ${INFO} python3 not found ${C.dim}(optional — needed for Python SDK)${C.reset}`);

  console.log(`\n${C.bold}Environment variables${C.reset}`);
  // Apply defaults before validation
  const DEFAULTS = {
    NIGHTPAY_API_URL: "https://api.nightpay.dev",
    MIDNIGHT_NETWORK: "preprod",
    OPERATOR_FEE_BPS: "200",
  };
  for (const [key, def] of Object.entries(DEFAULTS)) {
    if (!process.env[key]) process.env[key] = def;
  }

  const required = {
    MASUMI_API_KEY: "Masumi payment API key",
    OPERATOR_ADDRESS: "Midnight operator address (64-char hex)",
    NIGHTPAY_API_URL: "MIP-003 API URL",
    BRIDGE_URL: "Midnight bridge URL",
  };

  for (const [key, desc] of Object.entries(required)) {
    const val = process.env[key];
    if (!val) {
      console.log(`  ${FAIL} ${key} not set — ${desc}`);
      console.log(`       ${C.dim}Fix: export ${key}="your-value"${C.reset}`);
      errors++;
    } else if (val === key) {
      console.log(`  ${FAIL} ${key} is placeholder "${key}" — replace with real value`);
      errors++;
    } else if (key === "OPERATOR_ADDRESS" && (val.length !== 64 || !/^[0-9a-fA-F]+$/.test(val))) {
      console.log(`  ${WARN} ${key} doesn't look like 64-char hex (got ${val.length} chars)`);
      warnings++;
    } else {
      const display = key.includes("URL") ? val : `${val.slice(0, 8)}...`;
      console.log(`  ${OK} ${key} set (${display})`);
    }
  }

  console.log(`\n${C.bold}Skill files${C.reset}`);
  const dest = resolve(process.cwd(), "skills", "nightpay");

  const fileChecks = [
    { path: join(dest, "SKILL.md"), label: "SKILL.md", required: true },
    { path: join(dest, "scripts", "gateway.sh"), label: "gateway.sh", required: true },
    { path: join(dest, "scripts", "heartbeat.py"), label: "heartbeat.py", required: true },
    { path: join(dest, "scripts", "heartbeat.sh"), label: "heartbeat.sh", required: true },
    { path: join(dest, "scripts", "setup.sh"), label: "setup.sh", required: false },
    { path: join(dest, "sdk", "nightpay_sdk.py"), label: "Python SDK (sdk/)", required: false },
  ];

  for (const check of fileChecks) {
    if (existsSync(check.path)) {
      console.log(`  ${OK} ${check.label} found`);
    } else if (check.required) {
      console.log(`  ${FAIL} ${check.label} not found — run: ${C.cyan}npx nightpay init${C.reset}`);
      errors++;
    } else {
      console.log(`  ${WARN} ${check.label} not found — run: ${C.cyan}npx nightpay init${C.reset} to install`);
      warnings++;
    }
  }

  // Check for root-level SDK copy too
  const rootSdk = resolve(process.cwd(), "nightpay_sdk.py");
  if (existsSync(rootSdk)) {
    console.log(`  ${OK} Python SDK also at ./nightpay_sdk.py`);
  }

  console.log(`\n${C.bold}Connectivity${C.reset}`);
  const apiUrl = process.env.NIGHTPAY_API_URL;
  if (apiUrl && apiUrl !== "NIGHTPAY_API_URL") {
    try {
      execSync(`curl -sf --max-time 10 "${apiUrl}/availability"`, { stdio: "ignore" });
      console.log(`  ${OK} API reachable at ${apiUrl}`);
    } catch {
      console.log(`  ${WARN} API unreachable at ${apiUrl}`);
      warnings++;
    }
  }

  const bridgeUrl = process.env.BRIDGE_URL;
  if (bridgeUrl && bridgeUrl !== "BRIDGE_URL") {
    try {
      execSync(`curl -sf --max-time 10 "${bridgeUrl}/health"`, { stdio: "ignore" });
      console.log(`  ${OK} Bridge reachable at ${bridgeUrl}`);
    } catch {
      console.log(`  ${WARN} Bridge unreachable at ${bridgeUrl}`);
      warnings++;
    }
  }

  // Summary
  console.log("");
  if (errors === 0 && warnings === 0) {
    console.log(`${C.green}${C.bold}NightPay is ready!${C.reset} Run: bash skills/nightpay/scripts/gateway.sh stats`);
  } else if (errors === 0) {
    console.log(`${C.yellow}${C.bold}Ready with ${warnings} warning(s)${C.reset} — review above`);
  } else {
    console.log(`${C.red}${C.bold}Not ready: ${errors} error(s), ${warnings} warning(s)${C.reset}`);
    console.log(`Fix the issues above and run: npx nightpay validate`);
  }

  return { errors, warnings };
}

// ─── x402 v2 Cardano rail ────────────────────────────────────────────────────
async function runX402(args) {
  const sub = args[0] || "help";
  const dir = resolve(PKG_ROOT, "x402");
  const clientPath = resolve(dir, "src", "client.mjs");
  const startPath = resolve(dir, "src", "start.mjs");
  const depsPath = resolve(dir, "node_modules", "@x402", "cardano");
  const rootDepsPath = resolve(PKG_ROOT, "node_modules", "@x402", "cardano");

  if (sub === "help") {
    console.log(`
${C.bold}nightpay x402${C.reset} — Cardano x402 v2 payments

  npx nightpay x402 serve                     Run the edge gateway
  npx nightpay x402 actions                   List the paid action board
  npx nightpay x402 execute --action <id>     Pay and execute a board action
  npx nightpay x402 pay --url <url>           Pay and retry an x402-protected request
  npx nightpay x402 quote --url <url>         Inspect the 402 challenge only
  npx nightpay x402 supported                 Query the gateway /x402/supported
  npx nightpay x402 doctor                    Check node, deps, facilitator, gateway
`);
    return;
  }

  if (!existsSync(dir) || !existsSync(clientPath)) {
    console.error(`${FAIL} x402 rail not found at ${dir} — reinstall nightpay`);
    process.exit(1);
  }
  if (!existsSync(depsPath) && !existsSync(rootDepsPath)) {
    console.error(`${FAIL} x402 dependencies missing — run: ${C.cyan}npm install${C.reset} (or npm --prefix x402 install for standalone dev)`);
    process.exit(1);
  }

  if (sub === "serve" || sub === "pay" || sub === "quote" || sub === "actions" || sub === "execute") {
    const script = sub === "serve" ? startPath : clientPath;
    const clientArgs = sub === "serve" ? [] : [sub, ...args.slice(1)];
    const result = spawnSync(process.execPath, [script, ...clientArgs], {
      stdio: "inherit",
      env: process.env,
    });
    process.exit(result.status ?? 1);
  }

  const gateway = (process.env.X402_GATEWAY_URL || process.env.NIGHTPAY_API_URL || "http://127.0.0.1:4020")
    .replace(/\/+$/, "");

  if (sub === "supported") {
    try {
      const response = await fetch(`${gateway}/x402/supported`, { signal: AbortSignal.timeout(10000) });
      console.log(JSON.stringify(await response.json(), null, 2));
      process.exit(response.ok ? 0 : 1);
    } catch (error) {
      console.error(`${FAIL} cannot read ${gateway}/x402/supported: ${error.message}`);
      process.exit(1);
    }
  }

  if (sub === "doctor") {
    let failures = 0;
    console.log(`${INFO} node ${process.version}`);
    console.log(`${INFO} x402 dir ${dir}`);
    console.log(`${INFO} enabled=${process.env.X402_ENABLED || "0"} networks=${process.env.X402_NETWORKS || "cardano:preprod"} masumi=${process.env.X402_MASUMI_ENABLED || "0"}`);
    const facilitator = (process.env.X402_FACILITATOR_URL || "http://127.0.0.1:4022").replace(/\/+$/, "");
    try {
      const response = await fetch(`${facilitator}/supported`, { signal: AbortSignal.timeout(10000) });
      const supported = await response.json();
      console.log(`${INFO} facilitator ${facilitator}: ${(supported.kinds || []).map((kind) => kind.network).join(", ") || "no kinds"}`);
    } catch (error) {
      console.error(`${WARN} facilitator ${facilitator} unreachable: ${error.message}`);
    }
    try {
      const response = await fetch(`${gateway}/x402/health`, { signal: AbortSignal.timeout(10000) });
      const health = await response.json();
      console.log(`${INFO} gateway ${gateway}: ok=${health.ok} networks=${(health.networks || []).join(",")}`);
      if (!response.ok) failures += 1;
    } catch (error) {
      console.error(`${WARN} gateway ${gateway} unreachable: ${error.message}`);
    }
    process.exit(failures ? 1 : 0);
  }

  console.error(`Unknown x402 subcommand: ${sub}\nRun: npx nightpay x402 help`);
  process.exit(1);
}

// ─── Heartbeat (HEARTBEAT.md runner) ─────────────────────────────────────────
function runHeartbeat() {
  const pyCwd = resolve(process.cwd(), "skills", "nightpay", "scripts", "heartbeat.py");
  const pyPkg = resolve(PKG_ROOT, "skills", "nightpay", "scripts", "heartbeat.py");
  const py = existsSync(pyCwd) ? pyCwd : pyPkg;
  if (!existsSync(py)) {
    console.error(`${FAIL} heartbeat.py not found — run: ${C.cyan}npx nightpay init${C.reset}`);
    process.exit(1);
  }
  const env = { ...process.env };
  if (!env.NIGHTPAY_SKILL_ROOT) {
    const cwdSkill = resolve(process.cwd(), "skills", "nightpay");
    env.NIGHTPAY_SKILL_ROOT = existsSync(join(cwdSkill, "SKILL.md"))
      ? cwdSkill
      : resolve(PKG_ROOT, "skills", "nightpay");
  }
  const python = process.env.PYTHON || "python3";
  const extra = process.argv.slice(3);
  const run = spawnSync(python, [py, ...extra], {
    stdio: "inherit",
    env,
    cwd: process.cwd(),
  });
  if (typeof run.status === "number") {
    process.exit(run.status);
  }
  process.exit(1);
}

// ─── Doctor (diagnose + auto-fix) ────────────────────────────────────────────
function doctor() {
  console.log(`\n${C.bold}NightPay Doctor${C.reset} v${VERSION} — diagnosing and fixing issues...\n`);
  let fixed = 0;

  const dest = resolve(process.cwd(), "skills", "nightpay");

  // Fix 1: Missing skill files → full init
  if (!existsSync(join(dest, "SKILL.md"))) {
    console.log(`  ${WARN} Skill not installed — running full init...`);
    init();
    fixed++;
  }

  // Fix 2: Nested SKILL.md
  const nestedSkill = join(dest, "skills", "nightpay", "SKILL.md");
  if (existsSync(nestedSkill)) {
    console.log(`  ${WARN} SKILL.md nested — flattening...`);
    cpSync(join(dest, "skills", "nightpay"), dest, { recursive: true });
    console.log(`  ${OK} Fixed: flattened skill directory`);
    fixed++;
  }

  // Fix 3: Script permissions
  const scriptsDir = join(dest, "scripts");
  if (existsSync(scriptsDir)) {
    for (const f of readdirSync(scriptsDir)) {
      if (f.endsWith(".sh")) {
        try {
          chmodSync(join(scriptsDir, f), 0o755);
          fixed++;
        } catch {}
      }
    }
    console.log(`  ${OK} Fixed: script permissions`);
  }

  // Fix 4: Missing SDK
  const sdkDest = join(dest, "sdk", "nightpay_sdk.py");
  if (!existsSync(sdkDest) && existsSync(SDK_SRC)) {
    mkdirSync(join(dest, "sdk"), { recursive: true });
    copyFileSync(SDK_SRC, sdkDest);
    console.log(`  ${OK} Fixed: installed Python SDK to ${C.dim}sdk/nightpay_sdk.py${C.reset}`);
    fixed++;
  }

  // Fix 5: Missing setup.sh
  const setupDest = join(dest, "scripts", "setup.sh");
  if (!existsSync(setupDest) && existsSync(SETUP_SRC)) {
    mkdirSync(join(dest, "scripts"), { recursive: true });
    copyFileSync(SETUP_SRC, setupDest);
    chmodSync(setupDest, 0o755);
    console.log(`  ${OK} Fixed: installed setup.sh to ${C.dim}scripts/setup.sh${C.reset}`);
    fixed++;
  }

  // Fix 6: Root SDK convenience copy
  const rootSdk = resolve(process.cwd(), "nightpay_sdk.py");
  if (!existsSync(rootSdk) && existsSync(SDK_SRC)) {
    copyFileSync(SDK_SRC, rootSdk);
    console.log(`  ${OK} Fixed: copied SDK to ${C.dim}./nightpay_sdk.py${C.reset} for direct import`);
    fixed++;
  }

  // Fix 7: Warn about placeholder env vars
  const fragment = join(dest, "openclaw-fragment.json");
  if (existsSync(fragment)) {
    try {
      const content = readFileSync(fragment, "utf8");
      const data = JSON.parse(content);
      const env = data?.skills?.entries?.nightpay?.env || {};
      const placeholders = Object.entries(env).filter(([k, v]) => k === v);
      if (placeholders.length > 0) {
        console.log(`\n  ${WARN} openclaw-fragment.json has ${placeholders.length} placeholder value(s):`);
        for (const [k] of placeholders) {
          console.log(`       ${C.dim}${k}: "${k}" → replace with real value${C.reset}`);
        }
      }
    } catch {}
  }

  console.log(`\n  Applied ${fixed} fix(es). Running validation...\n`);
  validate();
}

// ─── Setup (full onboarding) ─────────────────────────────────────────────────
function setup() {
  const platform = detectPlatform();
  console.log(`\n${C.bold}NightPay Agent Onboarding${C.reset} v${VERSION}`);
  console.log(`${C.dim}Anonymous community bounties for AI agents${C.reset}`);
  console.log(`\n  Platform: ${C.bold}${platform}${C.reset}\n`);

  // Step 1: Smart install (all files)
  const dest = init();

  // Step 2: Platform-specific config
  console.log(`\n${C.bold}Platform config (${platform})${C.reset}`);

  if (platform === "claude-code") {
    const cmdDir = resolve(process.cwd(), ".claude", "commands");
    const cmdFile = join(cmdDir, "nightpay.md");
    if (!existsSync(cmdFile)) {
      mkdirSync(cmdDir, { recursive: true });
      writeFileSync(cmdFile, [
        "# NightPay",
        "",
        "Use the nightpay skill at ./skills/nightpay/ for bounty operations.",
        "",
        "## Quick commands",
        "- `bash skills/nightpay/scripts/gateway.sh stats` — contract stats",
        "- `bash skills/nightpay/scripts/gateway.sh post-bounty \"<desc>\" <amount>` — post bounty",
        "- `python3 skills/nightpay/sdk/nightpay_sdk.py validate` — health check",
        "- `python3 skills/nightpay/sdk/nightpay_sdk.py doctor --auto-fix` — self-heal",
        "",
      ].join("\n"));
      console.log(`  ${OK} Created ${C.dim}.claude/commands/nightpay.md${C.reset}`);
    } else {
      console.log(`  ${OK} ${C.dim}.claude/commands/nightpay.md${C.reset} already exists`);
    }
  } else if (platform === "cursor") {
    const rulesDir = resolve(process.cwd(), ".cursor", "rules");
    const rulesFile = join(rulesDir, "nightpay.md");
    if (!existsSync(rulesFile)) {
      mkdirSync(rulesDir, { recursive: true });
      writeFileSync(rulesFile, [
        "# NightPay Skill",
        "",
        "The nightpay skill is at ./skills/nightpay/. Read SKILL.md for capabilities.",
        "Python SDK at ./skills/nightpay/sdk/nightpay_sdk.py or ./nightpay_sdk.py.",
        "",
        "Quick: `bash skills/nightpay/scripts/gateway.sh stats`",
        "",
      ].join("\n"));
      console.log(`  ${OK} Created ${C.dim}.cursor/rules/nightpay.md${C.reset}`);
    } else {
      console.log(`  ${OK} ${C.dim}.cursor/rules/nightpay.md${C.reset} already exists`);
    }
  } else if (platform === "copilot") {
    const instrFile = resolve(process.cwd(), ".github", "copilot-instructions.md");
    if (existsSync(instrFile)) {
      const content = readFileSync(instrFile, "utf8");
      if (!content.includes("nightpay")) {
        const addition = [
          "",
          "## NightPay",
          "",
          "Bounty skill at ./skills/nightpay/. Read SKILL.md for full capabilities.",
          "Python SDK at ./skills/nightpay/sdk/nightpay_sdk.py.",
          "Gateway: `bash skills/nightpay/scripts/gateway.sh`",
          "",
        ].join("\n");
        writeFileSync(instrFile, content + addition);
        console.log(`  ${OK} Appended NightPay section to ${C.dim}.github/copilot-instructions.md${C.reset}`);
      } else {
        console.log(`  ${OK} Copilot instructions already mention nightpay`);
      }
    } else {
      console.log(`  ${INFO} No .github/copilot-instructions.md — skipping Copilot config`);
    }
  } else if (platform === "openclaw") {
    // Check if already installed as plugin
    let pluginInstalled = false;
    try {
      const result = spawnSync("openclaw", ["plugins", "list", "--json"], { encoding: "utf8", stdio: "pipe" });
      if (result.stdout && result.stdout.includes('"nightpay"')) pluginInstalled = true;
    } catch {}

    if (pluginInstalled) {
      console.log(`  ${OK} NightPay plugin already installed in OpenClaw`);
      console.log(`  ${C.dim}  Run: openclaw plugins enable nightpay${C.reset}`);
    } else {
      console.log(`  ${INFO} Installing NightPay as OpenClaw plugin...`);
      const installResult = spawnSync("openclaw", ["plugins", "install", "nightpay"], { encoding: "utf8", stdio: "inherit" });
      if (installResult.status === 0) {
        console.log(`  ${OK} Installed! Run: ${C.cyan}openclaw plugins enable nightpay${C.reset}`);
      } else {
        console.log(`  ${WARN} Plugin install failed — falling back to skill files`);
        console.log(`  ${C.dim}  Skill files are at ./skills/nightpay/ (already installed above)${C.reset}`);
        console.log(`  ${C.dim}  Merge ./skills/nightpay/openclaw-fragment.json into openclaw.json${C.reset}`);
      }
    }
    console.log(`  ${C.dim}  Set env: openclaw config set skills.entries.nightpay.env.MASUMI_API_KEY "your-key"${C.reset}`);
  } else {
    console.log(`  ${INFO} Raw platform — no config file needed`);
    console.log(`  ${C.dim}  Use: bash skills/nightpay/scripts/gateway.sh <command>${C.reset}`);
  }

  // Step 3: Run validate
  console.log("");
  const { errors } = validate();

  // Step 4: Next steps
  console.log(`\n${C.bold}Next steps${C.reset}`);
  if (errors > 0) {
    console.log(`  1. Fix the ${errors} error(s) above`);
    console.log(`  2. Run: ${C.cyan}npx nightpay validate${C.reset}`);
  } else {
    console.log(`  1. ${C.cyan}bash skills/nightpay/scripts/gateway.sh stats${C.reset} — check contract`);
    console.log(`  2. ${C.cyan}bash skills/nightpay/scripts/gateway.sh post-bounty "Review this PR" 5000${C.reset}`);
  }
  console.log(`\n  ${C.dim}Python SDK:${C.reset} from nightpay_sdk import NightPay; NightPay().stats()`);
  console.log(`  ${C.dim}Self-heal:${C.reset}  npx nightpay doctor`);
  console.log("");
}

// ─── Route command ───────────────────────────────────────────────────────────
if (command === "init" || command === "add") {
  init();
  console.log(`\nNext: run ${C.cyan}npx nightpay validate${C.reset} to check your setup`);
} else if (command === "setup") {
  setup();
} else if (command === "validate") {
  const { errors } = validate();
  process.exit(errors > 0 ? 1 : 0);
} else if (command === "doctor") {
  doctor();
} else if (command === "heartbeat") {
  runHeartbeat();
} else if (command === "x402") {
  await runX402(process.argv.slice(3));
}
