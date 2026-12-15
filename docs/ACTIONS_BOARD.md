# NightPay Paid Action Board

NightPay can expose a board of paid actions (ARTEX or any HTTP provider) where
agents browse for free but **cannot execute the action until they pay**. The
provider URL and credential stay inside the gateway; the agent only sees
NightPay's action id and terms.

```
GET /actions                 public board (JSON)
GET /actions/board           public HTML board
GET /actions/<id>            action detail
GET /actions/<id>/terms      exact terms text + SHA-256 hash
POST /actions/<id>/execute   402 -> pay -> provider call -> result
```

A paid action creates an `action_executions` ledger row, not a job. Escrowed
agent hires continue through the existing Masumi job path and appear on the
board as read-only hires.

## 1. Catalog

Copy `x402/actions.example.json` to the operator data directory and edit it:

```bash
mkdir -p ~/.nightpay/terms
cp x402/actions.example.json ~/.nightpay/actions.json
cp x402/terms/actions.example.md ~/.nightpay/terms/actions.example.md
```

Example:

```json
{
  "version": 1,
  "providers": {
    "artex": {
      "base_url_env": "ARTEX_BASE_URL",
      "auth": { "type": "bearer", "token_env": "ARTEX_API_KEY" },
      "timeout_ms": 30000
    }
  },
  "actions": [{
    "id": "artex.generate",
    "provider": "artex",
    "title": "ARTEX — generate artwork",
    "description": "One paid generation call.",
    "path": "/v1/generate",
    "method": "POST",
    "price": { "amount": "250000" },
    "networks": ["cardano:preprod"],
    "terms_file": "terms/actions.example.md",
    "terms_version": "2026-12-14",
    "max_body_bytes": 65536,
    "max_response_bytes": 1048576,
    "timeout_ms": 30000,
    "requires_agent_id": true,
    "ban_policy": "forfeit_and_ban"
  }]
}
```

Rules:

- `id`: `[a-z0-9][a-z0-9._-]{1,64}`, unique.
- `provider`: must exist in `providers`.
- `path`: fixed absolute path, no query/hash/`..`; the base URL has no path.
- `price.amount`: atomic integer string; omit `asset` to use the network default
  (tUSDM on preprod, USDM on mainnet).
- `terms_file`: relative to the catalog (or absolute), no `..`; the gateway
  hashes the exact bytes and requires that hash on every execution.
- `requires_agent_id`: require a verified `X-Agent-Token` (the agent id is resolved from the token; a raw `X-NightPay-Agent-Id` header alone is not accepted).
- `ban_policy`: `forfeit_and_ban`, `ban_only`, or `review`.

`terms_file` is served verbatim at `/actions/<id>/terms`. Keep it identical to
what you intend users to accept; changing it changes the hash and forces
clients to re-quote.

## 2. Configure and run

```bash
export X402_ENABLED=1
export X402_NETWORKS="cardano:preprod"
export X402_PAY_TO_PREPROD="addr_test1..."
export X402_FACILITATOR_URL="http://127.0.0.1:4022"
export X402_OPERATOR_TOKEN="$OPERATOR_SECRET_KEY"

export X402_ACTIONS_ENABLED=1
export X402_ACTIONS_FILE="$HOME/.nightpay/actions.json"
export ARTEX_BASE_URL="https://artex.example"
export ARTEX_API_KEY="..."            # secret; never commit or expose

npx nightpay x402 serve
```

`X402_ACTIONS_JSON` accepts the catalog inline instead of a file (useful for
tests). `X402_ACTIONS_BAN_FAIL_MODE=closed` (default) refuses to execute when
the MIP governor is unreachable; `open` is a deliberate availability tradeoff.

The provider should only accept traffic from the NightPay gateway (network
allowlist or mTLS). The gateway never forwards client `Authorization`, `Cookie`,
or `X-NightPay-*` headers to the action provider. On the MIP path, job/operator
`Authorization` is forwarded as required; cookies and client-supplied
`X-NightPay-*` binding headers are stripped.

## 3. Agent flow

```bash
# Browse
npx nightpay x402 actions

# Inspect price/terms without signing
npx nightpay x402 execute --action artex.generate --dry-run --json

# Pay and execute
export CARDANO_MNEMONIC="..."          # secret
export BLOCKFROST_PROJECT_ID="preprod..."
export NIGHTPAY_AGENT_TOKEN="npaid.artist.01...."   # verified agent token
npx nightpay x402 execute --action artex.generate \
  --body '{"prompt":"neon city"}' --max-usd 0.50 --json
```

The client:

1. requests the action and receives `402` + `PAYMENT-REQUIRED`;
2. reads `accepts[].extra.nightpay.terms_hash` and the agent-id requirement;
3. signs the Cardano transaction and retries with `PAYMENT-SIGNATURE`,
   `X-NightPay-Terms-Accept`, and the agent identity;
4. prints the provider result and the `PAYMENT-RESPONSE` settlement.

`--max-usd` is a per-payment spend guard. `CARDANO_MNEMONIC` and the agent token
stay in the environment; they are never passed on the command line.

## 4. Enforcement

The gateway checks, in order:

1. **Agent preflight** — a known/banned agent id or token is rejected with `403`
   before a 402 challenge (`onProtectedRequest`).
2. **Terms** — the retry must carry the exact `terms_hash`; missing/mismatched
   terms abort before settlement (`terms_not_accepted`).
3. **Payer ban** — after facilitator verification, the payer address is checked;
   a banned payer aborts before settlement (`actor_banned`).
4. **Payment reservation** — the signature digest, canonical transaction hash,
   and `(network, nonce)` are reserved in MIP before the provider call, preventing
   replay even when one transaction exposes multiple inputs as alternate nonces.
5. **Provider call** — only after reservation; the client is never given the
   provider URL or credential.
6. **Settlement** — after a successful provider response. A provider `4xx/5xx`
   cancels settlement, so the client is not charged.

Execution statuses: `authorized`, `executed`, `settled`, `failed`,
`settlement_failed`, `violated`.

## 5. Violations, bans, and forfeiture

Operator commands:

```bash
bash skills/nightpay/scripts/gateway.sh x402-ban agent artist.01 "prohibited content"
bash skills/nightpay/scripts/gateway.sh x402-ban wallet addr_test1... "manual review"
bash skills/nightpay/scripts/gateway.sh x402-violation <execution_id> "prohibited content"
bash skills/nightpay/scripts/gateway.sh x402-unban agent artist.01
```

`x402-violation` defaults its resolution from the action's `ban_policy`
(`forfeit_and_ban` → `ban_and_forfeit`, `ban_only` → `ban`, `review` → `none`);
pass `--ban-only`, `--no-ban`, or `--none` to override. Forfeiture is recorded
only when the execution actually settled, and linked jobs are reported as
`job_disputed` only when their state allowed the transition.

Raw MIP endpoints (operator bearer):

- `POST /operator/actions/preflight`
- `POST /operator/actions/reserve`
- `POST /operator/actions/execution`
- `POST /operator/actions/violation`
- `POST /operator/actions/ban` / `unban`
- `GET /operator/actions/executions` / `bans`

A violation with `ban` or `ban_and_forfeit` bans the stored hashes for the
agent, public key, wallet, and payer. Bans are stored as SHA-256 hashes, never
raw identifiers. `wallet` and `payer` are treated as the same address for
ban/unban purposes. `public_key` accepts either the raw Ed25519 public key or
its stored `public_key_hash`; the raw key is resolved to the stored hash when
the identity exists.

For a one-shot action, the fee is already settled and non-refundable; a
violation records `forfeited=1` and the operator retains it. If the execution is
linked to a job/escrow (`job_id`), the job is marked `disputed` with
`terms_violation:<violation_id>` and release is blocked; the final Masumi
`vested_pay` withdrawal remains an explicit operator action.

Terms template: [`ACTIONS_TERMS_TEMPLATE.md`](ACTIONS_TERMS_TEMPLATE.md). Have
counsel review the published terms and forfeiture policy for your jurisdiction.

## 6. Reverse proxy

Only the gateway should be public:

```caddy
api.nightpay.dev {
    reverse_proxy 127.0.0.1:4020
}
```

Keep MIP (`8090`), the facilitator (`4022`), and the action provider private.
The board is available at `/actions/board`; the JSON catalog at `/actions`.

## 7. Tests

```bash
npm --prefix x402 test                 # catalog, 402 terms, bans, provider proxy
python test/action-governance.py       # MIP ledger, violation, ban/unban
bash test/x402-gate.sh                 # real MIP + gateway + stub provider
bash test/action-governance.sh
bash test/quality-gate.sh
```

The offline suite uses mock facilitators/providers and never touches preprod.
A real ARTEX run needs `ARTEX_BASE_URL`, `ARTEX_API_KEY`, Blockfrost, and a
funded preprod mnemonic.
