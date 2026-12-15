# NightPay x402 v2 — Cardano edge gateway

This package puts an [x402 v2](https://docs.x402.org) paywall in front of MIP-003
and settles in Cardano assets. It is the recommended x402 rail:

```
agent/client ──402/PAYMENT-SIGNATURE──▶ x402 gateway :4020 ──▶ MIP-003 :8090
                                             │
                                             └─▶ facilitator :4022 ──▶ Cardano L1
```

The gateway verifies and settles through the official SDKs
(`@x402/core`, `@x402/cardano`, `@x402/express`), then proxies the request to
MIP-003 with non-secret binding headers. MIP-003 stores the x402 status,
network, asset, amount, transaction and Masumi `termsDigest` against the job.

## Install

```bash
npm install                 # root CLI dependencies (includes the x402 SDKs)
npm --prefix x402 install   # optional: standalone gateway/client development
```

`npm install` at the repo root is sufficient for `npx nightpay x402 ...`; the
nested install only matters if you run the gateway without the root package.

## Run

```bash
export X402_ENABLED=1
export X402_NETWORKS="cardano:preprod"
export X402_PAY_TO_PREPROD="addr_test1..."
export X402_FACILITATOR_URL="http://127.0.0.1:4022"
export X402_OPERATOR_TOKEN="$OPERATOR_SECRET_KEY"

npx nightpay x402 serve
# or: node x402/src/start.mjs
```

The gateway binds `127.0.0.1:4020` by default. Point Caddy/nginx at it and keep
MIP-003 (`8090`) private.

## Routes

| Route | Transfer | Notes |
|---|---|---|
| `POST /start_job` | `default` | API access fee; accepts every configured Cardano network |
| `POST /management/chat` | `default` | API access fee |
| `POST /start_job/escrow` | `masumi` | Masumi `vested_pay` escrow; one Cardano network per route |

The escrow route is rewritten to `/start_job` upstream and marked with
`X-NightPay-X402-Transfer-Method: masumi` plus the `termsDigest`.

## Paid action board

`x402/actions.example.json` defines external actions (ARTEX is the sample
provider). Copy it and `x402/terms/actions.example.md` into `~/.nightpay/`, set
the provider env, then:

```bash
export X402_ACTIONS_ENABLED=1
export X402_ACTIONS_FILE="$HOME/.nightpay/actions.json"
export ARTEX_BASE_URL="https://artex.example"
export ARTEX_API_KEY="..."

npx nightpay x402 serve
npx nightpay x402 actions
export NIGHTPAY_AGENT_TOKEN="npaid.artist.01...."
npx nightpay x402 execute --action artex.generate --body '{"prompt":"neon city"}'
```

Identity-gated actions require a verified `X-Agent-Token`; the agent id is
resolved from the token rather than trusted from a raw header.

- `GET /actions`, `/actions/board`, `/actions/<id>`, `/actions/<id>/terms` are
  public.
- `POST /actions/<id>/execute` is x402-gated, requires the exact terms hash and
  an agent identity, and proxies to the fixed provider with server-held auth.
- The payment signature is reserved in MIP before the provider call; replay is
  rejected.
- Provider `4xx/5xx` cancels settlement, so the client is not charged.
- Operator violations can ban agent/public-key/wallet/payer hashes and mark the
  execution forfeited.
- Keep the provider URL/key out of the client and public config.

Full runbook: [`docs/ACTIONS_BOARD.md`](../docs/ACTIONS_BOARD.md).

## Environment

| Variable | Default | Purpose |
|---|---|---|
| `X402_ENABLED` | `0` | Must be `1` to start the gateway |
| `X402_PORT` / `X402_BIND_HOST` | `4020` / `127.0.0.1` | Listen address |
| `X402_UPSTREAM_URL` | `http://127.0.0.1:8090` | MIP-003 upstream |
| `X402_NETWORKS` | `cardano:preprod,cardano:mainnet` | Networks offered for API fees |
| `X402_PAY_TO_PREPROD` / `_MAINNET` | — | Operator payout addresses (required per network) |
| `X402_ASSET_PREPROD` / `_MAINNET` | tUSDM / USDM | Override the asset unit only if needed |
| `X402_ROUTE_START_JOB_AMOUNT` | `10000` | Atomic units per `/start_job` (0.01 USDM) |
| `X402_ROUTE_CHAT_AMOUNT` | `1000` | Atomic units per `/management/chat` |
| `X402_ROUTES_JSON` | — | Extra/override routes: `{"POST /path":{"amount":"…","networks":[…]}}` |
| `X402_MAX_TIMEOUT_SECONDS` | `600` | Payment TTL |
| `X402_CONFIRMATIONS` | `1` | L1 confirmation policy |
| `X402_FACILITATOR_URL` | `http://127.0.0.1:4022` | Cardano Foundation facilitator (or local dev facilitator) |
| `X402_OPERATOR_BYPASS` | `0` | Loopback + operator bearer bypass; never enable on a public bind |
| `X402_OPERATOR_TOKEN` | `OPERATOR_SECRET_KEY` | Required for `X402_ENABLED=1`; operator bearer + signing key for MIP job bindings/claims (must match MIP's `OPERATOR_SECRET_KEY`) |
| `X402_RECEIPTS_FILE` | `$DATA_DIR/x402-receipts.jsonl` | Append-only settlement audit |
| `X402_MASUMI_ENABLED` | `0` | Enable the Masumi escrow route |
| `X402_MASUMI_NETWORK` | `cardano:preprod` | Escrow network (must be in `X402_NETWORKS`) |
| `X402_MASUMI_AMOUNT` | `1000000` | Escrow amount in atomic units |
| `X402_MASUMI_STORAGE` | `$DATA_DIR/x402-masumi-terms.json` | Durable issued-quote store |
| `CARDANO_MNEMONIC` | — | Seller mnemonic for Masumi quotes; secret, never commit |
| `X402_ACTIONS_ENABLED` | `0` | Enable the paid action board |
| `X402_ACTIONS_FILE` | `$DATA_DIR/actions.json` | Action catalog |
| `X402_ACTIONS_JSON` | — | Inline catalog (tests/CI) |
| `X402_ACTIONS_BAN_FAIL_MODE` | `closed` | Refuse actions when MIP governance is unreachable |
| `ARTEX_BASE_URL` / `ARTEX_API_KEY` | — | Sample provider URL and server-held key |

The gateway refuses to start with `X402_ENABLED=1` if a selected network has no
payTo/asset, the facilitator is unreachable, or Masumi is enabled without a
mnemonic.

## Client

Agents pay with the bundled client:

```bash
export CARDANO_MNEMONIC="..."          # secret, never on the command line
export BLOCKFROST_PROJECT_ID="preprod..."

node x402/src/client.mjs quote --url http://127.0.0.1:4020/start_job --method POST
node x402/src/client.mjs pay --url http://127.0.0.1:4020/start_job \
  --body '{"input_data":{"description":"review","amount_specks":1000}}' \
  --max-usd 0.10
```

`--max-usd` is a per-payment spend guard; `--dry-run` never signs.

## Facilitator

Use the Cardano Foundation facilitator in production. For local development:

```bash
export BLOCKFROST_PROJECT_ID="preprod..."
export FACILITATOR_NETWORKS="cardano:preprod"
node x402/src/facilitator.mjs
```

The local facilitator never holds funds and never signs; it verifies and
broadcasts the client-signed transaction. See `docs/X402_CARDANO.md` for the
full runbook.

## Security

- Bind to loopback; terminate TLS and authenticate at the reverse proxy.
- Never log or commit `CARDANO_MNEMONIC`, `OPERATOR_SECRET_KEY`, or payment
  signatures.
- The gateway is the only intended ingress; do not expose MIP-003 directly.
- Settlement happens after a successful upstream response; a 4xx cancels it.
- Mainnet requires explicit payTo/asset configuration — there is no automatic
  mainnet switch.
