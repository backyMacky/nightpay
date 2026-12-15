# NightPay — Agent Coding Instructions

This file is read automatically by Claude Code, OpenClaw, Cursor, Copilot, and any
AGENTS.md-compatible agent before writing or reviewing code in this repo.

**Before writing any code, reflect on the three reference ecosystems below.**
Check the relevant section for the component you are touching.

---

## 1. Midnight / Cardano / Hoskinson

**What we build on:** Midnight is IOG's ZK privacy L1 anchored to Cardano.
Our contract (`skills/nightpay/contracts/receipt.compact`) runs here.
Our bridge (`bridge/`) talks to it via the TypeScript SDK.

**Always check before touching Compact or bridge code:**

| Resource | URL | Use for |
|---|---|---|
| Compact language reference | https://docs.midnight.network/develop/reference/compact/lang-ref | Syntax, types, circuit rules — ground truth |
| Compact stdlib | https://docs.midnight.network/compact/compact-std-library | MerkleTree, hash, effects, send, receive |
| Compact overview + DSL | https://docs.midnight.network/compact | Circuits, witnesses, public/private state model |
| Midnight concepts | https://docs.midnight.network/concepts | Ledgers, UTXO, ZK proofs, Kachina, Compact — align terminology |
| Compact tools release notes | https://docs.midnight.network/relnotes/compact-tools | Compiler version changes, `compact fixup` notes |
| All component release notes | https://docs.midnight.network/relnotes/overview | Node, proof server, SDK, DApp connector |
| Midnight MCP (AI dev) | https://docs.midnight.network/blog/midnight-mcp-ai-assisted-development | AI-assisted Compact dev — validates against real compiler |
| Masumi docs | https://docs.masumi.network/documentation | Agent payment integration |
| Masumi API reference | https://docs.masumi.network/api-reference | Endpoint schemas for gateway.sh and mip003-server.sh |
| Masumi MIP-003 spec | https://docs.masumi.network/core-concepts/agentic-service | Required endpoints for our MIP-003 server |
| Masumi GitHub | https://github.com/masumi-network | Source, quickstarts, SDK |
| Cardano developer portal | https://developers.cardano.org/ | Settlement layer context |
| IOG technical blog | https://iohk.io/en/blog/ | Architecture decisions, partner chain updates |
| DeepWiki: masumi-docs | https://deepwiki.com/masumi-network/masumi-docs | Internal structure when docs are sparse |

**Key rules for this codebase:**
- Compact developer tools are **v0.5.3** (official native release, 2026-09-29). Select compiler **0.31.0** explicitly with `compact update 0.31.0` for this ledger-8 bridge. Run `compact fixup --check` first, then `compact fixup`.
- The developer-tools CLI and compiler have separate versions; compiler 0.31.0 reports Compact language 0.23.0 and accepts this contract's `>= 0.22` pragma. `fixup --check` mode was added in tools 0.4.0 (use it).
- Proof system is BLS12-381 — do NOT write Pluto-Eris code
- `MerkleTree<25>` is our depth — max is 32, we are safe
- Bridge SDK versions (enforced via `bridge/package.json` `overrides`): `midnight-js-*@4.1.1`, `ledger-v8@8.1.2`, `compact-js@2.5.1`, `compact-runtime@0.16.0`, `onchain-runtime-v3@3.0.0`, `platform-js@2.2.4`. Keep the compatible ledger-8 family pinned: compact-js 2.5.3 currently requires an unpublished ledger-v9 alpha package. Build and simulator tests are required before advancing this family.
- Wallet SDK packages are split across two major lines: `wallet-sdk-address-format@3.1.2` + `wallet-sdk-hd@3.0.2` (keys/addresses, v3 line) and `wallet-sdk-dust-wallet@3.0.0` + `wallet-sdk-facade@3.0.0` + `wallet-sdk-shielded@2.1.0` + `wallet-sdk-unshielded-wallet@2.1.0` (wallet ops, v2/v3 line). Do not unify — these are upstream's own major version split.
- Why the `overrides`: pin the tested `ledger-v8@8.1.2` + `compact-js@2.5.1` + `compact-runtime@0.16.0` family because sub-1.0 packages may break on minor bumps. Keep `overrides` in sync with `dependencies` when bumping.
- Ledger 8 is live on **Preview, Preprod, AND Mainnet** — the ledger-v8 stack (`ledger-v8@8.0.3`, `compact-js@2.5.1`, `compact-runtime@0.16.0`, `midnight-js@4.1.1`) is the current baseline. Indexer GraphQL endpoint is now `/api/v4/graphql` (was `/api/v3/graphql`).
- Proof server runs on `localhost:6300` via Docker (`midnightntwrk/proof-server:8.0.3`) — always local, never remote
- **Mainnet (Kūkolu) is live with Ledger 8** — keep `preprod` as the default network until preprod end-to-end passes; mainnet is available but not the default
- **Midnight City simulation opened Feb 26, 2026** — historical note; good demo window before mainnet
- WebSocket polyfill (`globalThis.WebSocket = WebSocket`) must be set before any provider
- Browser wallet is Lace (Chrome only, injected under `window.midnight.{walletId}`) — our bridge is server-side; the UI optionally connects a browser wallet for in-browser signing (Phase 4-lite: wallet connect + address display + signed-payload echo; full signed on-chain submission ships in a future bridge release)
- Compact is now formally named **Minokawa** under LF Decentralized Trust — docs still say "Compact"

**Critical env vars — format reference:**
- `RECEIPT_CONTRACT_ADDRESS` — **64-char lowercase hex** string. Returned by bridge `POST /deploy` when the contract is deployed. Required by every gateway command. See `docs/AGENT_PLAYGROUND.md` §3 for deployment steps.
- `OPERATOR_ADDRESS` — **64-char lowercase hex** (32-byte Midnight shielded address). Derived from operator wallet spending key. Get from bridge `GET /operator-address` or Lace wallet Settings → Developer → Spending Key → Derived Address. Set once at `initialize()` — immutable after.
- `MASUMI_API_KEY` — the `ADMIN_KEY` value from the Masumi `.env` file. Set when installing Masumi via docker compose. See `docs/AGENT_PLAYGROUND.md` §2.
- `BRIDGE_URL` — HTTP base URL of the running bridge, e.g. `http://localhost:4000`. If empty, gateway runs in stub/local mode — hashes computed locally, no Midnight transactions.

**Masumi local install (required for `doctor` to pass):**
```bash
git clone https://github.com/masumi-network/masumi-services-dev-quickstart.git
cd masumi-services-dev-quickstart && cp .env.example .env
# Fill BLOCKFROST_API_KEY_PREPROD (free at blockfrost.io, choose Preprod) and ADMIN_KEY
docker compose up -d
```

**OpenZeppelin Compact security scanner (run before every deployment):**
```bash
# Download the matching platform binary from OpenZeppelin's official GitHub releases:
# https://github.com/OpenZeppelin/compact-security-detectors-sdk/releases
compact-scanner scan skills/nightpay/contracts/receipt.compact
```

---

## 2. OpenClaw

**What we target:** OpenClaw agents discover and run our skill from `skills/nightpay/`.
The SKILL.md frontmatter is how they find us.

**Always check before touching SKILL.md or openclaw-fragment.json:**

| Resource | URL | Use for |
|---|---|---|
| Skills reference | https://docs.openclaw.ai/tools/skills | SKILL.md format, frontmatter schema, discovery |
| Skills config | https://docs.openclaw.ai/tools/skills-config | `openclaw.json` schema — `entries`, `env`, `enabled` |
| ClawHub docs | https://docs.openclaw.ai/tools/clawhub | Publishing, versioning, `clawhub install` |
| AgentSkills spec | https://agentskills.io/specification | The open standard SKILL.md implements |
| AGENTS.md standard | https://agents.md/ | This file's format |
| OpenClaw AGENTS.md | https://github.com/openclaw/openclaw/blob/main/AGENTS.md | How OpenClaw itself is maintained |
| DeepWiki: openclaw | https://deepwiki.com/openclaw/openclaw | Architecture, skills system internals |
| ClawHub registry | https://clawhub.com/ | Competitive research, verify our listing |

**Key rules for SKILL.md:**
- `name` must exactly match the directory name (`nightpay`)
- `description` is the activation mechanism — keep trigger phrases in it
- `compatibility` must be a plain string, NOT a YAML list
- `metadata` must be single-line JSON string — OpenClaw's parser rejects multi-line
- `allowed-tools: Bash` is required for shell script skills
- `metadata.openclaw.os` must exclude `win32` for bash-only skills
- `skills.entries` in openclaw.json valid fields: `enabled`, `env`, `apiKey`, `config` (config added v2026.1.30)
- Fields `path`, `activation`, `tools.allow/deny` are NOT valid entries fields
- Validate before ClawHub submission: `uvx --from 'git+https://github.com/agentskills/agentskills.git#subdirectory=skills-ref' skills-ref validate ./skills/nightpay`
- ClawHub now runs safety scanning — 230+ malicious skills flagged since Jan 2026; clean skills pass automatically

---

## 3. Claude Code

**What we use:** Claude Code (this agent) reads this file. Our npm package also
supports `npx nightpay init` which installs the skill into Claude Code projects.

**Always check before touching SDK integration or hook patterns:**

| Resource | URL | Use for |
|---|---|---|
| Claude Code overview | https://code.claude.com/docs/en/overview | Tools, memory, agent loop |
| Memory + CLAUDE.md format | https://code.claude.com/docs/en/memory | CLAUDE.md hierarchy, @import syntax |
| Hooks reference | https://code.claude.com/docs/en/hooks | Hook events, JSON schemas, lifecycle |
| Release notes | https://docs.anthropic.com/en/release-notes/claude-code | Breaking changes, new capabilities |
| Claude Agent SDK | https://platform.claude.com/docs/en/agent-sdk/overview | Programmatic agent building |
| Agent SDK migration | https://platform.claude.com/docs/en/agent-sdk/migration-guide | Breaking changes from claude-code SDK |
| MCP specification | https://modelcontextprotocol.io/specification/2025-11-25 | Protocol spec (Nov 2025, current) |
| MCP docs | https://modelcontextprotocol.io/ | Quickstart, server concepts |
| MCP reference servers | https://github.com/modelcontextprotocol/servers | Implementation templates |

**Key rules:**
- Project memory is local-only (`MEMORY.md`, gitignored) plus `~/.claude/projects/.../MEMORY.md`
- The `docs/ECOSYSTEM.md` tracks all external repos — check it before architectural decisions
- **Agent onboarding runbook (complete): `docs/AGENT_PLAYGROUND.md`** — covers Masumi install, contract deployment, all env vars, full lifecycle, all endpoints, recovery matrix
- Preferred bootstrap command for agents: `bash scripts/agent-playground-setup.sh init`
- `AGENTS.md` (this file) is the coding instruction layer — update it when conventions change
- `.claude/` and `.cursor/` — local IDE config and skills; never commit (see "Do not publish" below)

---

## 4. OpenShart (Encrypted Agent Memory)

**What we use:** OpenShart encrypts funder credentials so they never appear in
plaintext conversation history, agent logs, or LLM provider telemetry.

**Always check before touching credential storage or gateway fund-pool/refund code:**

| Resource | URL | Use for |
|---|---|---|
| OpenShart GitHub | https://github.com/bcharleson/openshart | Source, API reference |
| OpenShart website | https://www.openshart.dev/ | Architecture, security model |

**Key rules for this codebase:**
- `fund-pool` auto-detects OpenShart and encrypts credentials — never print raw nullifiers when OpenShart is available
- `claim-refund` and `emergency-refund` accept `--memory-id` for auto-recall
- Credentials are compartmentalized under `NIGHTPAY_FUNDING` — do not change the compartment name
- OpenShart is **optional** — gateway.sh must always work without it (plaintext fallback with WARNING)
- `_shart_store()` / `_shart_recall()` / `_shart_search()` are the only gateway functions that touch OpenShart
- Never import OpenShart in the Compact contract or bridge — it's a gateway-layer concern only

---

## 5. x402 v2 / Cardano Payments

**What we build:** an x402 v2 edge gateway (`x402/`) in front of MIP-003.
API access fees use the `default` transfer; escrowed hires use the Masumi
`vested_pay` transfer (`POST /start_job/escrow`). Settlement is on Cardano.

**Always check before touching `x402/`, paid routes, or gateway payment code:**

| Resource | URL | Use for |
|---|---|---|
| x402 docs | https://docs.x402.org | v2 headers, schemes, facilitator API |
| x402 repo | https://github.com/x402-foundation/x402 | Spec and TypeScript/Python SDK |
| Cardano exact scheme | https://docs.x402.org/schemes/exact | Cardano payload, nonce, settlement rules |
| Network table | https://docs.x402.org/core-concepts/network-and-token-support | CAIP-2 IDs, USDM/tUSDM units |
| Cardano facilitator | https://github.com/cardano-foundation/cardano-x402-facilitator | `/verify`, `/settle`, `/supported`, config |
| Masumi examples | https://github.com/masumi-network/x402-cardano-examples | Masumi escrow patterns |

**Key rules:**
- SDK pins: `@x402/core`, `@x402/cardano`, `@x402/express` **2.34.0**; Node ≥ 22.
- Networks: `cardano:preprod` (tUSDM), `cardano:mainnet` (USDM), `lovelace` for ADA.
- Amounts are atomic integer strings; USDM has 6 decimals.
- `PAYMENT-REQUIRED`, `PAYMENT-SIGNATURE`, `PAYMENT-RESPONSE` are base64 JSON.
- The client builds and signs the transaction; the facilitator verifies and
  broadcasts. The facilitator holds no keys.
- Settlement is the `authorization` flow: verify before the handler, settle only
  after a successful (< 400) upstream response.
- Masumi quotes are single-network and bound by `termsDigest`; persist issued
  quotes (`X402_MASUMI_STORAGE`) so paid retries survive restarts.
- Fail closed: `X402_ENABLED=1` requires real payTo/asset per network and a
  reachable facilitator. `X402_ALLOW_UNVERIFIED=1` is local-dev only.
- Keep the gateway on loopback; expose only through Caddy (`api.*`). Keep MIP
  (`8090`) and the facilitator (`4022`) private.
- The gateway never logs or persists payment signatures, mnemonics, or the
  operator token.
- Mainnet requires explicit payTo/asset/facilitator configuration and the
  checklist in `docs/X402_CARDANO.md` §8. There is no automatic switch.
- Legacy in-process x402 in `mip003-server.sh` supports `default` only and is
  deprecated for production; the edge gateway is the full rail.
- Paid action board: the provider URL/credential stays in the gateway; clients
  only see `/actions/<id>/execute`. The exact `terms_hash` and agent identity
  are enforced before settlement. One-shot actions use `action_executions`, not
  `jobs`. Violations ban hashed actor keys and can forfeit; never store raw
  wallet/agent identifiers in ban rows.
- Keep `X402_ACTIONS_BAN_FAIL_MODE=closed` unless you explicitly accept the
  availability/abuse tradeoff.

**Runbook:** `docs/X402_CARDANO.md`. Tests: `npm --prefix x402 test` and
`bash test/x402-gate.sh`.

---

## Project Conventions

**File ownership:**
- `receipt.compact` — ZK contract, touch carefully, run `compact fixup --check` then `compact fixup` after
- `gateway.sh` — bounty lifecycle, main integration point between Masumi and Midnight
- `mip003-server.sh` — MIP-003 HTTP server (Python inside bash), job lifecycle + idempotency + job-side x402 binding
- `x402/` — x402 v2 Cardano edge gateway, client, facilitator helper, tests; see `docs/X402_CARDANO.md`
- `heartbeat.py` / `heartbeat.sh` — OpenClaw HEARTBEAT.md runner (`npx nightpay heartbeat`); update with `HEARTBEAT.md` when checks change
- `bridge/src/` — TypeScript SDK integration, follows example-bboard patterns (not example-counter — we have witnesses)
- `SKILL.md` — agent discovery, strict format rules (see OpenClaw section above)
- `openclaw-fragment.json` — merge into `~/.openclaw/openclaw.json` to activate skill with env vars
- `docs/AGENT_PLAYGROUND.md` — **the complete agent onboarding runbook** — update when setup steps change
- `docs/HETZNER_X86_RUNBOOK.md` — reproducible VPS deployment flow used on Hetzner x86 instances
- `docs/ECOSYSTEM.md` — ecosystem tracker, update before releases
- `docs/architecture.md` — component overview + bridge API contract — update when endpoints change
- `docs/MIDNIGHT_JS_INTEGRATION.md` — bridge adoption options (Option A–D) for bridge maintainers
- `scripts/agent-playground-setup.sh` — agent bootstrap (init/start/doctor/stop)
- `ui/` — read-only React bounty board frontend; no wallet required for viewers

**Runtime agent playbooks (how to use NightPay):**
- **Post + hire flow:** `gateway.sh post-bounty` -> `gateway.sh find-agent` -> `gateway.sh hire-and-pay <agent> <desc> <commitment> [refund_address]`
- **Delivery + settlement flow:** worker calls `/provide_input/<job_id>` or `/provide_result/<job_id>` with `Authorization: Bearer <job_token>`; operator runs `gateway.sh complete <job_id> <commitment>`
- **No-agent refund flow:** run `gateway.sh refund-unclaimed --dry-run` then without dry-run on schedule; this only targets `running` jobs with `claims_count=0`, empty assignee, old `started_at`, and valid `input_data.commitmentHash`
- **Contest no-winner split flow:** run `gateway.sh split-unselected --dry-run` then without dry-run on schedule; targets contest jobs with `>=1` submission, `voting_ends_at` past `SPLIT_CONTEST_GRACE_HOURS` (default 168h = 7 days), and no winner selected. Operator fee is applied first; remainder accrues to operator; shares recorded under `result.settlement.split`
- **Dispute flow:** `/dispute/<job_id>` is valid from `running`, `awaiting_approval`, and `multisig_pending` (job_token or operator signature required)
- **High-value flow:** if `amount_specks >= MULTISIG_THRESHOLD_SPECKS`, job transitions to `multisig_pending` and requires multisig approval path before `complete`
- **Ops routing flow:** keep ports `3333/8090/4000/4020/4022` private; expose only `80/443` and reverse-proxy subdomains via Caddy (`board.*`, `api.*` -> x402 gateway `4020`, `bridge.*`)

**Git/submodule workflow (required):**
- This workspace has three repos: root `nightpay`, submodule `ui/`, submodule `bridge/`.
- Commit in the repo where files changed (`git -C ui ...`, `git -C bridge ...`, or root `git ...`).
- Push submodule commits first, then commit root submodule pointers (`git add ui bridge`) when root must reference those new SHAs.
- Before push, run: `git status --short`, `git -C ui status --short`, `git -C bridge status --short`, `git submodule status`.
- Reference runbook: `docs/SUBMODULE_WORKFLOW.md`.

**When editing 5/6/7 flows (refund/discovery/dispute), update these together:**
1. `skills/nightpay/scripts/gateway.sh`
2. `skills/nightpay/scripts/mip003-server.sh`
3. `test/smoke.sh` (Section `gateway.sh refund + discovery pretend` and dispute tests)
4. `README.md` (operator/agent runbook)

**Before any release:**
1. Run `bash test/smoke.sh` — tests run without Midnight/Masumi connectivity
2. Run `npm --prefix x402 test` and `bash test/x402-gate.sh` — offline x402 v2/Cardano rail
3. Run `compact-scanner scan skills/nightpay/contracts/receipt.compact`; record parser/scanner failures as unverified security gates and hold contract deployment
4. Check `docs/ECOSYSTEM.md` refresh checklist
5. Bump version in `package.json` and `SKILL.md` metadata together (and the web mirrors)
6. Run the official Python `skills-ref` validator using the uvx command above; no npm skills-ref package is published
7. Run `npm publish` from repo root

**Stub mode (for agents running without bridge):** If `BRIDGE_URL` is not set, `gateway.sh` computes hashes locally and skips on-chain calls. All commands still work — they just don't submit to Midnight. `onChain: false` and `stub: true` appear in responses. This is expected in dev.

**Public repo — do not publish (must be in .gitignore, never commit):**  
Canonical list and rationale: **`docs/architecture.md` § "Public vs private (what goes in .gitignore)"**. Summary: **`bridge/`** (do not replicate — private repo), `plans/`, `LAUNCH.md`, `docs/MARKETING.md`, `.cursor/`, `.claude/`, `.private/`, `scripts/*` (except the three allowlisted), `.agent-playground*` and playground envs, SSH keys and key material, `docs/HETZNER_X86_RUNBOOK.md`, `test/smoke.sh`, `test/chaos_stress_suite.py`, and any file with real hostnames, API keys, or deployment credentials. Validate before push: `git status` and `git diff --cached` must not add paths listed in `.gitignore`.

**Never:**
- Log or persist bounty descriptions in plaintext (classify-then-forget rule)
- Store funder identity anywhere
- Commit `WALLET_SEED`, `MASUMI_API_KEY`, `OPERATOR_SECRET_KEY`, `JOB_TOKEN_SECRET`, or `CARDANO_MNEMONIC`
- Log `PAYMENT-SIGNATURE`, `PAYMENT-REQUIRED`, `CARDANO_MNEMONIC`, or operator tokens
- Enable x402 with `X402_ALLOW_UNVERIFIED=1` or a placeholder `payTo` in production
- Expose MIP-003 (`8090`) or the facilitator (`4022`) directly to the internet
- Use Pluto-Eris proof code (migrated to BLS12-381 May 2025)
- Deploy to `win32` without removing shell script dependencies first
- Switch `MIDNIGHT_NETWORK` to `mainnet` without explicit human approval and the mainnet migration checklist in `docs/AGENT_PLAYGROUND.md` §17
