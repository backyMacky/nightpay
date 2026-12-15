# x402 v2 on Cardano — operator runbook

NightPay exposes paid MIP-003 routes over [x402 v2](https://docs.x402.org):
an unpaid request receives `402 Payment Required` with a base64
`PAYMENT-REQUIRED` header, the client retries with a signed Cardano
transaction in `PAYMENT-SIGNATURE`, and the gateway returns `PAYMENT-RESPONSE`
with the settlement transaction.

```
agent/client ──402 / PAYMENT-SIGNATURE──▶ x402 gateway :4020 ──▶ MIP-003 :8090
                                             │
                                             └─▶ facilitator :4022 ──▶ Cardano L1
```

Two rails are supported:

| Transfer method | Used for | Settlement |
|---|---|---|
| `default` | API access fee on `/start_job`, `/management/chat` | Direct payment to the operator `payTo` |
| `masumi` | `POST /start_job/escrow` | `vested_pay` escrow, released/refunded through Masumi |

The edge gateway (`x402/`) is the recommended production rail. The legacy
in-process mode in `mip003-server.sh` remains for standalone deployments but
supports only `default` transfers and should not be exposed directly.

## 1. Prerequisites

- Node.js 22+ (the SDK is tested on Node 24/25).
- A Cardano payout address (`payTo`) on each network you enable.
- Blockfrost (or Koios) project for the facilitator.
- Docker for the Cardano Foundation facilitator, or Java 21 + PostgreSQL.
- Optional: a seller mnemonic and Masumi deployment for escrow.

### Networks and assets

| Network (CAIP-2) | Default asset | Unit |
|---|---|---|
| `cardano:preprod` | tUSDM | `e675b46e4d2242c991a8932a99db3044e80515ae14b4c4ccf6b3f4c9.0014df10745553444d` |
| `cardano:mainnet` | USDM | `c48cbb3d5e57ed56e276bc45f99ab39abe94e6cd7ac39fb402da47ad.0014df105553444d` |
| any | ADA | `lovelace` |

Amounts are atomic integer strings (USDM has 6 decimals, so `10000` =
0.01 USDM). Preview has no canonical USDM asset; set `X402_ASSET_PREVIEW`
explicitly if you use it.

## 2. Run the facilitator

Production: use the Cardano Foundation facilitator.

```bash
git clone https://github.com/cardano-foundation/cardano-x402-facilitator.git
cd cardano-x402-facilitator/deploy
test -e .env || cp .env.example .env
# Set BLOCKFROST_PROJECT_ID (and CARDANO_NETWORK=preprod for preprod)
docker compose --profile light up -d --build
curl -s localhost:4022/supported | jq
```

The facilitator exposes `/verify`, `/settle`, `/supported`, and `/health` on
`127.0.0.1:4022`. It never holds keys or signs: the client builds and signs the
transaction, the facilitator verifies and broadcasts it. It has no built-in
auth or rate limiting, so keep it on loopback (or protect it at your ingress).

For local development only:

```bash
export BLOCKFROST_PROJECT_ID="preprod..."
export FACILITATOR_NETWORKS="cardano:preprod"
node x402/src/facilitator.mjs
```

## 3. Configure the gateway

```bash
npm install                 # root install includes the x402 SDKs
# optional: npm --prefix x402 install   (standalone gateway dev)

export X402_ENABLED=1
export X402_NETWORKS="cardano:preprod,cardano:mainnet"
export X402_PAY_TO_PREPROD="addr_test1..."
export X402_PAY_TO_MAINNET="addr1..."
export X402_FACILITATOR_URL="http://127.0.0.1:4022"
export X402_OPERATOR_TOKEN="$OPERATOR_SECRET_KEY"   # must match MIP's OPERATOR_SECRET_KEY

npx nightpay x402 serve
```

`X402_OPERATOR_TOKEN` is required whenever `X402_ENABLED=1`: the gateway uses
it for signed MIP job bindings (`X-NightPay-X402-Binding-Sig`), payment-claim
reservations, and action governance.

Defaults:

| Route | Amount | Transfer | Networks |
|---|---|---|---|
| `POST /start_job` | `10000` (0.01 USDM) | `default` | every configured network |
| `POST /management/chat` | `1000` (0.001 USDM) | `default` | every configured network |
| `POST /start_job/escrow` | `1000000` (1 USDM) | `masumi` | one network |

Override pricing with `X402_ROUTE_START_JOB_AMOUNT`,
`X402_ROUTE_CHAT_AMOUNT`, or a JSON route table:

```bash
export X402_ROUTES_JSON='{
  "POST /start_job": {"amount": "20000", "networks": ["cardano:preprod"]},
  "POST /briefs/generate": {"amount": "5000", "description": "Brief generation"}
}'
```

The gateway refuses to start if a selected network has no payTo/asset, the
facilitator is unreachable or does not advertise `exact` on that network, or
Masumi is enabled without a mnemonic.

### Health and capabilities

```bash
curl -s http://127.0.0.1:4020/x402/health | jq
curl -s http://127.0.0.1:4020/x402/supported | jq
curl -s http://127.0.0.1:4020/x402/config | jq
```

`/x402/config` is sanitized: it never includes the mnemonic, operator token, or
facilitator API key.

## 4. Masumi escrow

`POST /start_job/escrow` issues a Masumi `vested_pay` quote:

```bash
export X402_MASUMI_ENABLED=1
export X402_MASUMI_NETWORK="cardano:preprod"
export X402_MASUMI_AMOUNT="1000000"
export CARDANO_MNEMONIC="..."          # secret; never commit
```

The gateway derives the escrow address from the Masumi deployment, signs fresh
terms per 402, and persists each issued quote under its `termsDigest`. The paid
retry must present that exact quote. The escrow route offers a single Cardano
network at a time, because one quote binds one network/asset/amount.

After settlement the gateway binds the terms digest, blockchain identifier and
transaction to the MIP job. Release, refund and dispute happen through Masumi's
`vested_pay` lifecycle, not x402. Set `X402_MASUMI_STORAGE` to a durable path
for the quote store; multi-instance gateways need a shared conditional-write
backend (Postgres/Redis) implementing the same interface.

## 4b. Paid action board (ARTEX and other providers)

For external actions, enable the action catalog:

```bash
cp x402/actions.example.json ~/.nightpay/actions.json
export X402_ACTIONS_ENABLED=1
export X402_ACTIONS_FILE="$HOME/.nightpay/actions.json"
export ARTEX_BASE_URL="https://artex.example"
export ARTEX_API_KEY="..."
```

The board is public at `/actions/board` (HTML) and `/actions` (JSON). Execution
at `POST /actions/<id>/execute` requires payment, the exact terms hash, and an
agent identity; the gateway calls the fixed provider with the server-held key.
See [ACTIONS_BOARD.md](ACTIONS_BOARD.md) for the catalog schema, ban/violation
flow, and [ACTIONS_TERMS_TEMPLATE.md](ACTIONS_TERMS_TEMPLATE.md) for terms.

## 5. Agent client

```bash
export CARDANO_MNEMONIC="..."          # secret
export BLOCKFROST_PROJECT_ID="preprod..."

# Inspect the challenge without signing
npx nightpay x402 quote --url http://127.0.0.1:4020/start_job --method POST

# Pay and retry
npx nightpay x402 pay --url http://127.0.0.1:4020/start_job \
  --body '{"input_data":{"description":"review","amount_specks":1000}}' \
  --max-usd 0.10 --json
```

`--max-usd` is a per-payment spend guard for default assets. A non-default
asset requires `--allow-any-asset`. Masumi escrow needs the same request body
the gateway committed to; the client passes it as `masumiRequestContent`.
`gateway.sh` can auto-pay a 402 when `X402_AUTO_PAY=1`:

```bash
X402_AUTO_PAY=1 X402_MAX_USD=0.10 \
  bash skills/nightpay/scripts/gateway.sh start-job "review" 1000
```

## 6. Reverse proxy

Expose only the gateway; keep MIP-003 and the facilitator private.

```caddy
api.nightpay.dev {
    reverse_proxy 127.0.0.1:4020
}
```

Large `PAYMENT-SIGNATURE` headers need a generous header limit. The gateway
starts Node with `maxHeaderSize` from `X402_MAX_HEADER_BYTES` (default 128 KiB);
Caddy's default is sufficient. Do not add a body/header cap below 64 KiB.

## 7. Legacy in-process mode

`mip003-server.sh` can enforce x402 itself for standalone deployments:

```bash
X402_ENABLED=1 \
X402_VERIFY_MODE=facilitator \
X402_FACILITATOR_URL=http://127.0.0.1:4022 \
X402_ACCEPT_PAY_TO="$PAY_TO" \
X402_ACCEPT_NETWORKS=cardano:preprod \
bash skills/nightpay/scripts/mip003-server.sh 8090
```

- `X402_ALLOW_UNVERIFIED=1` with `X402_VERIFY_MODE=none` is a local smoke-test
  escape hatch; never use it in production.
- Payments are reserved in `x402_receipts` by signature digest and
  `(network, nonce)`; a reused signature returns `duplicate_settlement`.
- Only `default` transfers are supported in-process. Use the edge gateway for
  multi-network and Masumi escrow.

## 8. Mainnet checklist

1. Mainnet `payTo` and USDM asset configured; facilitator `/supported` lists
   `cardano:mainnet`.
2. Blockfrost mainnet project ID and fresh chain tip (`/health` ready).
3. Run a small real payment, confirm `PAYMENT-RESPONSE.extra.confirmations >= 1`
   and the transaction on a Cardano explorer.
4. Confirm the job shows `x402.status=settled` with the correct tx id.
5. Legal/ops sign-off and monitoring/alerting on `/x402/health`, facilitator
   readiness, and settlement failures.
6. Only then switch public traffic. There is no automatic mainnet switch.

## 9. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Gateway exits: `requires X402_VERIFY_MODE=facilitator` | Missing facilitator URL | Set `X402_FACILITATOR_URL`; dev-only `X402_ALLOW_UNVERIFIED=1` |
| 500 `did not advertise an l1Confirmations range` | Facilitator `/supported` lacks the capability block | Upgrade/configure the facilitator |
| 402 `payment_requirements_mismatch` | Client paid a stale/different quote | Re-quote and pay the new challenge |
| 402 `duplicate_settlement` | Signature/nonce/tx already used | Use a fresh payment |
| `settlement_pending` | Facilitator has not reached confirmation depth | Retry the same payload; check facilitator `/health` |
| Job exists but `x402.status=authorized` | Settlement/bind did not complete | Check gateway log and `/x402/health`; reconcile with the facilitator |
| `x402/health` 503 | Facilitator unreachable or unsupported network | Start the facilitator; check `NETWORKS_FILE` |
| 413 / bad header | Payment signature larger than the header cap | Raise `X402_MAX_HEADER_BYTES` and the proxy limit |

## 10. Tests

```bash
npm install
npm --prefix x402 test
bash test/x402-gate.sh
bash test/quality-gate.sh
```

The offline suite uses a mock facilitator and never touches preprod. A real
preprod payment requires Blockfrost, a funded mnemonic, and the facilitator.
