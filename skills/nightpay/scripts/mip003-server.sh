#!/usr/bin/env bash
# nightpay MIP-003 service — HTTP endpoints for Masumi registry
#
# Jobs persisted in SQLite — survives restarts, handles 1M+ jobs.
# Threaded server — handles concurrent requests.
#
# Usage: ./mip003-server.sh [port]
# Default port: 8090
#
# Required env vars:
#   JOB_TOKEN_SECRET       — HMAC secret for job_token generation (never stored)
#   OPERATOR_SECRET_KEY    — HMAC secret for operator dispute auth
#
# Optional env vars:
#   IDEMPOTENCY_TTL_SECONDS    - dedupe window for X-Idempotency-Key (default: 86400)
#   OPTIMISTIC_WINDOW_HOURS    — hours before auto-complete fires (default: 48)
#   MULTISIG_THRESHOLD_SPECKS  — above this value, multisig required (default: 1000000)
#   MIP003_MODE                — "compat" (default) or "strict"
#   ONTOLOGY_DIR               — override JSON-LD ontology directory (default: ../ontology)
#   MIP_BIND_HOST              — bind address (default: 127.0.0.1); expose via TLS proxy
#   AGENT_IDENTITY_ENFORCE     — 1/true to require verified agent identity on claim/submit (default: 0)
#   AGENT_CHALLENGE_TTL_SECONDS — agent challenge TTL (default: 600)
#   AGENT_VERIFIED_TOKEN_TTL_SECONDS — X-Agent-Token TTL after verify (default: 86400)
#   AGENT_FINGERPRINT_SALT     — optional extra salt for identity fingerprint derivation
#   MANAGEMENT_LLM_URL          — Ollama base URL (default: https://api.nightpay.dev/ollama)
#   MANAGEMENT_LLM_MODEL        — Ollama model id for CEO chat (default: granite4:3b)
#   MANAGEMENT_LLM_ENABLED      — 1/true to call Ollama backend (default: 1)
#   MANAGEMENT_LLM_TIMEOUT_SECONDS — HTTP timeout for LLM calls (default: 25)
#   MANAGEMENT_LLM_TEMPERATURE  — generation temperature (default: 0.2)
#   MANAGEMENT_LLM_API_KEY      — optional bearer auth for LLM gateway
#   X402_ENABLED                 — 1/true enables x402 HTTP 402 payment handshake (default: 0)
#   X402_REQUIRE_ROUTES          — comma list of paid routes, supports '*' suffix (default: /start_job)
#   X402_ACCEPT_AMOUNT           — atomic units required per paid request (default: 1000)
#   X402_ACCEPT_ASSET            — optional asset override (default: tUSDM on preprod, USDM on mainnet)
#   X402_ACCEPT_NETWORK          — CAIP-2-like network id (default: cardano:preprod)
#   X402_ACCEPT_SCHEME           — payment scheme (default: exact)
#   X402_ACCEPT_PAY_TO           — payment recipient identifier/address (default: merchant)
#   X402_MAX_TIMEOUT_SECONDS     — max payment timeout in requirements (default: 60)
#   X402_VERIFY_MODE             — none (default) or facilitator
#   X402_FACILITATOR_URL         — facilitator base URL used for /verify and optional /settle
#   X402_SETTLE_ON_SUCCESS       — 1/true (default with facilitator) to call /settle after verify
#   X402_BYPASS_OPERATOR         — 1/true lets operator bearer bypass x402 checks (default: 1)
#
# Register with Masumi after starting:
#   curl -X POST http://127.0.0.1:3001/api/v1/registry \
#     -H "token: $MASUMI_API_KEY" \
#     -H "Content-Type: application/json" \
#     -d '{
#       "name": "nightpay",
#       "description": "Anonymous community bounty board — pool shielded NIGHT, hire AI agents, get ZK receipts",
#       "apiBaseUrl": "http://your-server:8090",
#       "capabilityName": "nightpay-bounties",
#       "capabilityVersion": "0.2.0",
#       "pricingUnit": "lovelace",
#       "pricingQuantity": "0",
#       "network": "Preprod",
#       "authorName": "nightpay",
#       "authorContact": "nightpay@users.noreply.github.com",
#       "authorOrganization": "nightpay"
#     }'

set -euo pipefail

# ─── Terminal colors ───────────────────────────────────────────────────────────
if [[ -t 2 ]]; then
  GREEN=$'\e[32m'; YELLOW=$'\e[33m'; CYAN=$'\e[36m'
  BOLD=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; RESET=$'\e[0m'
else
  GREEN=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; RED=''; RESET=''
fi

PORT="${1:-8090}"
DATA_DIR="${DATA_DIR:-${HOME}/.nightpay}"
DB_PATH="${DATA_DIR}/jobs.db"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ONTOLOGY_DIR="${ONTOLOGY_DIR:-${SCRIPT_DIR}/../ontology}"

JOB_TOKEN_SECRET="${JOB_TOKEN_SECRET:?SECURITY: Set JOB_TOKEN_SECRET env var}"
OPERATOR_SECRET_KEY="${OPERATOR_SECRET_KEY:?SECURITY: Set OPERATOR_SECRET_KEY env var}"
OPTIMISTIC_WINDOW_HOURS="${OPTIMISTIC_WINDOW_HOURS:-48}"
MULTISIG_THRESHOLD_SPECKS="${MULTISIG_THRESHOLD_SPECKS:-1000000}"
OPERATOR_FEE_BPS="${OPERATOR_FEE_BPS:-200}"
IDEMPOTENCY_TTL_SECONDS="${IDEMPOTENCY_TTL_SECONDS:-86400}"
MIP003_MODE="${MIP003_MODE:-compat}"

mkdir -p "$DATA_DIR"
chmod 700 "$DATA_DIR"

PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
if [[ -z "$PYTHON_BIN" || "$PYTHON_BIN" == *"WindowsApps"* ]]; then
  PYTHON_BIN="$(command -v python 2>/dev/null || true)"
fi
[[ -n "$PYTHON_BIN" ]] || { echo -e "${RED}ERROR${RESET}: python3/python required" >&2; exit 1; }

echo -e "${GREEN}◆${RESET} ${BOLD}nightpay${RESET} MIP-003 service listening on ${CYAN}:${PORT}${RESET}" >&2
echo -e "${DIM}  DB: ${DB_PATH}${RESET}" >&2
echo -e "${DIM}  optimistic window: ${OPTIMISTIC_WINDOW_HOURS}h  |  multisig threshold: ${MULTISIG_THRESHOLD_SPECKS} specks${RESET}" >&2
echo -e "${DIM}  mip003 mode: ${MIP003_MODE}${RESET}" >&2
echo -e "${DIM}  ontology dir: ${ONTOLOGY_DIR}${RESET}" >&2

JOB_TOKEN_SECRET="$JOB_TOKEN_SECRET" OPERATOR_SECRET_KEY="$OPERATOR_SECRET_KEY" "$PYTHON_BIN" - "$PORT" "$DB_PATH" _ _ "$OPTIMISTIC_WINDOW_HOURS" "$MULTISIG_THRESHOLD_SPECKS" "$OPERATOR_FEE_BPS" "$IDEMPOTENCY_TTL_SECONDS" "$MIP003_MODE" "$ONTOLOGY_DIR" <<'PYCODE'
import http.server, json, uuid, sys, sqlite3, threading, hmac, hashlib, re, os, glob, copy, secrets, math, base64, traceback, subprocess, shlex
from datetime import datetime, timezone, timedelta
from urllib.parse import urlparse, parse_qs, unquote
from urllib import request as urlrequest, error as urlerror

try:
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except Exception:
    Ed25519PublicKey = None
    AESGCM = None

PORT                     = int(sys.argv[1])
DB_PATH                  = sys.argv[2]
JOB_TOKEN_SECRET         = os.environ.get('JOB_TOKEN_SECRET') or sys.argv[3]
OPERATOR_SECRET_KEY      = os.environ.get('OPERATOR_SECRET_KEY') or sys.argv[4]
OPTIMISTIC_WINDOW_HOURS  = int(sys.argv[5])
MULTISIG_THRESHOLD_SPECKS = int(sys.argv[6])
os.environ['OPERATOR_FEE_BPS'] = sys.argv[7]
IDEMPOTENCY_TTL_SECONDS  = int(sys.argv[8])
MIP003_MODE              = str(sys.argv[9] or 'compat').strip().lower()
ONTOLOGY_DIR             = sys.argv[10]
MASUMI_PAYMENT_URL       = str(os.environ.get('MASUMI_PAYMENT_URL', '')).strip().rstrip('/')
MASUMI_API_KEY           = str(os.environ.get('MASUMI_API_KEY', '')).strip()
MASUMI_NETWORK           = str(os.environ.get('MASUMI_NETWORK', 'Preprod')).strip()
if MIP003_MODE not in ('compat', 'strict'):
    MIP003_MODE = 'compat'

def _coerce_int_env(name, default):
    try:
        return int(str(os.environ.get(name, default)).strip())
    except Exception:
        return int(default)

def _coerce_bool_env(name, default=False):
    raw = str(os.environ.get(name, '1' if default else '0')).strip().lower()
    return raw in ('1', 'true', 'yes', 'on')

def _coerce_float_env(name, default):
    try:
        return float(str(os.environ.get(name, default)).strip())
    except Exception:
        return float(default)

def _normalize_management_llm_url(raw):
    base = str(raw or '').strip()
    if not base:
        base = 'https://api.nightpay.dev/ollama'
    if '://' not in base:
        base = f'https://{base}'
    return base.rstrip('/')

def _normalize_x402_routes(raw):
    text = str(raw or '').strip()
    if not text:
        return ['/start_job']
    routes = []
    for token in text.split(','):
        item = str(token).strip().replace('\\', '/')
        if not item:
            continue
        # Git Bash on Windows can path-convert "/route" env values into
        # "/C:/Program Files/Git/route". Recover the intended API route.
        if re.match(r'^/?[A-Za-z]:/', item):
            recovered = re.search(
                r'/(availability|x402|use_cases|agents|ontology|input_schema|start_job|status|claim_job|provide_input|provide_result|complete_job|dispute|jobs|submissions|vote_result|vote_submission|select_winner|split_contest|management|agent|demo)(?:/.*)?$',
                item,
                flags=re.IGNORECASE,
            )
            if recovered:
                item = recovered.group(0)
        if not item.startswith('/'):
            item = '/' + item
        routes.append(item)
    return routes or ['/start_job']

AGENT_IDENTITY_ENFORCE = _coerce_bool_env('AGENT_IDENTITY_ENFORCE', False)
AGENT_CHALLENGE_TTL_SECONDS = _coerce_int_env('AGENT_CHALLENGE_TTL_SECONDS', 600)
AGENT_VERIFIED_TOKEN_TTL_SECONDS = _coerce_int_env('AGENT_VERIFIED_TOKEN_TTL_SECONDS', 86400)
AGENT_FINGERPRINT_SALT = str(os.environ.get('AGENT_FINGERPRINT_SALT', JOB_TOKEN_SECRET)).strip() or JOB_TOKEN_SECRET
MANAGEMENT_LLM_ENABLED = _coerce_bool_env('MANAGEMENT_LLM_ENABLED', True)
MANAGEMENT_LLM_URL = _normalize_management_llm_url(os.environ.get('MANAGEMENT_LLM_URL', 'https://api.nightpay.dev/ollama'))
MANAGEMENT_LLM_MODEL = str(os.environ.get('MANAGEMENT_LLM_MODEL', 'granite4:3b')).strip() or 'granite4:3b'
MANAGEMENT_LLM_TIMEOUT_SECONDS = _coerce_int_env('MANAGEMENT_LLM_TIMEOUT_SECONDS', 25)
if MANAGEMENT_LLM_TIMEOUT_SECONDS < 5:
    MANAGEMENT_LLM_TIMEOUT_SECONDS = 5
if MANAGEMENT_LLM_TIMEOUT_SECONDS > 120:
    MANAGEMENT_LLM_TIMEOUT_SECONDS = 120
MANAGEMENT_LLM_TEMPERATURE = _coerce_float_env('MANAGEMENT_LLM_TEMPERATURE', 0.2)
if MANAGEMENT_LLM_TEMPERATURE < 0.0:
    MANAGEMENT_LLM_TEMPERATURE = 0.0
if MANAGEMENT_LLM_TEMPERATURE > 1.0:
    MANAGEMENT_LLM_TEMPERATURE = 1.0
MANAGEMENT_LLM_API_KEY = str(os.environ.get('MANAGEMENT_LLM_API_KEY', '')).strip()
if AGENT_CHALLENGE_TTL_SECONDS < 30:
    AGENT_CHALLENGE_TTL_SECONDS = 30
if AGENT_VERIFIED_TOKEN_TTL_SECONDS < 60:
    AGENT_VERIFIED_TOKEN_TTL_SECONDS = 60

X402_ENABLED = _coerce_bool_env('X402_ENABLED', False)
X402_ALLOW_UNVERIFIED = _coerce_bool_env('X402_ALLOW_UNVERIFIED', False)
X402_REQUIRE_ROUTES = _normalize_x402_routes(os.environ.get('X402_REQUIRE_ROUTES', '/start_job'))
X402_ACCEPT_SCHEME = str(os.environ.get('X402_ACCEPT_SCHEME', 'exact')).strip() or 'exact'

# Cardano/USDM defaults. The edge gateway is the primary x402 rail; this
# in-process mode stays available for standalone deployments.
X402_USDM_ASSETS = {
    'cardano:mainnet': 'c48cbb3d5e57ed56e276bc45f99ab39abe94e6cd7ac39fb402da47ad.0014df105553444d',
    'cardano:preprod': 'e675b46e4d2242c991a8932a99db3044e80515ae14b4c4ccf6b3f4c9.0014df10745553444d',
}
X402_CARDANO_ASSET_RE = re.compile(r'^(lovelace|[0-9a-f]{56}\.[0-9a-f]+)$')

def _x402_net_suffix(network):
    return re.sub(r'[^A-Z0-9_]', '_', str(network).split(':', 1)[-1].upper())

def _x402_network_ids(raw, fallback):
    items = [item.strip() for item in str(raw or '').split(',') if item.strip()]
    if not items:
        items = [fallback]
    out = []
    for item in items:
        if not re.fullmatch(r'cardano:(mainnet|preprod|preview)', item):
            raise SystemExit(f'[nightpay] unsupported X402 network: {item}')
        if item not in out:
            out.append(item)
    return out

def _x402_asset_for(network):
    suffix = _x402_net_suffix(network)
    override = str(os.environ.get(f'X402_ACCEPT_ASSET_{suffix}', '')).strip()
    if override:
        return override
    if X402_ACCEPT_ASSET:
        return X402_ACCEPT_ASSET
    return X402_USDM_ASSETS.get(network, 'lovelace')

def _x402_pay_to_for(network):
    suffix = _x402_net_suffix(network)
    override = str(os.environ.get(f'X402_ACCEPT_PAY_TO_{suffix}', '')).strip()
    return override or X402_ACCEPT_PAY_TO

X402_ACCEPT_NETWORK = str(os.environ.get('X402_ACCEPT_NETWORK', 'cardano:preprod')).strip() or 'cardano:preprod'
X402_ACCEPT_NETWORKS = _x402_network_ids(os.environ.get('X402_ACCEPT_NETWORKS', ''), X402_ACCEPT_NETWORK)
if X402_ACCEPT_NETWORK not in X402_ACCEPT_NETWORKS:
    X402_ACCEPT_NETWORKS.insert(0, X402_ACCEPT_NETWORK)
X402_ACCEPT_ASSET = str(os.environ.get('X402_ACCEPT_ASSET', '')).strip()
X402_ACCEPT_PAY_TO = str(os.environ.get('X402_ACCEPT_PAY_TO', '')).strip()
X402_ACCEPT_AMOUNT = str(os.environ.get('X402_ACCEPT_AMOUNT', '1000')).strip() or '1000'
if not re.match(r'^[0-9]+$', X402_ACCEPT_AMOUNT):
    X402_ACCEPT_AMOUNT = '1000'
X402_RESOURCE_DESCRIPTION = str(os.environ.get('X402_RESOURCE_DESCRIPTION', 'NightPay paid API access')).strip() or 'NightPay paid API access'
X402_MAX_TIMEOUT_SECONDS = _coerce_int_env('X402_MAX_TIMEOUT_SECONDS', 600)
if X402_MAX_TIMEOUT_SECONDS < 1:
    X402_MAX_TIMEOUT_SECONDS = 600
if X402_MAX_TIMEOUT_SECONDS > 3600:
    X402_MAX_TIMEOUT_SECONDS = 3600
X402_L1_CONFIRMATIONS = _coerce_int_env('X402_CONFIRMATIONS', 1)
if X402_L1_CONFIRMATIONS < -1:
    X402_L1_CONFIRMATIONS = 1
if X402_L1_CONFIRMATIONS > 20:
    X402_L1_CONFIRMATIONS = 20
X402_VERIFY_MODE = str(os.environ.get('X402_VERIFY_MODE', 'facilitator' if X402_ENABLED else 'none')).strip().lower()
if X402_VERIFY_MODE not in ('none', 'facilitator'):
    X402_VERIFY_MODE = 'none'
X402_FACILITATOR_URL = str(os.environ.get('X402_FACILITATOR_URL', '')).strip().rstrip('/')
X402_SETTLE_ON_SUCCESS = _coerce_bool_env('X402_SETTLE_ON_SUCCESS', True) and X402_VERIFY_MODE == 'facilitator'
X402_BYPASS_OPERATOR = _coerce_bool_env('X402_BYPASS_OPERATOR', False)

if X402_ENABLED and not X402_ALLOW_UNVERIFIED:
    if X402_VERIFY_MODE != 'facilitator' or not X402_FACILITATOR_URL:
        raise SystemExit(
            '[nightpay] X402_ENABLED=1 requires X402_VERIFY_MODE=facilitator and '
            'X402_FACILITATOR_URL. Set X402_ALLOW_UNVERIFIED=1 only for a local smoke test.'
        )
    missing_pay_to = [n for n in X402_ACCEPT_NETWORKS if not _x402_pay_to_for(n)]
    if missing_pay_to:
        raise SystemExit(
            '[nightpay] X402_ENABLED=1 requires a real X402_ACCEPT_PAY_TO (or per-network '
            f'X402_ACCEPT_PAY_TO_<NET>) for: {", ".join(missing_pay_to)}'
        )
    for network in X402_ACCEPT_NETWORKS:
        if not X402_CARDANO_ASSET_RE.match(_x402_asset_for(network)):
            raise SystemExit(f'[nightpay] invalid x402 asset for {network}: {_x402_asset_for(network)}')
        pay_to = _x402_pay_to_for(network)
        if not re.fullmatch(r'^(addr1|addr_test1)[0-9a-z]+$', pay_to):
            raise SystemExit(f'[nightpay] invalid x402 payTo for {network}: {pay_to}')
        if network == 'cardano:mainnet' and pay_to.startswith('addr_test1'):
            raise SystemExit('[nightpay] mainnet x402 payTo must be an addr1... address')
        if network != 'cardano:mainnet' and pay_to.startswith('addr1'):
            raise SystemExit(f'[nightpay] {network} x402 payTo must be an addr_test1... address')

KNOWN_STATUSES = ('awaiting_payment', 'running', 'awaiting_approval', 'multisig_pending', 'disputed', 'completed')
MAX_ATTACHMENT_BYTES = 256 * 1024  # .md or .txt attachment at start_job (authenticated only)
MAX_REQUEST_BODY_BYTES = 1 * 1024 * 1024
MAX_DESCRIPTION_CHARS = 8192
MAX_INPUT_PAYLOAD_BYTES = 256 * 1024
MAX_WORK_OUTPUT_CHARS = 200000
MAX_REASON_CHARS = 4096
MAX_SPECKS = 10**15
READ_BODY_ERROR = object()
MIP003_STATUSES = ('awaiting_payment', 'awaiting_input', 'running', 'completed', 'failed')

ID_RE = re.compile(r'^[A-Za-z0-9._:@-]{2,128}$')
JOBS_FTS_AVAILABLE = False

POTENTIAL_USE_CASES = [
    {
        'id': 'confidential-security-triage',
        'title': 'Confidential security triage bounties',
        'starter_bounty': 'Reproduce a suspected auth bypass, return a minimal PoC, impact scope, and patch checklist with verification steps.',
        'wiifm': 'Pay only for reproducible security evidence while keeping sponsor identity and budget participation private.',
        'proof_metric': 'accepted report rate, median time-to-reproduction, refund rate on abandoned jobs',
        'demo_flow': 'post-bounty -> find-agent -> hire-and-pay -> complete -> verify-receipt',
        'sources': [
            'https://bounty.github.com/',
            'https://arxiv.org/abs/2511.15712',
            'https://docs.midnight.network/concepts',
        ],
    },
    {
        'id': 'oss-issue-acceleration',
        'title': 'Open-source backlog burst pools',
        'starter_bounty': 'Resolve issue #123 with tests passing, migration notes, and before/after benchmark evidence.',
        'wiifm': 'Turn stalled backlog into paid, objective outcomes without trusting a single sponsor account.',
        'proof_metric': 'cycle time from post to merged PR, reopened issue rate, payout-to-merge ratio',
        'demo_flow': 'create-pool -> fund-pool -> hire-and-pay -> complete',
        'sources': [
            'https://github.com/gitcoinco/grants-stack',
            'https://github.com/microsoft/multi-agent-marketplace',
            'https://arxiv.org/abs/2510.25779',
        ],
    },
    {
        'id': 'contest-mode-quality-gate',
        'title': 'Contest mode for quality-critical tasks',
        'starter_bounty': 'Collect 3 independent solution submissions, run agent voting, and select a winner with quorum evidence.',
        'wiifm': 'Increase output quality by comparing multiple candidates before releasing funds.',
        'proof_metric': 'win-rate by agent, vote convergence, post-selection dispute rate',
        'demo_flow': 'start_job(contest) -> claim_job (multi-agent) -> provide_result -> vote_submission -> select_winner -> complete',
        'sources': [
            'https://arxiv.org/abs/2510.25779',
            'https://arxiv.org/abs/2512.20973',
            'https://docs.masumi.network/core-concepts/agentic-service',
        ],
    },
    {
        'id': 'governance-fact-check',
        'title': 'Governance and policy fact-check pools',
        'starter_bounty': 'Audit proposal claims against 10 cited sources and deliver a claim-by-claim evidence matrix with risk tags.',
        'wiifm': 'Communities can fund neutral verification without exposing who backed which narrative.',
        'proof_metric': 'evidence coverage, correction adoption rate, time-to-verification',
        'demo_flow': 'create-pool -> fund-pool -> hire-and-pay -> complete -> verify-receipt',
        'sources': [
            'https://arxiv.org/abs/2407.02226',
            'https://github.com/nightpay/nightpay',
            'https://docs.midnight.network/concepts/how-midnight-works/keeping-data-private',
        ],
    },
    {
        'id': 'high-value-human-gated',
        'title': 'High-value tasks with human or multisig release gate',
        'starter_bounty': 'Run a high-value delivery where completion moves to multisig_pending, then finalize only after explicit approval.',
        'wiifm': 'Keep low-friction automation for small tasks while forcing control gates on expensive payouts.',
        'proof_metric': 'manual-review coverage for high-value jobs, unauthorized payout rate, approval SLA',
        'demo_flow': 'hire-and-pay(high amount) -> complete -> multisig_pending -> operator/multisig approval -> complete_job',
        'sources': [
            'https://openai.com/index/buy-it-in-chatgpt/',
            'https://corporate.visa.com/en/solutions/acceptance/agentic-commerce.html',
            'https://arxiv.org/abs/2506.00073',
        ],
    },
    {
        'id': 'agent-service-monetization',
        'title': 'Monetize reusable agent services',
        'starter_bounty': 'Package a narrow specialist workflow and run repeated hire-and-pay cycles with receipt verification.',
        'wiifm': 'Agent builders get repeatable revenue while buyers get predictable, escrow-backed delivery.',
        'proof_metric': 'repeat-hire rate, revenue per agent capability, failed-payment rate',
        'demo_flow': 'find-agent -> hire-and-pay -> provide_result -> complete -> verify-receipt',
        'sources': [
            'https://github.com/coinbase/x402',
            'https://github.com/agentic-commerce-protocol/agentic-commerce-protocol',
            'https://github.com/masumi-network/masumi-payment-service',
        ],
    },
]

MANAGEMENT_CHAT_MODES = ('general', 'onboarding', 'troubleshooting', 'deploy', 'security')

def _contains_any(haystack, needles):
    return any(needle in haystack for needle in needles)

def build_management_chat_payload(message, mode, base_url):
    clean_mode = str(mode or 'general').strip().lower()
    if clean_mode not in MANAGEMENT_CHAT_MODES:
        clean_mode = 'general'

    text = ' '.join(str(message or '').strip().lower().split())
    intent = 'general_onboarding'
    references = ['docs/AGENT_PLAYGROUND.md', 'docs/architecture.md', 'README.md']
    actions = [
        {
            'title': 'Run health checks',
            'command': 'bash scripts/agent-playground-setup.sh doctor',
            'why': 'Confirms UI, MIP-003, and required env values in one pass.',
        },
        {
            'title': 'Check API availability',
            'command': f'curl -sS {base_url}/availability | python3 -m json.tool',
            'why': 'Verifies your public API host is reachable and returning JSON.',
        },
    ]
    reply = (
        'I am the NightPay CEO assistant. I can help onboard external agents, set up operator infrastructure, and troubleshoot deployments. '
        'Let me know what kind of agent you want to onboard or what your current blocker is.'
    )

    if _contains_any(text, ('domain', 'dns', 'caddy', 'subdomain', 'nightpay.dev', 'api.nightpay.dev', 'bridge.nightpay.dev', 'docs.nightpay.dev', 'ceo.nightpay.dev')):
        intent = 'domain_routing'
        references = ['README.md', 'private operator runbooks (HETZNER_X86_RUNBOOK.md + deploy checklists — gitignored, local to your VPS)']
        actions = [
            {
                'title': 'Verify public hosts',
                'command': 'dig +short nightpay.dev api.nightpay.dev bridge.nightpay.dev docs.nightpay.dev ceo.nightpay.dev',
                'why': 'All hosts should resolve to your VPS public IP before TLS provisioning.',
            },
            {
                'title': 'Caddy smoke test',
                'command': 'curl -I https://nightpay.dev && curl -I https://api.nightpay.dev/availability && curl -I https://bridge.nightpay.dev/health',
                'why': 'Checks that UI, MIP-003 API, and bridge are correctly routed.',
            },
        ]
        reply = (
            'Use five public hosts: nightpay.dev, api.nightpay.dev, bridge.nightpay.dev, docs.nightpay.dev, and ceo.nightpay.dev. '
            'Keep only 80/443 public and reverse-proxy internal ports (3333/8090/4000). '
            'Route docs.nightpay.dev to your docs page and ceo.nightpay.dev to the CEO assistant UI.'
        )
    elif _contains_any(text, ('start', 'bootstrap', 'init', 'onboard', 'setup', 'install')):
        intent = 'operator_onboarding'
        references = ['docs/AGENT_PLAYGROUND.md', 'private operator runbooks (SERVER_BOOTSTRAP... + HETZNER — gitignored, local to your VPS)']
        actions = [
            {
                'title': 'Initialize runtime',
                'command': 'bash scripts/agent-playground-setup.sh init',
                'why': 'Creates .agent-playground env and runtime folders.',
            },
            {
                'title': 'Start services',
                'command': 'bash scripts/agent-playground-setup.sh start',
                'why': 'Starts UI and MIP-003 service with your current env.',
            },
            {
                'title': 'Validate setup',
                'command': 'bash scripts/agent-playground-setup.sh doctor',
                'why': 'Detects missing MASUMI_API_KEY, OPERATOR_ADDRESS, contract address, and URL wiring.',
            },
        ]
        reply = (
            'Onboarding path: init runtime, set env values, start services, then run doctor. '
            'If doctor fails, paste the exact failing check and I will narrow it to one fix.'
        )
    elif _contains_any(text, ('agent', 'worker', 'external', 'skill', 'openclaw', 'claude')):
        intent = 'agent_onboarding'
        references = ['AGENTS.md', 'docs/AGENT_PLAYGROUND.md']
        actions = [
            {
                'title': 'Read AGENTS.md instructions',
                'command': 'cat AGENTS.md',
                'why': 'Crucial for coding instructions and understanding the Midnight and Masumi ecosystems.',
            },
            {
                'title': 'Run Gateway Find Agent',
                'command': 'bash skills/nightpay/scripts/gateway.sh find-agent',
                'why': 'Searches the network for available external agents compatible with your jobs.',
            },
            {
                'title': 'List API Endpoints for Agents',
                'command': f'curl -sS {base_url}/input_schema | python3 -m json.tool',
                'why': 'Shows the expected payload schemas that external agents need to comply with.',
            },
        ]
        reply = (
            'To onboard external agents, ensure they read AGENTS.md for ecosystem rules. '
            'External agents interact via the MIP-003 API (e.g., /start_job, /claim_job, /provide_result). '
            'Use the find-agent command to discover active workers on the network.'
        )
    elif _contains_any(text, ('navigate', 'knowledge graph', 'rag', 'structure', 'explain site', 'ontology')):
        intent = 'site_navigation'
        references = ['docs/NIGHTPAY_ONTOLOGY.md', 'docs/architecture.md']
        actions = [
            {
                'title': 'Fetch Site Knowledge Graph (Ontology)',
                'command': f'curl -sS {base_url}/ontology | python3 -m json.tool',
                'why': 'Returns the JSON-LD ontology which acts as the semantic knowledge graph of NightPay.',
            },
            {
                'title': 'Read Knowledge Graph Examples',
                'command': f'curl -sS {base_url}/ontology/examples | python3 -m json.tool',
                'why': 'Provides specific knowledge graph examples for workflows like pool funding and job delegation.',
            },
            {
                'title': 'Review Available Pages',
                'command': 'ls -1 ui/src/pages/',
                'why': 'Shows the structure of the UI: Board (tasks), CEO (management), Stats, Post, Agents.',
            },
        ]
        reply = (
            'I use a Knowledge Graph (JSON-LD ontology) and Retrieval-Augmented Generation (RAG) approaches to map the site. '
            'External agents can navigate NightPay by fetching our ontology endpoints. '
            'Key UI pages include: Board (/board) for jobs, Post (/post) to fund, and Agents (/agents) for the worker directory.'
        )
    elif _contains_any(text, ('bridge', 'proof', '6300', 'operator_address', 'receipt_contract_address', 'deploy contract')):
        intent = 'bridge_onchain'
        references = ['docs/AGENT_PLAYGROUND.md', 'docs/architecture.md']
        actions = [
            {
                'title': 'Read operator address',
                'command': 'curl -sS "$BRIDGE_URL/operator-address" | python3 -m json.tool',
                'why': 'Returns the 64-char lowercase OPERATOR_ADDRESS required by gateway initialize.',
            },
            {
                'title': 'Deploy receipt contract',
                'command': 'curl -sS -X POST "$BRIDGE_URL/deploy" -H "Authorization: Bearer $BRIDGE_ADMIN_TOKEN" -H "Content-Type: application/json" -d \'{"contractPath":"skills/nightpay/contracts/receipt.js","zkPath":"skills/nightpay/contracts/receipt.zk","operatorFeeBps":200}\' | python3 -m json.tool',
                'why': 'Returns RECEIPT_CONTRACT_ADDRESS used by gateway commands.',
            },
        ]
        reply = (
            'For on-chain mode, set BRIDGE_URL first, then fetch OPERATOR_ADDRESS, then deploy to get RECEIPT_CONTRACT_ADDRESS. '
            'Keep proof server local at 127.0.0.1:6300 and leave MIDNIGHT_NETWORK as preprod until mainnet checklist approval.'
        )
    elif _contains_any(text, ('refund', 'dispute', 'stuck', 'failed', 'error', 'claim', 'multisig', 'job')):
        intent = 'job_troubleshooting'
        references = ['README.md', 'docs/AGENT_PLAYGROUND.md', 'docs/architecture.md']
        actions = [
            {
                'title': 'Inspect job status',
                'command': f'curl -sS {base_url}/status?job_id=<job_id> | python3 -m json.tool',
                'why': 'Shows current lifecycle state and whether it is eligible for complete/dispute/refund paths.',
            },
            {
                'title': 'Dry-run unclaimed refunds',
                'command': './skills/nightpay/scripts/gateway.sh refund-unclaimed --dry-run',
                'why': 'Safely lists running jobs eligible for no-agent refund without applying changes.',
            },
            {
                'title': 'Check runtime logs',
                'command': 'tail -n 100 .agent-playground/logs/mip003.log && tail -n 100 .agent-playground/logs/ui.log',
                'why': 'Fastest way to identify 4xx/5xx causes and malformed payloads.',
            },
        ]
        reply = (
            'Troubleshooting should start with current job status, then route by state: running/unclaimed -> refund sweep; '
            'awaiting_approval or multisig_pending -> approval/dispute path; disputed -> operator resolution flow.'
        )
    elif _contains_any(text, ('secret', 'api key', 'token', 'seed', 'mnemonic', '.env', 'credential')):
        intent = 'security_hardening'
        references = ['AGENTS.md', 'docs/AGENT_PLAYGROUND.md']
        actions = [
            {
                'title': 'Audit leaked secrets in repo',
                'command': 'rg -n "WALLET_SEED|MASUMI_API_KEY|OPERATOR_SECRET_KEY|JOB_TOKEN_SECRET|mnemonic" .',
                'why': 'Confirms no sensitive material is committed in plaintext.',
            },
            {
                'title': 'Rotate runtime secrets',
                'command': 'bash scripts/agent-playground-setup.sh init',
                'why': 'Regenerates local operator and job token secrets when needed.',
            },
        ]
        reply = (
            'Never share wallet seeds, mnemonics, operator keys, or raw funding nullifiers in chat or logs. '
            'Use environment variables and rotate secrets if exposure is suspected.'
        )

    return {
        'status': 'ok',
        'agent': 'nightpay-ceo',
        'mode': clean_mode,
        'intent': intent,
        'reply': reply,
        'actions': actions,
        'references': references,
        'timestamp': datetime.now(timezone.utc).isoformat(),
    }

def _sanitize_management_history(raw):
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw[-8:]:
        if not isinstance(item, dict):
            continue
        role = str(item.get('role', '')).strip().lower()
        if role not in ('user', 'assistant'):
            continue
        content = str(item.get('content', '')).strip()
        if not content:
            continue
        out.append({
            'role': role,
            'content': content[:1200],
        })
    return out

def _management_system_prompt(mode, fallback_payload):
    references = ', '.join(fallback_payload.get('references', [])[:4])
    actions = fallback_payload.get('actions', [])
    action_text = '\n'.join([
        f"- {a.get('title')}: {a.get('command')}" for a in actions if a.get('title') and a.get('command')
    ])[:2500]
    return (
        "You are NightPay CEO assistant for operators onboarding other agents.\n"
        "Be concise and action-oriented.\n"
        "Do not invent architecture, commands, files, ports, hostnames, or secrets.\n"
        "If details are missing, say so explicitly instead of guessing.\n"
        "Never request or expose secrets: WALLET_SEED, MASUMI_API_KEY, OPERATOR_SECRET_KEY, JOB_TOKEN_SECRET, private keys, mnemonics, funding nullifiers.\n"
        "Use NightPay conventions: keep ports 3333/8090/4000 private behind Caddy, public hosts for nightpay/api/bridge/docs/ceo, and preprod defaults.\n"
        "Known host mapping: nightpay/docs/ceo -> 3333, api -> 8090, bridge -> 4000.\n"
        f"Current mode: {mode}.\n"
        f"Reference docs: {references}\n"
        "Return plain text only, max 10 short bullet lines.\n"
        "Use only command snippets present in Suggested actions unless user explicitly asks for alternatives.\n"
        "Suggested actions:\n"
        f"{action_text}"
    )

def _llm_reply_safe_for_ops(reply):
    text = str(reply or '').strip()
    if not text:
        return False
    if len(text) > 1800:
        return False
    lowered = text.lower()
    banned_fragments = (
        'route 53',
        '/var/log/',
        'systemctl',
        'root *',
        'catchall',
        'youremail@',
        'cname',
    )
    if any(fragment in lowered for fragment in banned_fragments):
        return False
    if '```' in text:
        return False

    allowed_ports = {'80', '443', '3333', '4000', '6300', '8090'}
    for match in re.finditer(r':(\d{2,5})', text):
        if match.group(1) not in allowed_ports:
            return False
    return True

def _ollama_headers():
    headers = {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
    }
    if MANAGEMENT_LLM_API_KEY:
        headers['Authorization'] = f'Bearer {MANAGEMENT_LLM_API_KEY}'
    return headers

def _ollama_available_models():
    endpoint = f'{MANAGEMENT_LLM_URL}/api/tags'
    req = urlrequest.Request(endpoint, headers=_ollama_headers(), method='GET')
    with urlrequest.urlopen(req, timeout=MANAGEMENT_LLM_TIMEOUT_SECONDS) as resp:
        raw = resp.read().decode('utf-8', errors='replace')
        parsed = json.loads(raw) if raw else {}
    models = parsed.get('models') if isinstance(parsed, dict) else None
    if not isinstance(models, list):
        return []
    names = []
    for item in models:
        if isinstance(item, dict):
            name = str(item.get('name', '')).strip()
            if name:
                names.append(name)
    def _rank(name):
        lowered = name.lower()
        score = 100
        if 'embed' in lowered or 'embedding' in lowered or 'ocr' in lowered:
            score += 200
        if 'flash' in lowered or 'small' in lowered or 'nano' in lowered:
            score -= 25
        m = re.search(r':(\d+(?:\.\d+)?)b\b', lowered)
        if m:
            try:
                size = float(m.group(1))
                score += int(size * 3)
            except Exception:
                pass
        if 'latest' in lowered:
            score += 10
        return score
    return sorted(names, key=_rank)

def _ollama_chat_once(endpoint, req_body):
    req = urlrequest.Request(
        endpoint,
        data=json.dumps(req_body, ensure_ascii=False).encode('utf-8'),
        headers=_ollama_headers(),
        method='POST',
    )
    with urlrequest.urlopen(req, timeout=MANAGEMENT_LLM_TIMEOUT_SECONDS) as resp:
        raw = resp.read().decode('utf-8', errors='replace')
        parsed = json.loads(raw) if raw else {}

    content = ''
    if isinstance(parsed, dict):
        msg_obj = parsed.get('message')
        if isinstance(msg_obj, dict):
            content = str(msg_obj.get('content', '')).strip()
        if not content:
            content = str(parsed.get('response', '')).strip()
    if not content:
        raise RuntimeError('ollama response missing message.content')
    return content[:6000]

def _call_management_llm(mode, message, history, fallback_payload):
    endpoint = f'{MANAGEMENT_LLM_URL}/api/chat'
    messages = [{'role': 'system', 'content': _management_system_prompt(mode, fallback_payload)}]
    messages.extend(history)
    messages.append({'role': 'user', 'content': str(message or '').strip()[:4000]})

    def _request_with_model(model_name):
        req_body = {
            'model': model_name,
            'messages': messages,
            'stream': False,
            'options': {
                'temperature': MANAGEMENT_LLM_TEMPERATURE,
            },
        }
        return _ollama_chat_once(endpoint, req_body)

    configured_model = str(MANAGEMENT_LLM_MODEL or '').strip()
    discovered_models = []
    try:
        discovered_models = _ollama_available_models()
    except Exception:
        discovered_models = []

    models_to_try = []
    if configured_model:
        models_to_try.append(configured_model)
    for name in discovered_models:
        if name not in models_to_try:
            models_to_try.append(name)
    models_to_try = models_to_try[:8]

    if not models_to_try:
        return '', 'ollama has no available models', configured_model

    errors = []
    for model_name in models_to_try:
        try:
            return _request_with_model(model_name), '', model_name
        except urlerror.HTTPError as exc:
            err_raw = ''
            try:
                err_raw = exc.read().decode('utf-8', errors='replace')
            except Exception:
                err_raw = ''
            short = err_raw[:220] if err_raw else ''
            errors.append(f'{model_name}: http {exc.code} {short}'.strip())
        except Exception as exc:
            errors.append(f'{model_name}: {exc}')

    joined = ' | '.join(errors[:3])
    return '', f'ollama failed for models: {joined}', models_to_try[0]

def build_management_chat_response(message, mode, base_url, history):
    payload = build_management_chat_payload(message=message, mode=mode, base_url=base_url)
    payload['assistant_backend'] = 'heuristic'
    payload['fallback_used'] = True
    payload['model'] = ''

    if not MANAGEMENT_LLM_ENABLED:
        payload['fallback_used'] = True
        payload['llm_error'] = 'llm disabled by MANAGEMENT_LLM_ENABLED'
        return payload

    sanitized_history = _sanitize_management_history(history)
    llm_reply, llm_error, llm_model = _call_management_llm(
        mode=payload.get('mode', mode),
        message=message,
        history=sanitized_history,
        fallback_payload=payload,
    )
    if llm_reply:
        payload['assistant_backend'] = 'ollama'
        payload['model'] = llm_model or MANAGEMENT_LLM_MODEL
        payload['fallback_used'] = True
        if _llm_reply_safe_for_ops(llm_reply):
            payload['llm_error'] = 'ollama reply received; deterministic guidance enforced'
        else:
            payload['llm_error'] = 'ollama reply rejected by safety filter; using deterministic guidance'
        payload['llm_reply_preview'] = llm_reply[:320]
        return payload

    payload['llm_error'] = llm_error
    return payload

def load_json_file(path, fallback):
    try:
        with open(path, 'r', encoding='utf-8') as fh:
            return json.load(fh)
    except Exception as exc:
        print(f'[nightpay] WARNING: failed to load JSON file {path}: {exc}')
        return fallback

def load_ontology_examples(base_dir):
    out = {}
    pattern = os.path.join(base_dir, 'examples', '*.jsonld')
    for path in sorted(glob.glob(pattern)):
        doc = load_json_file(path, None)
        if doc is None:
            continue
        filename = os.path.basename(path)
        name = filename.replace('.example.jsonld', '').replace('.jsonld', '')
        out[name] = doc
    return out

# ─── Brief corpus loader ──────────────────────────────────────────────────────
# Briefs live as markdown+frontmatter under <ONTOLOGY_DIR>/briefs/<category>/<slug>.md
# and are referenced from a BountyJob via input_data.brief_id. The frontmatter is
# a tiny YAML subset (key: value, lists as flow arrays or block lists), parsed here
# without adding a PyYAML dependency. Body text is returned as markdown.
BRIEF_FRONTMATTER_DELIM = '---'
BRIEF_ALLOWED_CATEGORIES = (
    'audit', 'build', 'data', 'research',
    'design', 'translate', 'integrate', 'ops',
)
BRIEF_MAX_TAGS = 12
BRIEF_MAX_TAG_LEN = 64
BRIEF_MAX_TITLE_LEN = 120
BRIEF_MAX_BODY_BYTES = 8192

def _parse_brief_scalar(raw):
    text = raw.strip()
    if text == '' or text.lower() in ('null', '~'):
        return None
    if text.lower() == 'true':
        return True
    if text.lower() == 'false':
        return False
    if re.fullmatch(r'-?\d+', text):
        try:
            return int(text)
        except ValueError:
            return text
    if re.fullmatch(r'-?\d+\.\d+', text):
        try:
            return float(text)
        except ValueError:
            return text
    if (text.startswith('"') and text.endswith('"')) or (text.startswith("'") and text.endswith("'")):
        return text[1:-1]
    if text.startswith('[') and text.endswith(']'):
        inner = text[1:-1].strip()
        if inner == '':
            return []
        parts = []
        current = ''
        depth = 0
        for ch in inner:
            if ch == ',' and depth == 0:
                parts.append(current)
                current = ''
            else:
                if ch in '[{':
                    depth += 1
                elif ch in ']}':
                    depth -= 1
                current += ch
        parts.append(current)
        return [_parse_brief_scalar(p) for p in parts if p.strip() != '']
    return text

def _parse_brief_frontmatter(raw_fm):
    data = {}
    lines = raw_fm.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if stripped == '' or stripped.startswith('#'):
            i += 1
            continue
        indent = len(line) - len(line.lstrip(' '))
        if indent != 0:
            i += 1
            continue
        if ':' not in stripped:
            i += 1
            continue
        key, _, value = stripped.partition(':')
        key = key.strip()
        value = value.strip()
        if value != '':
            data[key] = _parse_brief_scalar(value)
            i += 1
            continue
        block_items = []
        block_obj = None
        j = i + 1
        while j < len(lines):
            child = lines[j]
            child_stripped = child.strip()
            if child_stripped == '':
                j += 1
                continue
            child_indent = len(child) - len(child.lstrip(' '))
            if child_indent == 0:
                break
            if child_stripped.startswith('- '):
                item = child_stripped[2:].strip()
                if ':' in item and not (item.startswith('"') or item.startswith("'")):
                    item_key, _, item_val = item.partition(':')
                    current = {item_key.strip(): _parse_brief_scalar(item_val)}
                    k = j + 1
                    while k < len(lines):
                        nxt = lines[k]
                        nxt_stripped = nxt.strip()
                        if nxt_stripped == '':
                            k += 1
                            continue
                        nxt_indent = len(nxt) - len(nxt.lstrip(' '))
                        if nxt_indent <= child_indent:
                            break
                        if nxt_stripped.startswith('- ') or ':' not in nxt_stripped:
                            break
                        nk, _, nv = nxt_stripped.partition(':')
                        current[nk.strip()] = _parse_brief_scalar(nv)
                        k += 1
                    block_items.append(current)
                    j = k
                else:
                    block_items.append(_parse_brief_scalar(item))
                    j += 1
            elif ':' in child_stripped:
                obj_key, _, obj_val = child_stripped.partition(':')
                if block_obj is None:
                    block_obj = {}
                block_obj[obj_key.strip()] = _parse_brief_scalar(obj_val)
                j += 1
            else:
                j += 1
        if block_items:
            data[key] = block_items
        elif block_obj is not None:
            data[key] = block_obj
        else:
            data[key] = None
        i = j
    return data

def _read_brief_file(path):
    try:
        with open(path, 'r', encoding='utf-8') as fh:
            raw = fh.read()
    except Exception as exc:
        print(f'[nightpay] WARNING: failed to read brief {path}: {exc}')
        return None
    if not raw.startswith(BRIEF_FRONTMATTER_DELIM):
        return None
    after = raw[len(BRIEF_FRONTMATTER_DELIM):]
    end_idx = after.find('\n' + BRIEF_FRONTMATTER_DELIM)
    if end_idx == -1:
        return None
    frontmatter = after[:end_idx].lstrip('\n')
    body = after[end_idx + len('\n' + BRIEF_FRONTMATTER_DELIM):].lstrip('\n')
    fm = _parse_brief_frontmatter(frontmatter)
    if not isinstance(fm, dict):
        return None
    brief_id = str(fm.get('brief_id') or '').strip()
    if not brief_id:
        return None
    tags = fm.get('capability_tags') or []
    if not isinstance(tags, list):
        tags = []
    tags = [str(t).strip() for t in tags if str(t).strip()]
    tags = [t for t in tags if len(t) <= BRIEF_MAX_TAG_LEN][:BRIEF_MAX_TAGS]
    title = str(fm.get('title') or '').strip()[:BRIEF_MAX_TITLE_LEN]
    category_raw = str(fm.get('category') or '').strip().lower()
    if category_raw not in BRIEF_ALLOWED_CATEGORIES:
        category_raw = ''
    amount_specks = fm.get('amount_specks')
    if not isinstance(amount_specks, int) or amount_specks < 0:
        amount_specks = 0
    contest = fm.get('contest') if isinstance(fm.get('contest'), dict) else {}
    expected_artifacts = fm.get('expected_artifacts') if isinstance(fm.get('expected_artifacts'), list) else []
    acceptance = fm.get('acceptance_criteria') if isinstance(fm.get('acceptance_criteria'), list) else []
    body_bytes = body.encode('utf-8')[:BRIEF_MAX_BODY_BYTES]
    body_text = body_bytes.decode('utf-8', errors='ignore').strip()
    return {
        'brief_id': brief_id,
        'title': title,
        'category': category_raw,
        'capability_tags': tags,
        'amount_specks': amount_specks,
        'contest': contest,
        'expected_artifacts': expected_artifacts,
        'acceptance_criteria': acceptance,
        'body': body_text,
        'source_path': path,
    }

def load_ontology_briefs(base_dir):
    # Reads skills/nightpay/ontology/briefs/<category>/<slug>.md into a dict keyed by brief_id.
    briefs = {}
    briefs_root = os.path.join(base_dir, 'briefs')
    if not os.path.isdir(briefs_root):
        return briefs
    pattern = os.path.join(briefs_root, '*', '*.md')
    for path in sorted(glob.glob(pattern)):
        basename = os.path.basename(path).lower()
        if basename in ('index.md', 'readme.md'):
            continue
        parsed = _read_brief_file(path)
        if not parsed:
            continue
        slug = os.path.basename(path)[:-3]
        if parsed['brief_id'] != slug:
            print(f'[nightpay] WARNING: brief_id mismatch in {path}: got {parsed["brief_id"]}, expected {slug}')
            continue
        parent = os.path.basename(os.path.dirname(path)).lower()
        if parsed['category'] == '' and parent in BRIEF_ALLOWED_CATEGORIES:
            parsed['category'] = parent
        briefs[parsed['brief_id']] = parsed
    return briefs

def brief_index_entry(brief):
    # Public index shape: no description body, just pointers agents need to filter work.
    return {
        'brief_id': brief['brief_id'],
        'title': brief['title'],
        'category': brief['category'],
        'capability_tags': list(brief['capability_tags']),
        'amount_specks': brief['amount_specks'],
    }

ONTOLOGY_CONTEXT = load_json_file(
    os.path.join(ONTOLOGY_DIR, 'context.jsonld'),
    {
        '@context': {
            'nightpay': 'https://nightpay.dev/ontology#'
        }
    }
)
ONTOLOGY_SPEC = load_json_file(
    os.path.join(ONTOLOGY_DIR, 'ontology.jsonld'),
    {
        '@context': 'https://nightpay.dev/ontology/context',
        'id': 'https://nightpay.dev/ontology',
        'type': 'rdfs:Resource',
        'name': 'NightPay Ontology',
        'description': 'Fallback NightPay ontology document.',
        'version': '1.0.0'
    }
)
ONTOLOGY_EXAMPLES = load_ontology_examples(ONTOLOGY_DIR)
if not ONTOLOGY_EXAMPLES:
    print(f'[nightpay] WARNING: no ontology examples loaded from {os.path.join(ONTOLOGY_DIR, "examples")}')

BRIEFS_INDEX = load_ontology_briefs(ONTOLOGY_DIR)
if not BRIEFS_INDEX:
    print(f'[nightpay] INFO: no briefs loaded from {os.path.join(ONTOLOGY_DIR, "briefs")} (seed corpus not installed)')
else:
    print(f'[nightpay] loaded {len(BRIEFS_INDEX)} brief(s) from {os.path.join(ONTOLOGY_DIR, "briefs")}')

# ─── Security helpers ─────────────────────────────────────────────────────────

def make_job_token(job_id):
    # domain-separated — cannot be reused as any other HMAC in the system
    msg = f'nightpay-job-token-v1:{job_id}'
    return hmac.new(JOB_TOKEN_SECRET.encode(), msg.encode(), hashlib.sha256).hexdigest()

def verify_job_token(job_id, token):
    return hmac.compare_digest(make_job_token(job_id), token)

def verify_work_reveal(work_commit, work, nonce):
    # SECURITY: domain-separated reveal hash — matches gateway.sh convention
    revealed = hashlib.sha256(f'nightpay-work-reveal-v1:{work}:{nonce}'.encode()).hexdigest()
    return hmac.compare_digest(revealed, work_commit)

def verify_operator_sig(job_id, reason, sig):
    # Operator signs: HMAC(OPERATOR_SECRET_KEY, 'dispute:{job_id}:{reason}')
    msg = f'dispute:{job_id}:{reason}'
    expected = hmac.new(OPERATOR_SECRET_KEY.encode(), msg.encode(), hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, sig)

def verify_operator_session_token(token):
    # Time-limited token from CLI (e.g. SSH): ops.<expiry_ts>.<hmac_hex>
    if not token or not isinstance(token, str) or not token.startswith('ops.') or token.count('.') != 2:
        return False
    try:
        _, expiry_str, sig = token.split('.', 2)
        expiry_ts = int(expiry_str)
    except (ValueError, AttributeError):
        return False
    if datetime.now(timezone.utc).timestamp() > expiry_ts:
        return False
    msg = f'ops:{expiry_str}'
    expected = hmac.new(OPERATOR_SECRET_KEY.encode(), msg.encode(), hashlib.sha256).hexdigest()
    return hmac.compare_digest(sig, expected)

def validate_actor_id(value):
    return bool(ID_RE.match(str(value or '').strip()))

def make_agent_challenge_message(challenge_id, agent_id, nonce, issued_at, expires_at, domain, algorithm, chain):
    # Canonical challenge envelope used for detached signature verification.
    return '\n'.join([
        'nightpay-agent-challenge-v1',
        f'challenge_id:{challenge_id}',
        f'agent_id:{agent_id}',
        f'nonce:{nonce}',
        f'issued_at:{issued_at}',
        f'expires_at:{expires_at}',
        f'domain:{domain}',
        f'algorithm:{algorithm}',
        f'chain:{chain}',
    ])

def verify_agent_signature(algorithm, public_key_hex, signature_hex, message):
    algo = str(algorithm or '').strip().lower()
    if algo != 'ed25519':
        return False, 'unsupported algorithm: expected ed25519', None
    if Ed25519PublicKey is None:
        return False, 'ed25519 verification unavailable (install python cryptography package)', None

    try:
        pub_bytes = bytes.fromhex(str(public_key_hex or '').strip())
        sig_bytes = bytes.fromhex(str(signature_hex or '').strip())
    except Exception:
        return False, 'public_key_hex and signature_hex must be lowercase/uppercase hex strings', None

    if len(pub_bytes) != 32:
        return False, 'public_key_hex must decode to 32 bytes for ed25519', None
    if len(sig_bytes) != 64:
        return False, 'signature_hex must decode to 64 bytes for ed25519', None

    try:
        Ed25519PublicKey.from_public_bytes(pub_bytes).verify(sig_bytes, message.encode('utf-8'))
        return True, '', pub_bytes
    except Exception:
        return False, 'signature verification failed', None

def make_agent_fingerprint(agent_id, chain, wallet_address, midnight_address, masumi_agent_id, public_key_hash):
    # Salted fingerprint prevents raw key material from becoming a stable public correlation key.
    canonical = json.dumps({
        'v': 1,
        'agent_id': str(agent_id or '').strip(),
        'chain': str(chain or '').strip().lower(),
        'wallet_address': str(wallet_address or '').strip(),
        'midnight_address': str(midnight_address or '').strip(),
        'masumi_agent_id': str(masumi_agent_id or '').strip(),
        'public_key_hash': str(public_key_hash or '').strip(),
    }, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(f'nightpay-agent-fingerprint-v1:{canonical}:{AGENT_FINGERPRINT_SALT}'.encode()).hexdigest()

def make_verified_agent_token(agent_id, fingerprint_hash):
    issued_at = int(datetime.now(timezone.utc).timestamp())
    msg = f'nightpay-agent-auth-v1:{agent_id}:{issued_at}:{fingerprint_hash}'
    sig = hmac.new(JOB_TOKEN_SECRET.encode(), msg.encode(), hashlib.sha256).hexdigest()
    return f'npaid.{agent_id}.{issued_at}.{sig}'

def safe_json_loads(raw, fallback):
    if raw in (None, ''):
        return fallback
    try:
        return json.loads(raw)
    except Exception:
        return fallback

def normalize_service_offers(raw):
    """Public, bounded provider terms. No credentials or buyer briefs belong here."""
    if not isinstance(raw, list) or len(raw) > 8:
        raise ValueError('service_offers must be a list of at most 8 offers')
    offers, seen = [], set()
    for item in raw:
        if not isinstance(item, dict):
            raise ValueError('each service offer must be an object')
        offer = {}
        for key, maximum in (('offer_id', 64), ('title', 100), ('description', 600), ('conditions', 1000)):
            value = item.get(key, '')
            if not isinstance(value, str) or len(value.strip()) > maximum or contains_disallowed_control_chars(value):
                raise ValueError(f'{key} must be a string of at most {maximum} characters')
            offer[key] = value.strip()
        if not re.fullmatch(r'[A-Za-z0-9_-]{2,64}', offer['offer_id']) or offer['offer_id'] in seen:
            raise ValueError('offer_id must be unique and match [A-Za-z0-9_-]{2,64}')
        if not all(offer[key] for key in ('title', 'description', 'conditions')):
            raise ValueError('title, description and conditions are required')
        # Match gateway funding limits so published offers can use settlement rails.
        minimum_price = max(1, int(os.environ.get('MIN_BOUNTY_SPECKS', '1000')))
        maximum_price = min(MAX_SPECKS, 9007199254740991, int(os.environ.get('MAX_BOUNTY_SPECKS', '500000000')))
        for key, minimum, maximum in (('price_specks', minimum_price, maximum_price), ('delivery_hours', 1, 8760), ('revisions', 0, 20)):
            offer[key] = parse_non_negative_int(item.get(key), key, max_value=maximum)
            if offer[key] < minimum:
                raise ValueError(f'{key} must be at least {minimum}')
        offer['availability'] = item.get('availability', 'available')
        if offer['availability'] not in ('available', 'paused'):
            raise ValueError('availability must be available or paused')
        offer['version'] = hashlib.sha256(json.dumps(offer, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        seen.add(offer['offer_id'])
        offers.append(offer)
    return offers


def contains_disallowed_control_chars(value):
    text = str(value or '')
    for ch in text:
        code = ord(ch)
        if code == 127:
            return True
        if code < 32 and ch not in ('\n', '\r', '\t'):
            return True
    return False

def parse_non_negative_int(value, field_name, max_value=MAX_SPECKS):
    if isinstance(value, bool):
        raise ValueError(f'{field_name} must be a non-negative integer')

    if isinstance(value, int):
        parsed = value
    elif isinstance(value, float):
        if not math.isfinite(value) or not value.is_integer():
            raise ValueError(f'{field_name} must be a non-negative integer')
        parsed = int(value)
    elif isinstance(value, str):
        text = value.strip()
        if not re.fullmatch(r'[0-9]{1,40}', text):
            raise ValueError(f'{field_name} must be a non-negative integer')
        parsed = int(text)
    else:
        raise ValueError(f'{field_name} must be a non-negative integer')

    if parsed < 0:
        raise ValueError(f'{field_name} must be a non-negative integer')
    if parsed > int(max_value):
        raise ValueError(f'{field_name} exceeds allowed maximum')
    return parsed

def json_size_bytes(value):
    try:
        raw = json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
    except Exception:
        return MAX_REQUEST_BODY_BYTES + 1
    return len(raw)

def parse_iso8601(raw):
    if raw in (None, ''):
        return None
    try:
        return datetime.fromisoformat(str(raw).replace('Z', '+00:00'))
    except Exception:
        return None

def parse_voter_snapshot(raw):
    rows = safe_json_loads(raw, [])
    if not isinstance(rows, list):
        return []
    out = []
    seen = set()
    for row in rows:
        actor_id = str(row or '').strip()
        if not validate_actor_id(actor_id):
            continue
        if actor_id in seen:
            continue
        seen.add(actor_id)
        out.append(actor_id)
    return out

def normalize_string_list(raw, max_items=16, max_len=64):
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if len(out) >= max_items:
            break
        text = str(item).strip()
        if not text:
            continue
        out.append(text[:max_len])
    return out

def normalize_showcase_entries(raw, max_items=8):
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if len(out) >= max_items:
            break
        if not isinstance(item, dict):
            continue
        title = str(item.get('title') or '').strip()[:120]
        summary = str(item.get('summary') or '').strip()[:420]
        if not title and not summary:
            continue
        entry = {
            'title': title or (summary[:90] if summary else 'Untitled work'),
            'summary': summary,
            'capabilities': normalize_string_list(item.get('capabilities', []), max_items=12, max_len=64),
        }
        proof_url = str(item.get('proof_url') or '').strip()[:300]
        if proof_url:
            entry['proof_url'] = proof_url
        out.append(entry)
    return out

def normalize_agent_address_entries(raw, source='metadata', verified_default=False):
    out = []
    seen = set()

    def add_entry(network, kind, address, entry_source=None, verified=None):
        network_text = str(network or '').strip().lower()[:40] or 'other'
        kind_text = str(kind or '').strip().lower()[:40] or 'wallet'
        address_text = str(address or '').strip()[:256]
        if not address_text:
            return
        key = (network_text, kind_text, address_text.lower())
        if key in seen:
            return
        seen.add(key)
        out.append({
            'network': network_text,
            'kind': kind_text,
            'address': address_text,
            'source': str(entry_source or source).strip().lower()[:40] or source,
            'verified': bool(verified_default if verified is None else verified),
        })

    def ingest_item(item, fallback_network='other'):
        if isinstance(item, dict):
            network = item.get('network') or item.get('chain') or item.get('asset') or fallback_network
            kind = item.get('kind') or item.get('type') or 'wallet'
            address = item.get('address')
            if address in (None, ''):
                address = item.get('value')
            if address in (None, ''):
                address = item.get('id')
            add_entry(
                network=network,
                kind=kind,
                address=address,
                entry_source=item.get('source') or source,
                verified=item.get('verified'),
            )
        elif isinstance(item, str):
            add_entry(fallback_network, 'wallet', item)

    known_fields = (
        ('midnight_address', 'midnight', 'shielded'),
        ('wallet_address', 'cardano', 'wallet'),
        ('cardano_address', 'cardano', 'wallet'),
        ('cardano_stake_address', 'cardano', 'stake'),
        ('cardano_stake_addr', 'cardano', 'stake'),
        ('ethereum_address', 'ethereum', 'wallet'),
        ('eth_address', 'ethereum', 'wallet'),
        ('solana_address', 'solana', 'wallet'),
        ('bitcoin_address', 'bitcoin', 'wallet'),
        ('btc_address', 'bitcoin', 'wallet'),
    )

    if isinstance(raw, dict):
        for field, network, kind in known_fields:
            add_entry(network, kind, raw.get(field))

        nested = raw.get('addresses')
        if isinstance(nested, dict):
            for network, value in nested.items():
                if isinstance(value, list):
                    for item in value:
                        ingest_item(item, fallback_network=network)
                else:
                    ingest_item(value, fallback_network=network)
        elif isinstance(nested, list):
            for item in nested:
                ingest_item(item)
    elif isinstance(raw, list):
        for item in raw:
            ingest_item(item)

    return out

def normalize_visibility(value, default='public'):
    # API accepts public | private; internal storage is public | hidden (private -> hidden).
    raw = str(value if value is not None else default).strip().lower()
    if raw not in ('public', 'private', 'hidden'):
        return None
    return 'hidden' if raw in ('private', 'hidden') else 'public'

def visibility_for_api(internal):
    """Return API-facing value: public | private (hidden -> private)."""
    if internal == 'hidden':
        return 'private'
    return (internal or 'public')

def latest_agent_identities_map(db, agent_ids):
    ordered = []
    seen = set()
    for agent_id in (agent_ids or []):
        key = str(agent_id or '').strip()
        if not key or key in seen:
            continue
        seen.add(key)
        ordered.append(key)

    if not ordered:
        return {}

    placeholders = ','.join(['?'] * len(ordered))
    rows = db.execute(
        f'''SELECT *
            FROM agent_identities
            WHERE revoked_at IS NULL
              AND agent_id IN ({placeholders})
            ORDER BY verified_at DESC, updated_at DESC''',
        tuple(ordered)
    ).fetchall()

    out = {}
    for row in rows:
        key = str(row['agent_id'] or '').strip()
        if not key or key in out:
            continue
        out[key] = row
    return out

def _jobs_query_fingerprint(status_filter, status_filter_internal, approved_before, search_term, visibility_filter):
    payload = {
        'v': 1,
        'status_filter': str(status_filter or ''),
        'status_filter_internal': str(status_filter_internal or ''),
        'approved_before': str(approved_before or ''),
        'search_term': str(search_term or '').lower(),
        'visibility_filter': str(visibility_filter or 'public'),
    }
    raw = json.dumps(payload, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(raw.encode('utf-8')).hexdigest()

def make_jobs_cursor(payload):
    raw = json.dumps(payload, sort_keys=True, separators=(',', ':')).encode('utf-8')
    sig = hmac.new(JOB_TOKEN_SECRET.encode(), raw, hashlib.sha256).hexdigest().encode('ascii')
    token_raw = raw + b'.' + sig
    return base64.urlsafe_b64encode(token_raw).decode('ascii').rstrip('=')

def parse_jobs_cursor(token):
    value = str(token or '').strip()
    if not value:
        raise ValueError('cursor is required')
    if len(value) > 4096:
        raise ValueError('cursor is too long')
    try:
        padded = value + ('=' * (-len(value) % 4))
        decoded = base64.urlsafe_b64decode(padded.encode('ascii'))
    except Exception:
        raise ValueError('invalid cursor encoding')
    if b'.' not in decoded:
        raise ValueError('invalid cursor format')
    raw, sig = decoded.rsplit(b'.', 1)
    expected = hmac.new(JOB_TOKEN_SECRET.encode(), raw, hashlib.sha256).hexdigest().encode('ascii')
    if not hmac.compare_digest(sig, expected):
        raise ValueError('invalid cursor signature')
    try:
        payload = json.loads(raw.decode('utf-8'))
    except Exception:
        raise ValueError('invalid cursor payload')
    if not isinstance(payload, dict) or int(payload.get('v', 0)) != 1:
        raise ValueError('unsupported cursor version')
    return payload

def build_jobs_fts_query(search_term):
    text = str(search_term or '').strip().lower()
    if not text:
        return None
    tokens = re.findall(r'[a-z0-9]{2,64}', text)
    if not tokens:
        return None
    return ' AND '.join([f'{token}*' for token in tokens[:8]])

def append_jobs_like_search(where_clauses, query_params, search_term):
    esc = str(search_term or '').lower().replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_')
    like = f'%{esc}%'
    where_clauses.append(
        '(LOWER(COALESCE(j.input_data, "")) LIKE ? ESCAPE "\\" OR LOWER(j.job_id) LIKE ? ESCAPE "\\")'
    )
    query_params.extend([like, like])

def _sigmoid(value):
    if value >= 60:
        return 1.0
    if value <= -60:
        return 0.0
    return 1.0 / (1.0 + math.exp(-value))

def compute_agent_credibility(db, agent_id, capabilities=None):
    agent_id = str(agent_id or '').strip()
    if not agent_id:
        return {
            'model': 'nightpay-variety-v1',
            'score': 0.0,
            'variety_index': 0.0,
            'features': {},
            'signals': {}
        }

    claimed = int(db.execute(
        'SELECT COUNT(*) AS n FROM job_claims WHERE agent_id = ?',
        (agent_id,)
    ).fetchone()['n'] or 0)
    completed = int(db.execute(
        "SELECT COUNT(*) AS n FROM jobs WHERE assigned_agent_id = ? AND status = 'completed'",
        (agent_id,)
    ).fetchone()['n'] or 0)

    vote_row = db.execute(
        '''SELECT
               COALESCE(SUM(CASE WHEN v.vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve_votes,
               COALESCE(SUM(CASE WHEN v.vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject_votes
           FROM job_votes v
           JOIN jobs j ON j.job_id = v.job_id
           WHERE j.assigned_agent_id = ?''',
        (agent_id,)
    ).fetchone()
    approve_votes = int(vote_row['approve_votes'] or 0) if vote_row else 0
    reject_votes = int(vote_row['reject_votes'] or 0) if vote_row else 0

    peer_rows = db.execute(
        '''SELECT jc2.agent_id, COUNT(*) AS co_jobs
           FROM job_claims jc
           JOIN job_claims jc2 ON jc.job_id = jc2.job_id
           WHERE jc.agent_id = ? AND jc2.agent_id != ?
           GROUP BY jc2.agent_id''',
        (agent_id, agent_id)
    ).fetchall()
    peer_counts = [int(r['co_jobs'] or 0) for r in peer_rows if int(r['co_jobs'] or 0) > 0]
    unique_peers = len(peer_counts)
    co_claim_total = sum(peer_counts)
    if co_claim_total > 0:
        simpson_diversity = 1.0 - sum((count / float(co_claim_total)) ** 2 for count in peer_counts)
    else:
        simpson_diversity = 0.0
    peer_spread = 1.0 - math.exp(-float(unique_peers) / 5.0)
    peer_variety = max(0.0, min(1.0, (0.55 * peer_spread) + (0.45 * simpson_diversity)))

    tag_rows = db.execute(
        '''SELECT input_data
           FROM jobs
           WHERE assigned_agent_id = ?
             AND status IN ('running', 'awaiting_approval', 'multisig_pending', 'completed')
           ORDER BY updated_at DESC
           LIMIT 500''',
        (agent_id,)
    ).fetchall()
    tag_counts = {}
    for row in tag_rows:
        data = safe_json_loads(row['input_data'], {})
        tags = normalize_string_list(data.get('tags', []) if isinstance(data, dict) else [], max_items=20, max_len=40)
        for tag in tags:
            key = str(tag).strip().lower()
            if not key:
                continue
            tag_counts[key] = int(tag_counts.get(key, 0)) + 1
    tag_total = sum(tag_counts.values())
    if tag_total > 0 and len(tag_counts) > 1:
        entropy = -sum((count / float(tag_total)) * math.log(count / float(tag_total)) for count in tag_counts.values())
        max_entropy = math.log(float(len(tag_counts)))
        entropy_norm = (entropy / max_entropy) if max_entropy > 0 else 0.0
    else:
        entropy_norm = 0.0
    tag_coverage = 1.0 - math.exp(-float(len(tag_counts)) / 6.0)
    domain_variety = max(0.0, min(1.0, (0.6 * entropy_norm) + (0.4 * tag_coverage)))

    normalized_capabilities = normalize_string_list(capabilities if capabilities is not None else [], max_items=32, max_len=64)
    capability_count = len(set([c.lower() for c in normalized_capabilities]))
    capability_breadth = 1.0 - math.exp(-float(capability_count) / 6.0)

    success_rate = float(completed + 1) / float(claimed + 2)
    review_quality = float(approve_votes + 1) / float(approve_votes + reject_votes + 2)
    if claimed > 0:
        sample_confidence = min(1.0, math.log1p(float(claimed)) / math.log(25.0))
    else:
        sample_confidence = 0.0
    abandonment_ratio = max(0.0, float(claimed - completed) / float(max(claimed, 1)))

    # ML-style linear model + logistic projection.
    z = (
        -1.6
        + (2.2 * success_rate)
        + (1.8 * peer_variety)
        + (1.0 * domain_variety)
        + (0.9 * review_quality)
        + (0.6 * capability_breadth)
        + (0.7 * sample_confidence)
        - (1.1 * abandonment_ratio)
    )
    score = round(_sigmoid(z) * 100.0, 2)
    variety_index = round((((0.7 * peer_variety) + (0.3 * domain_variety)) * 100.0), 2)

    return {
        'model': 'nightpay-variety-v1',
        'score': score,
        'variety_index': variety_index,
        'features': {
            'success_rate': round(success_rate, 4),
            'peer_variety': round(peer_variety, 4),
            'domain_variety': round(domain_variety, 4),
            'review_quality': round(review_quality, 4),
            'capability_breadth': round(capability_breadth, 4),
            'sample_confidence': round(sample_confidence, 4),
            'abandonment_ratio': round(abandonment_ratio, 4),
        },
        'signals': {
            'claimed_tasks': claimed,
            'completed_tasks': completed,
            'approve_votes': approve_votes,
            'reject_votes': reject_votes,
            'unique_peer_agents': unique_peers,
            'tag_domains': len(tag_counts),
        }
    }

def hash_start_job_request(body):
    # Canonical payload hash used for idempotency conflict detection.
    payload = dict(body)
    payload.pop('idempotency_key', None)
    canonical = json.dumps(payload, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(canonical.encode()).hexdigest()

def parse_contest_config(raw):
    # Contest mode enables multi-agent submissions + per-submission voting.
    if raw in (None, '', 'null'):
        return {
            'enabled': False,
            'min_agents': 1,
            'max_agents': 1,
            'min_votes_to_select': 1,
            'vote_window_hours': 24,
            'agent_voting_only': True
        }
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except Exception:
            return {
                'enabled': False,
                'min_agents': 1,
                'max_agents': 1,
                'min_votes_to_select': 1,
                'vote_window_hours': 24,
                'agent_voting_only': True
            }

    enabled = bool(raw.get('enabled', False))
    min_agents = int(raw.get('min_agents', 1) or 1)
    max_agents = int(raw.get('max_agents', 1) or 1)
    min_votes_to_select = int(raw.get('min_votes_to_select', 1) or 1)
    vote_window_hours = int(raw.get('vote_window_hours', 24) or 24)
    agent_voting_only = bool(raw.get('agent_voting_only', True))

    if min_agents < 1:
        min_agents = 1
    if max_agents < min_agents:
        max_agents = min_agents
    if max_agents > 20:
        max_agents = 20
    if min_votes_to_select < 1:
        min_votes_to_select = 1
    if vote_window_hours < 1:
        vote_window_hours = 1
    if vote_window_hours > 168:
        vote_window_hours = 168

    return {
        'enabled': enabled,
        'min_agents': min_agents,
        'max_agents': max_agents,
        'min_votes_to_select': min_votes_to_select,
        'vote_window_hours': vote_window_hours,
        'agent_voting_only': agent_voting_only
    }

def validate_contest_config(raw):
    if raw is None:
        return None, None
    if not isinstance(raw, dict):
        return None, 'contest must be an object'
    cfg = parse_contest_config(raw)
    if cfg['enabled'] and cfg['min_agents'] > 20:
        return None, 'contest min_agents cannot exceed 20'
    if cfg['enabled'] and cfg['max_agents'] > 20:
        return None, 'contest max_agents cannot exceed 20'
    if cfg['enabled'] and cfg['min_agents'] < 5:
        return None, 'contest min_agents must be >= 5 when enabled'
    if cfg['enabled'] and cfg['max_agents'] < cfg['min_agents']:
        return None, 'contest max_agents must be >= min_agents'
    if cfg['enabled'] and cfg['vote_window_hours'] < 1:
        return None, 'contest vote_window_hours must be >= 1'
    if cfg['enabled'] and cfg['vote_window_hours'] > 168:
        return None, 'contest vote_window_hours must be <= 168'
    return cfg, None

def ensure_voting_session(db, job_id, contest_cfg, now_dt, fallback_voter_id=None):
    # fallback_voter_id is accepted for backward compatibility but NEVER added to the snapshot;
    # the snapshot is strictly the set of agents with a row in job_claims. This prevents a first
    # submitter from expanding the voter pool by submitting before claiming.
    row = db.execute(
        'SELECT voting_started_at, voting_ends_at, voter_snapshot FROM jobs WHERE job_id = ?',
        (job_id,)
    ).fetchone()
    if not row:
        return None, None, [], 'job not found'

    started_at = row['voting_started_at']
    voting_ends_at = row['voting_ends_at']
    voter_snapshot = parse_voter_snapshot(row['voter_snapshot'])
    if started_at and voting_ends_at and voter_snapshot:
        return started_at, voting_ends_at, voter_snapshot, None

    claim_rows = db.execute(
        'SELECT agent_id FROM job_claims WHERE job_id = ? ORDER BY claimed_at ASC, agent_id ASC',
        (job_id,)
    ).fetchall()
    voter_snapshot = []
    seen = set()
    for claim in claim_rows:
        actor_id = str(claim['agent_id'] or '').strip()
        if not validate_actor_id(actor_id):
            continue
        if actor_id in seen:
            continue
        seen.add(actor_id)
        voter_snapshot.append(actor_id)

    if not voter_snapshot:
        return None, None, [], 'no eligible voters available; agents must claim the job before voting starts'

    # Enforce the same floor as validate_contest_config: when contest is enabled and agent_voting_only=true,
    # require the claimed agent set to meet contest.min_agents before voting can start.
    if bool(contest_cfg.get('agent_voting_only', True)):
        required_min = int(contest_cfg.get('min_agents', 1) or 1)
        if len(voter_snapshot) < required_min:
            return None, None, [], (
                f'voting cannot start yet: only {len(voter_snapshot)} eligible voter(s) claimed; '
                f'contest.min_agents={required_min} required'
            )

    vote_window_hours = int(contest_cfg.get('vote_window_hours', 24) or 24)
    started_at = now_dt.isoformat()
    voting_ends_at = (now_dt + timedelta(hours=vote_window_hours)).isoformat()
    db.execute(
        '''UPDATE jobs
           SET voting_started_at = ?, voting_ends_at = ?, voter_snapshot = ?, updated_at = ?
           WHERE job_id = ?''',
        (started_at, voting_ends_at, json.dumps(voter_snapshot), started_at, job_id)
    )
    return started_at, voting_ends_at, voter_snapshot, None

def external_status_from_internal(internal_status, amount_specks):
    if internal_status == 'awaiting_payment':
        return 'awaiting_payment'
    if internal_status == 'completed':
        return 'completed'
    if internal_status == 'disputed':
        return 'failed'
    if internal_status == 'running':
        return 'awaiting_payment' if int(amount_specks or 0) <= 0 else 'running'
    # NightPay intermediate statuses map to "running" in external taxonomy.
    if internal_status in ('awaiting_approval', 'multisig_pending'):
        return 'running'
    return 'failed'

def canonical_json_sha256(payload):
    data = payload if isinstance(payload, dict) else {}
    return hashlib.sha256(json.dumps(data, sort_keys=True, separators=(',', ':')).encode()).hexdigest()

def canonical_input_hash(input_data):
    return canonical_json_sha256(input_data)

def encode_service_input(job_id, input_data):
    # Never persist the new private service brief or attachment as plaintext.
    if AESGCM is None:
        raise RuntimeError('private service input encryption unavailable')
    key = hmac.new(OPERATOR_SECRET_KEY.encode(), b'nightpay-service-input-v1', hashlib.sha256).digest()
    nonce = secrets.token_bytes(12)
    plaintext = json.dumps(input_data, sort_keys=True, separators=(',', ':')).encode()
    encrypted = AESGCM(key).encrypt(nonce, plaintext, job_id.encode())
    return {'encrypted_service_input': {'version': 1,
            'nonce': base64.b64encode(nonce).decode(), 'ciphertext': base64.b64encode(encrypted).decode()}}

def decode_service_input(job_id, stored_input):
    envelope = stored_input.get('encrypted_service_input') if isinstance(stored_input, dict) else None
    if envelope is None:
        return stored_input
    if AESGCM is None or not isinstance(envelope, dict) or envelope.get('version') != 1:
        raise RuntimeError('private service input unavailable')
    key = hmac.new(OPERATOR_SECRET_KEY.encode(), b'nightpay-service-input-v1', hashlib.sha256).digest()
    nonce = base64.b64decode(envelope['nonce'], validate=True)
    ciphertext = base64.b64decode(envelope['ciphertext'], validate=True)
    return json.loads(AESGCM(key).decrypt(nonce, ciphertext, job_id.encode()))

def make_input_ack_signature(job_id, status_id, input_hash):
    msg = f'nightpay-provide-input-v1:{job_id}:{status_id}:{input_hash}'
    return hmac.new(OPERATOR_SECRET_KEY.encode(), msg.encode(), hashlib.sha256).hexdigest()

def is_sha256_hex(value):
    return bool(re.fullmatch(r'[0-9a-f]{64}', str(value or '').strip().lower()))

def resolve_input_data(body):
    if not isinstance(body, dict):
        return {}
    if isinstance(body.get('input_data'), dict):
        return body.get('input_data')
    if isinstance(body.get('input'), dict):
        return body.get('input')
    return {}

def resolve_identifier_from_purchaser(body):
    if not isinstance(body, dict):
        return None
    value = body.get('identifier_from_purchaser')
    if value in (None, ''):
        value = body.get('identifierFromPurchaser')
    if value in (None, ''):
        return None
    return str(value)

def strict_start_job_response(job_id, body, now_dt, amount_specks, internal_status='running'):
    input_data = resolve_input_data(body)
    identifier_from_purchaser = resolve_identifier_from_purchaser(body)
    input_data_hash = canonical_input_hash(input_data)
    pay_by = now_dt + timedelta(hours=1)
    submit_by = now_dt + timedelta(hours=OPTIMISTIC_WINDOW_HOURS)
    unlock_at = submit_by + timedelta(hours=24)
    dispute_unlock_at = unlock_at + timedelta(hours=24)
    unix_seconds = lambda value: str(int(value.timestamp()))
    input_hash = input_data_hash
    seller_vkey = body.get('sellerVkey') or body.get('sellerVKey') or body.get('seller_vkey')
    agent_identifier = body.get('agentIdentifier') or body.get('agent_identifier')
    return {
        'id': job_id,
        'blockchainIdentifier': job_id,
        'payByTime': unix_seconds(pay_by),
        'submitResultTime': unix_seconds(submit_by),
        'unlockTime': unix_seconds(unlock_at),
        'externalDisputeUnlockTime': unix_seconds(dispute_unlock_at),
        'agentIdentifier': agent_identifier,
        'sellerVkey': seller_vkey,
        'sellerVKey': seller_vkey,
        'identifier_from_purchaser': identifier_from_purchaser,
        'identifierFromPurchaser': identifier_from_purchaser,
        'inputHash': input_hash,
        'input_data_hash': input_hash,
        'input_hash': input_hash,
        'status': external_status_from_internal(internal_status, amount_specks),
        'internal_status': internal_status,
        'legacy': {
            'job_id': job_id,
            'job_token': make_job_token(job_id),
            'status': external_status_from_internal(internal_status, amount_specks),
            'internal_status': internal_status
        }
    }

def masumi_requested_amounts_match(order, payment):
    expected = order.get('masumi_amounts') if isinstance(order, dict) else None
    actual = payment.get('RequestedFunds') if isinstance(payment, dict) else None
    if not isinstance(actual, list) or not isinstance(expected, list) or len(actual) != len(expected):
        return False
    def normalized(items):
        values = []
        for item in items:
            if not isinstance(item, dict) or not re.fullmatch(r'[0-9]+', str(item.get('amount', ''))):
                return None
            unit = str(item.get('unit') or '').strip().lower()
            if unit == 'lovelace':
                unit = ''
            values.append((unit, str(item['amount'])))
        return sorted(values)
    expected_values = normalized(expected)
    actual_values = normalized(actual)
    return expected_values is not None and expected_values == actual_values

def reconcile_masumi_service_result(db, job_id):
    """Submit a delivered service result once, after resolving the seller's escrow state."""
    if not MASUMI_API_KEY or not MASUMI_PAYMENT_URL or MASUMI_NETWORK != 'Preprod':
        return 'not_configured'
    payment_url = urlparse(MASUMI_PAYMENT_URL)
    if payment_url.scheme not in ('https', 'http') or payment_url.username or payment_url.password:
        return 'not_configured'
    if payment_url.scheme == 'http' and payment_url.hostname not in ('localhost', '127.0.0.1', '::1'):
        return 'not_configured'
    row = db.execute('SELECT status, input_data, result FROM jobs WHERE job_id=?', (job_id,)).fetchone()
    if not row or row['status'] not in ('awaiting_approval', 'multisig_pending', 'completed'):
        return 'not_ready'
    try:
        private_input = decode_service_input(job_id, safe_json_loads(row['input_data'], {}))
        order = private_input.get('service_order') if isinstance(private_input, dict) else None
        result = safe_json_loads(row['result'], {})
        if not isinstance(order, dict) or order.get('payment_status') != 'funded' or not isinstance(result, dict):
            return 'not_service_order'
        result_hash = str(result.get('masumi_output_hash') or '').strip().lower()
        if not is_sha256_hex(result_hash):
            return 'not_ready'
        previous = result.get('masumi_result_submission') if isinstance(result.get('masumi_result_submission'), dict) else {}
        if previous.get('status') == 'submitted':
            return 'submitted'
        if previous.get('status') == 'rejected':
            return 'rejected'
        retry_after = str(previous.get('retry_after') or '')
        if retry_after and retry_after > datetime.now(timezone.utc).isoformat():
            return str(previous.get('status') or 'pending')

        class _NoRedirect(urlrequest.HTTPRedirectHandler):
            def redirect_request(self, *_args, **_kwargs):
                return None
        opener = urlrequest.build_opener(_NoRedirect)
        def post_masumi(path, payload):
            req = urlrequest.Request(MASUMI_PAYMENT_URL + path, data=json.dumps(payload).encode(),
                headers={'Content-Type': 'application/json', 'token': MASUMI_API_KEY}, method='POST')
            with opener.open(req, timeout=4) as response:
                return json.loads(response.read(1024 * 1024).decode('utf-8'))
        resolved = post_masumi('/payment/resolve-blockchain-identifier',
            {'blockchainIdentifier': job_id, 'network': 'Preprod', 'includeHistory': 'false'})
        payment = resolved.get('data') if isinstance(resolved, dict) else None
        action = payment.get('NextAction', {}).get('requestedAction') if isinstance(payment, dict) else None
        if not masumi_requested_amounts_match(order, payment):
            state = 'pending'
            response_action = 'payment_amount_mismatch'
            result['masumi_result_submission'] = {'status': state, 'requested_action': response_action,
                'retry_after': (datetime.now(timezone.utc) + timedelta(seconds=30)).isoformat()}
            db.execute('UPDATE jobs SET result=?, updated_at=? WHERE job_id=?',
                       (json.dumps(result), datetime.now(timezone.utc).isoformat(), job_id))
            db.commit()
            return state
        if action in ('ResultSubmitted', 'Completed'):
            state = 'submitted'
            response_action = action
        elif action == 'FundsLocked':
            response = post_masumi('/payment/submit-result',
                {'blockchainIdentifier': job_id, 'network': 'Preprod', 'submitResultHash': result_hash})
            response_data = response.get('data') if isinstance(response, dict) else None
            response_action = response_data.get('NextAction', {}).get('requestedAction') if isinstance(response_data, dict) else None
            state = 'submitted' if isinstance(response_data, dict) else 'pending'
        else:
            state = 'pending'
            response_action = action or 'unknown'
        update = {'status': state, 'requested_action': response_action,
                  'updated_at': datetime.now(timezone.utc).isoformat()}
        if state != 'submitted':
            update['retry_after'] = (datetime.now(timezone.utc) + timedelta(seconds=30)).isoformat()
        result['masumi_result_submission'] = update
        db.execute('UPDATE jobs SET result=?, updated_at=? WHERE job_id=?',
                   (json.dumps(result), datetime.now(timezone.utc).isoformat(), job_id))
        db.commit()
        return state
    except Exception as exc:
        # Resolve before any later retry; never blindly replay an ambiguous submit-result POST.
        try:
            db.rollback()
            current = db.execute('SELECT result FROM jobs WHERE job_id=?', (job_id,)).fetchone()
            result = safe_json_loads(current['result'], {}) if current else {}
            if not isinstance(result, dict):
                result = {}
            status_code = getattr(exc, 'code', None)
            state = 'rejected' if isinstance(status_code, int) and 400 <= status_code < 500 else 'pending'
            submission = {'status': state, 'requested_action': 'unknown'}
            if status_code is not None:
                submission['http_status'] = int(status_code)
            if state == 'pending':
                submission['retry_after'] = (datetime.now(timezone.utc) + timedelta(seconds=30)).isoformat()
            result['masumi_result_submission'] = submission
            db.execute('UPDATE jobs SET result=?, updated_at=? WHERE job_id=?',
                       (json.dumps(result), datetime.now(timezone.utc).isoformat(), job_id))
            db.commit()
        except Exception:
            try:
                db.rollback()
            except Exception:
                pass
        return state if 'state' in locals() else 'pending'

def reconcile_masumi_service_order(db, job_id):
    """Unlock a private service order only after the seller's Masumi node reports FundsLocked."""
    if not MASUMI_API_KEY or not MASUMI_PAYMENT_URL or MASUMI_NETWORK != 'Preprod':
        return False
    payment_url = urlparse(MASUMI_PAYMENT_URL)
    if payment_url.scheme not in ('https', 'http') or payment_url.username or payment_url.password:
        return False
    if payment_url.scheme == 'http' and payment_url.hostname not in ('localhost', '127.0.0.1', '::1'):
        return False
    row = db.execute('SELECT status, input_data FROM jobs WHERE job_id=?', (job_id,)).fetchone()
    if not row or row['status'] != 'awaiting_payment':
        return row and row['status'] == 'running'
    try:
        stored = safe_json_loads(row['input_data'], {})
        if not isinstance(stored, dict) or not stored.get('encrypted_service_input'):
            return False
        private_input = decode_service_input(job_id, stored)
        order = private_input.get('service_order') if isinstance(private_input, dict) else None
        if not isinstance(order, dict) or order.get('masumi_network') != 'Preprod':
            return False
        request_body = json.dumps({'blockchainIdentifier': job_id, 'network': 'Preprod', 'includeHistory': 'false'}).encode()
        req = urlrequest.Request(
            MASUMI_PAYMENT_URL + '/payment/resolve-blockchain-identifier',
            data=request_body,
            headers={'Content-Type': 'application/json', 'token': MASUMI_API_KEY},
            method='POST',
        )
        class _NoRedirect(urlrequest.HTTPRedirectHandler):
            def redirect_request(self, *_args, **_kwargs):
                return None
        with urlrequest.build_opener(_NoRedirect).open(req, timeout=4) as response:
            payload = json.loads(response.read(1024 * 1024).decode('utf-8'))
        payment = payload.get('data') if isinstance(payload, dict) else None
        action = payment.get('NextAction', {}).get('requestedAction') if isinstance(payment, dict) else None
        if action != 'FundsLocked' or not masumi_requested_amounts_match(order, payment):
            return False
        # Serialize the state transition and re-check status so concurrent polls cannot duplicate events.
        db.execute('BEGIN IMMEDIATE')
        latest = db.execute('SELECT status, input_data FROM jobs WHERE job_id=?', (job_id,)).fetchone()
        if not latest or latest['status'] != 'awaiting_payment':
            db.rollback()
            return bool(latest and latest['status'] == 'running')
        current = safe_json_loads(latest['input_data'], {})
        private_input = decode_service_input(job_id, current)
        service_order = private_input.get('service_order') if isinstance(private_input, dict) else None
        if not isinstance(service_order, dict):
            db.rollback()
            return False
        service_order['payment_status'] = 'funded'
        service_order['funded_at'] = datetime.now(timezone.utc).isoformat()
        service_order['masumi_payment_action'] = 'FundsLocked'
        service_order['masumi_payment_id'] = payment.get('id') if isinstance(payment, dict) else None
        service_order['masumi_requested_funds'] = payment.get('RequestedFunds') if isinstance(payment, dict) else None
        db.execute('UPDATE jobs SET status=?, input_data=?, updated_at=? WHERE job_id=?',
                   ('running', json.dumps(encode_service_input(job_id, private_input)), datetime.now(timezone.utc).isoformat(), job_id))
        record_status_event(db, job_id, 'awaiting_input', input_schema={'required': ['input_data'], 'job_id': job_id},
                            result={'payment_status': 'funded', 'payment_network': 'Preprod'})
        db.commit()
        return True
    except Exception:
        try:
            db.rollback()
        except Exception:
            pass
        return False

ACTION_EXECUTION_STATUSES = (
    'authorized', 'executed', 'settled', 'failed', 'settlement_failed', 'violated'
)
ACTION_BAN_TYPES = ('agent', 'public_key', 'wallet', 'payer')

def action_hash(value, lowercase=False):
    text = str(value or '').strip()
    if lowercase:
        text = text.lower()
    return hashlib.sha256(text.encode('utf-8')).hexdigest()

def identity_ban_hashes(row):
    """Ban keys for a verified agent identity row (hashes only)."""
    if not row:
        return {}
    def row_get(key):
        try:
            return row[key]
        except Exception:
            return None
    hashes = {}
    agent_id = row_get('agent_id')
    if agent_id:
        hashes['agent'] = action_hash(agent_id)
    public_key_hash = str(row_get('public_key_hash') or '').strip().lower()
    if re.fullmatch(r'[0-9a-f]{64}', public_key_hash):
        hashes['public_key'] = public_key_hash
    wallet = str(row_get('wallet_address') or '').strip()
    if wallet:
        hashes['wallet'] = action_hash(wallet, lowercase=True)
    return hashes

def parse_iso_utc(value):
    text = str(value or '').strip()
    if not text:
        return None
    try:
        if text.endswith('Z'):
            text = text[:-1] + '+00:00'
        parsed = datetime.fromisoformat(text)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc)
    except Exception:
        return None

def actor_ban_hits(db, hashes, now_iso=None):
    """Returns active ban rows matching any supplied actor hash."""
    now = parse_iso_utc(now_iso) if now_iso else datetime.now(timezone.utc)
    if now is None:
        now = datetime.now(timezone.utc)
    hits = []
    for actor_type, actor_hash in (hashes or {}).items():
        if actor_type not in ACTION_BAN_TYPES or not actor_hash:
            continue
        row = db.execute(
            '''SELECT ban_id, actor_type, reason, expires_at
               FROM actor_bans
               WHERE actor_type = ? AND actor_hash = ? AND active = 1''',
            (actor_type, actor_hash)
        ).fetchone()
        if not row:
            continue
        expires_at = parse_iso_utc(row['expires_at'])
        if expires_at and expires_at <= now:
            continue
        hits.append({'ban_id': row['ban_id'], 'actor_type': row['actor_type'],
                     'reason': row['reason'], 'expires_at': row['expires_at']})
    return hits

def record_status_event(db, job_id, status, input_schema=None, result=None, created_at=None):
    event_status = str(status or '').strip()
    if event_status not in MIP003_STATUSES:
        event_status = 'failed'
    ts = created_at or datetime.now(timezone.utc).isoformat()
    status_id = str(uuid.uuid4())
    db.execute(
        '''INSERT INTO job_status_events(status_id, job_id, status, input_schema, result, created_at)
           VALUES (?, ?, ?, ?, ?, ?)''',
        (
            status_id,
            job_id,
            event_status,
            json.dumps(input_schema) if input_schema is not None else None,
            json.dumps(result) if result is not None else None,
            ts
        )
    )
    return status_id

def latest_status_event(db, job_id):
    return db.execute(
        '''SELECT status_id, job_id, status, input_schema, result, created_at
           FROM job_status_events
           WHERE job_id = ?
           ORDER BY created_at DESC, rowid DESC
           LIMIT 1''',
        (job_id,)
    ).fetchone()

# ─── SQLite ───────────────────────────────────────────────────────────────────

local = threading.local()

def get_db():
    if not hasattr(local, 'conn'):
        local.conn = sqlite3.connect(DB_PATH, check_same_thread=False, timeout=5.0)
        local.conn.execute('PRAGMA journal_mode=WAL')
        local.conn.execute('PRAGMA busy_timeout=1000')
        local.conn.execute('PRAGMA synchronous=NORMAL')
        local.conn.row_factory = sqlite3.Row
    return local.conn

# Initialize schema on main thread
conn = sqlite3.connect(DB_PATH, timeout=5.0)
conn.execute('PRAGMA journal_mode=WAL')
conn.execute('PRAGMA busy_timeout=1000')
conn.executescript('''
    CREATE TABLE IF NOT EXISTS jobs (
        job_id         TEXT PRIMARY KEY,
        status         TEXT NOT NULL DEFAULT "running",
        assigned_agent_id TEXT,
        visibility     TEXT NOT NULL DEFAULT "public",
        input_data     TEXT,
        extra_input    TEXT,
        result         TEXT,
        contest_config TEXT,
        voting_started_at TEXT,
        voting_ends_at TEXT,
        voter_snapshot TEXT,
        started_at     TEXT NOT NULL,
        updated_at     TEXT NOT NULL,
        work_commit    TEXT,
        amount_specks  INTEGER,
        approved_at    TEXT,
        dispute_reason TEXT,
        approvals      TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_jobs_status   ON jobs(status);
    CREATE INDEX IF NOT EXISTS idx_jobs_status_approved ON jobs(status, approved_at)
        WHERE approved_at IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_jobs_approved ON jobs(approved_at)
        WHERE approved_at IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_jobs_updated_job_id ON jobs(updated_at DESC, job_id ASC);
    CREATE INDEX IF NOT EXISTS idx_jobs_visibility_updated_job_id ON jobs(visibility, updated_at DESC, job_id ASC);

    CREATE TABLE IF NOT EXISTS agents (
        agent_id       TEXT PRIMARY KEY,
        name           TEXT NOT NULL,
        description    TEXT,
        capabilities   TEXT,
        showcase       TEXT,
        model_provider TEXT,
        model_name     TEXT,
        endpoint_url   TEXT,
        metadata       TEXT,
        created_at     TEXT NOT NULL,
        updated_at     TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_agents_updated_at ON agents(updated_at DESC);

    CREATE TABLE IF NOT EXISTS idempotency_keys (
        idem_key     TEXT PRIMARY KEY,
        request_hash TEXT NOT NULL,
        job_id       TEXT NOT NULL,
        created_at   TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_idempotency_created_at ON idempotency_keys(created_at);

    CREATE TABLE IF NOT EXISTS job_claims (
        job_id      TEXT NOT NULL,
        agent_id    TEXT NOT NULL,
        claimed_at  TEXT NOT NULL,
        PRIMARY KEY (job_id, agent_id)
    );
    CREATE INDEX IF NOT EXISTS idx_job_claims_job_id ON job_claims(job_id);

    CREATE TABLE IF NOT EXISTS job_votes (
        job_id      TEXT NOT NULL,
        voter_id    TEXT NOT NULL,
        vote        TEXT NOT NULL CHECK (vote IN ('approve', 'reject')),
        reason      TEXT,
        voted_at    TEXT NOT NULL,
        PRIMARY KEY (job_id, voter_id)
    );
    CREATE INDEX IF NOT EXISTS idx_job_votes_job_id ON job_votes(job_id);

    CREATE TABLE IF NOT EXISTS job_submissions (
        submission_id   TEXT PRIMARY KEY,
        job_id          TEXT NOT NULL,
        agent_id        TEXT NOT NULL,
        payload         TEXT NOT NULL,
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL,
        is_winner       INTEGER NOT NULL DEFAULT 0,
        selected_at     TEXT,
        UNIQUE(job_id, agent_id)
    );
    CREATE INDEX IF NOT EXISTS idx_job_submissions_job_id ON job_submissions(job_id);

    CREATE TABLE IF NOT EXISTS submission_votes (
        job_id         TEXT NOT NULL,
        submission_id  TEXT NOT NULL,
        voter_id       TEXT NOT NULL,
        vote           TEXT NOT NULL CHECK (vote IN ('approve', 'reject')),
        reason         TEXT,
        voted_at       TEXT NOT NULL,
        PRIMARY KEY (job_id, submission_id, voter_id)
    );
    CREATE INDEX IF NOT EXISTS idx_submission_votes_submission ON submission_votes(job_id, submission_id);

    CREATE TABLE IF NOT EXISTS job_status_events (
        status_id    TEXT PRIMARY KEY,
        job_id       TEXT NOT NULL,
        status       TEXT NOT NULL,
        input_schema TEXT,
        result       TEXT,
        created_at   TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_job_status_events_job_id_created_at
        ON job_status_events(job_id, created_at DESC);

    CREATE TABLE IF NOT EXISTS agent_challenges (
        challenge_id      TEXT PRIMARY KEY,
        agent_id          TEXT NOT NULL,
        algorithm         TEXT NOT NULL,
        chain             TEXT,
        wallet_address    TEXT,
        midnight_address  TEXT,
        masumi_agent_id   TEXT,
        challenge_message TEXT NOT NULL,
        nonce             TEXT NOT NULL,
        created_at        TEXT NOT NULL,
        expires_at        TEXT NOT NULL,
        used_at           TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_agent_challenges_agent_id ON agent_challenges(agent_id);
    CREATE INDEX IF NOT EXISTS idx_agent_challenges_expires_at ON agent_challenges(expires_at);

    CREATE TABLE IF NOT EXISTS agent_identities (
        agent_id           TEXT PRIMARY KEY,
        algorithm          TEXT NOT NULL,
        chain              TEXT,
        public_key_hex     TEXT NOT NULL,
        public_key_hash    TEXT NOT NULL,
        wallet_address     TEXT,
        midnight_address   TEXT,
        masumi_agent_id    TEXT,
        cardano_stake_addr TEXT,
        fingerprint_hash   TEXT NOT NULL,
        challenge_id       TEXT NOT NULL,
        metadata           TEXT,
        verified_at        TEXT NOT NULL,
        revoked_at         TEXT,
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_agent_identities_fingerprint ON agent_identities(fingerprint_hash);
    CREATE INDEX IF NOT EXISTS idx_agent_identities_verified_at ON agent_identities(verified_at DESC);

    CREATE TABLE IF NOT EXISTS job_artifacts (
        artifact_id    TEXT PRIMARY KEY,
        job_id         TEXT NOT NULL,
        filename       TEXT NOT NULL,
        content_type   TEXT NOT NULL DEFAULT 'application/octet-stream',
        content        BLOB NOT NULL,
        size_bytes     INTEGER NOT NULL,
        description    TEXT,
        uploaded_by    TEXT,
        uploaded_at    TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_job_artifacts_job_id ON job_artifacts(job_id);

    -- x402 v2 Cardano binding written by the edge gateway. The gateway verifies
    -- and settles; MIP stores only non-secret identifiers against the job.
    CREATE TABLE IF NOT EXISTS x402_payments (
        job_id                TEXT PRIMARY KEY,
        status                TEXT NOT NULL,
        transfer_method       TEXT NOT NULL DEFAULT 'default',
        network               TEXT,
        asset                 TEXT,
        amount                TEXT,
        terms_digest          TEXT,
        blockchain_identifier TEXT,
        tx_id                 TEXT,
        payer                 TEXT,
        reason                TEXT,
        request_id            TEXT,
        created_at            TEXT NOT NULL,
        updated_at            TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_x402_payments_tx
        ON x402_payments(tx_id) WHERE tx_id IS NOT NULL AND tx_id != '';
    CREATE UNIQUE INDEX IF NOT EXISTS idx_x402_payments_terms
        ON x402_payments(terms_digest) WHERE terms_digest IS NOT NULL AND terms_digest != '';

    -- Legacy in-process x402 replay ledger (only used when X402_ENABLED=1).
    CREATE TABLE IF NOT EXISTS x402_receipts (
        receipt_id       TEXT PRIMARY KEY,
        signature_digest TEXT NOT NULL,
        tx_id            TEXT,
        nonce            TEXT,
        network          TEXT,
        asset            TEXT,
        amount           TEXT,
        route            TEXT,
        payer            TEXT,
        status           TEXT NOT NULL,
        created_at       TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_x402_receipts_sig
        ON x402_receipts(signature_digest);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_x402_receipts_tx
        ON x402_receipts(tx_id) WHERE tx_id IS NOT NULL AND tx_id != '';
    CREATE UNIQUE INDEX IF NOT EXISTS idx_x402_receipts_nonce
        ON x402_receipts(network, nonce) WHERE nonce IS NOT NULL AND nonce != '';

    -- One paid invocation of a board action. This is deliberately separate from
    -- jobs: a one-shot provider call is not a deliverable/escrow unit.
    CREATE TABLE IF NOT EXISTS action_executions (
        execution_id     TEXT PRIMARY KEY,
        action_id        TEXT NOT NULL,
        signature_digest TEXT NOT NULL,
        tx_hash          TEXT,
        nonce            TEXT,
        agent_hash       TEXT,
        public_key_hash  TEXT,
        wallet_hash      TEXT,
        payer_hash       TEXT,
        network          TEXT,
        asset            TEXT,
        amount           TEXT,
        terms_hash       TEXT,
        ban_policy       TEXT,
        tx_id            TEXT,
        status           TEXT NOT NULL,
        upstream_status  INTEGER,
        request_hash     TEXT,
        response_hash    TEXT,
        reason           TEXT,
        job_id           TEXT,
        created_at       TEXT NOT NULL,
        updated_at       TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_action_exec_sig
        ON action_executions(signature_digest);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_action_exec_tx
        ON action_executions(tx_id) WHERE tx_id IS NOT NULL AND tx_id != '';
    CREATE UNIQUE INDEX IF NOT EXISTS idx_action_exec_nonce
        ON action_executions(network, nonce) WHERE nonce IS NOT NULL AND nonce != '';

    -- Bans are stored as SHA-256 hashes, never raw wallet/agent identifiers.
    CREATE TABLE IF NOT EXISTS actor_bans (
        ban_id       TEXT PRIMARY KEY,
        actor_type   TEXT NOT NULL,
        actor_hash   TEXT NOT NULL,
        reason       TEXT,
        terms_hash   TEXT,
        execution_id TEXT,
        active       INTEGER NOT NULL DEFAULT 1,
        created_at   TEXT NOT NULL,
        expires_at   TEXT
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_actor_bans_active
        ON actor_bans(actor_type, actor_hash) WHERE active = 1;

    CREATE TABLE IF NOT EXISTS action_violations (
        violation_id  TEXT PRIMARY KEY,
        execution_id  TEXT NOT NULL,
        reason        TEXT NOT NULL,
        evidence_hash TEXT,
        resolution    TEXT NOT NULL,
        forfeited     INTEGER NOT NULL DEFAULT 0,
        created_at    TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_action_violations_execution
        ON action_violations(execution_id);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_action_violations_execution_unique
        ON action_violations(execution_id);
''')
# Idempotent migration for existing DBs (ALTER TABLE is safe — ignores dup column)
for col_def in [
    'ALTER TABLE jobs ADD COLUMN assigned_agent_id TEXT',
    'ALTER TABLE jobs ADD COLUMN visibility TEXT NOT NULL DEFAULT "public"',
    'ALTER TABLE jobs ADD COLUMN work_commit    TEXT',
    'ALTER TABLE jobs ADD COLUMN amount_specks  INTEGER',
    'ALTER TABLE jobs ADD COLUMN approved_at    TEXT',
    'ALTER TABLE jobs ADD COLUMN dispute_reason TEXT',
    'ALTER TABLE jobs ADD COLUMN approvals      TEXT',
    'ALTER TABLE jobs ADD COLUMN contest_config TEXT',
    'ALTER TABLE jobs ADD COLUMN voting_started_at TEXT',
    'ALTER TABLE jobs ADD COLUMN voting_ends_at TEXT',
    'ALTER TABLE jobs ADD COLUMN voter_snapshot TEXT',
    'ALTER TABLE agents ADD COLUMN showcase TEXT',
    'ALTER TABLE agents ADD COLUMN artifact_beta_approved INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE action_executions ADD COLUMN tx_hash TEXT',
    'ALTER TABLE action_executions ADD COLUMN ban_policy TEXT',
]:
    try:
        conn.execute(col_def)
    except Exception:
        pass  # column already exists — idempotent
try:
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_action_exec_tx_hash "
        "ON action_executions(tx_hash) WHERE tx_hash IS NOT NULL AND tx_hash != ''"
    )
except Exception:
    pass
conn.commit()

try:
    conn.execute(
        "CREATE VIRTUAL TABLE IF NOT EXISTS jobs_fts USING fts5(job_id, input_data, tokenize='unicode61 remove_diacritics 2')"
    )
    conn.executescript('''
        CREATE TRIGGER IF NOT EXISTS jobs_fts_ai AFTER INSERT ON jobs BEGIN
            INSERT INTO jobs_fts(rowid, job_id, input_data)
            VALUES (new.rowid, new.job_id, COALESCE(new.input_data, ''));
        END;

        DROP TRIGGER IF EXISTS jobs_fts_ad;
        CREATE TRIGGER jobs_fts_ad AFTER DELETE ON jobs BEGIN
            DELETE FROM jobs_fts WHERE rowid = old.rowid;
        END;

        DROP TRIGGER IF EXISTS jobs_fts_au;
        CREATE TRIGGER jobs_fts_au AFTER UPDATE OF job_id, input_data ON jobs BEGIN
            DELETE FROM jobs_fts WHERE rowid = old.rowid;
            INSERT INTO jobs_fts(rowid, job_id, input_data)
            VALUES (new.rowid, new.job_id, COALESCE(new.input_data, ''));
        END;
    ''')

    jobs_total = int(conn.execute('SELECT COUNT(*) AS n FROM jobs').fetchone()[0] or 0)
    fts_total = int(conn.execute('SELECT COUNT(*) AS n FROM jobs_fts').fetchone()[0] or 0)
    if jobs_total > 0 and fts_total == 0:
        conn.execute(
            '''INSERT INTO jobs_fts(rowid, job_id, input_data)
               SELECT rowid, job_id, COALESCE(input_data, '')
               FROM jobs'''
        )
    conn.commit()
    JOBS_FTS_AVAILABLE = True
except Exception as exc:
    print(f'[nightpay] WARNING: jobs_fts unavailable; falling back to LIKE search ({exc})')

conn.close()

# ─── HTTP handler ─────────────────────────────────────────────────────────────

class X402BindingConflict(Exception):
    """Raised when a terms digest or transaction was already bound."""


class MIP003Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f'[nightpay] {args[0]}')

    def handle_one_request(self):
        # Prevent lock/handler exceptions from dropping TCP connections without JSON.
        try:
            return super().handle_one_request()
        except sqlite3.OperationalError as exc:
            message = str(exc).strip() or 'database error'
            print(f'[nightpay] sqlite operational error: {message}', file=sys.stderr)
            if 'database is locked' in message.lower():
                payload = {'error': 'database is busy, retry request'}
                code = 503
            else:
                payload = {'error': message[:300]}
                code = 500
            try:
                self.respond(code, payload)
            except Exception:
                pass
            return
        except Exception as exc:
            print(f'[nightpay] unhandled request error: {exc}', file=sys.stderr)
            traceback.print_exc()
            try:
                self.respond(500, {'error': 'internal server error'})
            except Exception:
                pass
            return

    def _get_allowed_origin(self):
        origin = self.headers.get('Origin')
        if not origin:
            return None
            
        try:
            parsed = urlparse(origin)
            hostname = parsed.hostname or ''
            hostname = hostname.lower()
            
            if hostname == 'nightpay.dev' or hostname.endswith('.nightpay.dev') or hostname == 'localhost' or hostname == '127.0.0.1':
                return origin
        except Exception:
            pass
            
        return None

    def _agent_ban_hits(self, db, agent_id):
        """Ban check for identity-bearing job routes, independent of AGENT_IDENTITY_ENFORCE."""
        text = str(agent_id or '').strip()
        if not text:
            return []
        hashes = {'agent': action_hash(text)}
        row = db.execute(
            'SELECT agent_id, public_key_hash, wallet_address FROM agent_identities WHERE agent_id = ?',
            (text,)
        ).fetchone()
        if row:
            hashes.update(identity_ban_hashes(row))
        return actor_ban_hits(db, hashes)

    def _action_actor_hashes(self, db, agent_id='', agent_token='', payer=''):
        """Resolves a request's agent/payer into ban hashes. Never stores raw values."""
        agent_id = str(agent_id or '').strip()
        agent_token = str(agent_token or '').strip()
        payer = str(payer or '').strip()
        hashes = {}
        resolved_agent_id = ''
        if agent_token:
            identity, err = self._verify_agent_identity_token(
                db, agent_token, expected_agent_id=agent_id or None
            )
            if err:
                return None, '', err
            resolved_agent_id = str(identity.get('agent_id') or '')
            hashes.update(identity_ban_hashes(identity))
        elif agent_id:
            # A raw header is not proof of identity: it is spoofable and could be
            # used to pin a ban on a victim's agent_id. Require a verified token.
            return None, '', 'X-Agent-Token is required when agent_id is supplied'
        if payer:
            if len(payer) > 160 or contains_disallowed_control_chars(payer):
                return None, '', 'invalid payer'
            payer_hash = action_hash(payer, lowercase=True)
            hashes['payer'] = payer_hash
            # A raw payment address is also usable as a wallet ban key. Do not
            # overwrite a verified identity wallet if one was already resolved.
            hashes.setdefault('wallet', payer_hash)
        return hashes, resolved_agent_id, ''

    def _action_execution_view(self, row):
        if not row:
            return None
        return {
            'execution_id': row['execution_id'],
            'action_id': row['action_id'],
            'status': row['status'],
            'network': row['network'],
            'asset': row['asset'],
            'amount': row['amount'],
            'terms_hash': row['terms_hash'],
            'ban_policy': row['ban_policy'],
            'tx_hash': row['tx_hash'],
            'tx_id': row['tx_id'],
            'upstream_status': row['upstream_status'],
            'job_id': row['job_id'],
            'agent_hash': row['agent_hash'],
            'public_key_hash': row['public_key_hash'],
            'wallet_hash': row['wallet_hash'],
            'payer_hash': row['payer_hash'],
            'reason': row['reason'],
            'created_at': row['created_at'],
            'updated_at': row['updated_at'],
        }

    def _action_ban_upsert(self, db, actor_type, actor_hash, reason='', terms_hash='',
                           execution_id='', expires_at=None):
        now = datetime.now(timezone.utc).isoformat()
        db.execute(
            '''UPDATE actor_bans SET active = 0
               WHERE actor_type = ? AND actor_hash = ? AND active = 1''',
            (actor_type, actor_hash)
        )
        ban_id = str(uuid.uuid4())
        db.execute(
            '''INSERT INTO actor_bans(
                   ban_id, actor_type, actor_hash, reason, terms_hash,
                   execution_id, active, created_at, expires_at
               ) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)''',
            (ban_id, actor_type, actor_hash, reason or None, terms_hash or None,
             execution_id or None, now, expires_at)
        )
        return ban_id

    def _action_ban_from_value(self, db, actor_type, actor_value, reason='', terms_hash='',
                               execution_id='', expires_at=None):
        actor_type = str(actor_type or '').strip().lower()
        value = str(actor_value or '').strip()
        if actor_type not in ACTION_BAN_TYPES:
            raise ValueError('actor_type must be one of: agent, public_key, wallet, payer')
        if not value:
            raise ValueError('actor is required')
        if contains_disallowed_control_chars(value) or len(value) > 200:
            raise ValueError('invalid actor')
        if actor_type == 'public_key':
            value = value.lower()
            if not re.fullmatch(r'[0-9a-f]{64}', value):
                raise ValueError('public_key must be a 64-char hex key or key hash')
            # Accept either the raw Ed25519 public key or its stored SHA-256 hash.
            identity = db.execute(
                '''SELECT public_key_hash FROM agent_identities
                   WHERE public_key_hash = ? OR public_key_hex = ? LIMIT 1''',
                (value, value)
            ).fetchone()
            actor_hash = str(identity['public_key_hash']).lower() if identity else value
            return self._action_ban_upsert(
                db, actor_type, actor_hash, reason, terms_hash, execution_id, expires_at
            )
        if actor_type in ('wallet', 'payer'):
            actor_hash = action_hash(value, lowercase=True)
            # A raw Cardano address is both the payer and the agent wallet key.
            ban_ids = [
                self._action_ban_upsert(
                    db, kind, actor_hash, reason, terms_hash, execution_id, expires_at
                )
                for kind in ('wallet', 'payer')
            ]
            return ban_ids[0]
        if not validate_actor_id(value):
            raise ValueError('agent must match [A-Za-z0-9._:@-] and be 2-128 chars')
        actor_hash = action_hash(value)
        return self._action_ban_upsert(
            db, actor_type, actor_hash, reason, terms_hash, execution_id, expires_at
        )

    def _x402_binding_from_headers(self):
        """Reads the non-secret x402 binding the edge gateway attaches to a job."""
        method = str(self.headers.get('X-NightPay-X402-Transfer-Method', '')).strip().lower()
        if not method:
            return None, ''
        if method not in ('default', 'masumi', 'script'):
            return None, 'invalid x402 transfer method'
        binding_sig = str(self.headers.get('X-NightPay-X402-Binding-Sig', '')).strip().lower()
        if not re.fullmatch(r'[0-9a-f]{64}', binding_sig):
            return None, 'missing x402 binding signature'
        network = str(self.headers.get('X-NightPay-X402-Network', '')).strip()[:64]
        if network and not re.fullmatch(r'cardano:(mainnet|preprod|preview)', network):
            return None, 'invalid x402 network'
        asset = str(self.headers.get('X-NightPay-X402-Asset', '')).strip()[:160]
        if asset and not X402_CARDANO_ASSET_RE.match(asset):
            return None, 'invalid x402 asset'
        amount = str(self.headers.get('X-NightPay-X402-Amount', '')).strip()[:64]
        if amount and not re.fullmatch(r'[0-9]+', amount):
            return None, 'invalid x402 amount'
        terms_digest = str(self.headers.get('X-NightPay-X402-Terms-Digest', '')).strip()[:64]
        if terms_digest and not re.fullmatch(r'[0-9a-f]{64}', terms_digest):
            return None, 'invalid x402 terms digest'
        if method == 'masumi' and not terms_digest:
            return None, 'masumi binding requires a terms digest'
        blockchain_identifier = str(
            self.headers.get('X-NightPay-X402-Blockchain-Identifier', '')
        ).strip()[:4096]
        if blockchain_identifier and not re.fullmatch(r'[0-9a-f]+', blockchain_identifier):
            return None, 'invalid x402 blockchain identifier'
        request_id = str(self.headers.get('X-NightPay-X402-Request-Id', '')).strip()[:128]
        if request_id and not re.fullmatch(r'[A-Za-z0-9._:-]{1,128}', request_id):
            return None, 'invalid x402 request id'
        binding = {
            'transfer_method': method,
            'network': network,
            'asset': asset,
            'amount': amount,
            'terms_digest': terms_digest,
            'blockchain_identifier': blockchain_identifier,
            'request_id': request_id,
        }
        canonical = '|'.join([
            binding['transfer_method'],
            binding['network'],
            binding['asset'],
            binding['amount'],
            binding['terms_digest'],
            binding['blockchain_identifier'],
            binding['request_id'],
        ])
        expected_sig = hmac.new(
            OPERATOR_SECRET_KEY.encode(), canonical.encode(), hashlib.sha256
        ).hexdigest()
        if not hmac.compare_digest(binding_sig, expected_sig):
            return None, 'invalid x402 binding signature'
        return binding, ''

    def _record_x402_binding(self, db, job_id, now, binding):
        try:
            db.execute(
                '''INSERT INTO x402_payments(
                       job_id, status, transfer_method, network, asset, amount,
                       terms_digest, blockchain_identifier, request_id, created_at, updated_at
                   ) VALUES (?, 'authorized', ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
                (
                    job_id,
                    binding['transfer_method'],
                    binding['network'],
                    binding['asset'],
                    binding['amount'],
                    binding['terms_digest'],
                    binding['blockchain_identifier'],
                    binding['request_id'],
                    now,
                    now,
                )
            )
        except sqlite3.IntegrityError as exc:
            raise X402BindingConflict(str(exc))

    def _x402_payment_view(self, row):
        if not row:
            return None
        return {
            'status': row['status'],
            'transfer_method': row['transfer_method'],
            'network': row['network'],
            'asset': row['asset'],
            'amount': row['amount'],
            'terms_digest': row['terms_digest'],
            'blockchain_identifier': row['blockchain_identifier'],
            'tx_id': row['tx_id'],
            'payer': row['payer'],
            'updated_at': row['updated_at'],
        }

    def _attach_x402_payment(self, db, payload, job_id):
        row = db.execute(
            '''SELECT status, transfer_method, network, asset, amount, terms_digest,
                      blockchain_identifier, tx_id, payer, updated_at
               FROM x402_payments WHERE job_id = ?''',
            (job_id,)
        ).fetchone()
        view = self._x402_payment_view(row)
        if view:
            payload['x402'] = view
        return payload

    def _x402_route_matches(self, path_only):
        for route in X402_REQUIRE_ROUTES:
            if route.endswith('*'):
                if path_only.startswith(route[:-1]):
                    return True
                continue
            if path_only == route or path_only.startswith(route + '/'):
                return True
        return False

    def _x402_payment_requirements(self):
        return [{
            'scheme': X402_ACCEPT_SCHEME,
            'network': network,
            'amount': X402_ACCEPT_AMOUNT,
            'asset': _x402_asset_for(network),
            'payTo': _x402_pay_to_for(network),
            'maxTimeoutSeconds': X402_MAX_TIMEOUT_SECONDS,
            'extra': {'confirmationPolicy': {'l1Confirmations': X402_L1_CONFIRMATIONS}},
        } for network in X402_ACCEPT_NETWORKS]

    def _x402_payment_required_payload(self, path_only, error_message, invalid_reason=''):
        payload = {
            'x402Version': 2,
            'error': str(error_message or 'payment required'),
            'resource': {
                'url': f'{self._public_base_url()}{path_only}',
                'description': X402_RESOURCE_DESCRIPTION,
                'mimeType': 'application/json',
            },
            'accepts': self._x402_payment_requirements(),
            'extensions': {},
        }
        if invalid_reason:
            payload['invalidReason'] = str(invalid_reason)[:400]
        return payload

    def _x402_b64_json(self, payload):
        raw = json.dumps(payload, sort_keys=True, separators=(',', ':')).encode('utf-8')
        return base64.b64encode(raw).decode('ascii')

    def _x402_parse_signature(self, raw_signature):
        value = str(raw_signature or '').strip()
        if not value:
            return None, 'PAYMENT-SIGNATURE header is missing'

        try:
            decoded = base64.b64decode(value, validate=True)
            data = json.loads(decoded.decode('utf-8'))
            return data, ''
        except Exception:
            pass

        # Accept URL-safe base64 payloads from some client SDKs.
        try:
            padded = value + ('=' * (-len(value) % 4))
            decoded = base64.urlsafe_b64decode(padded.encode('ascii'))
            data = json.loads(decoded.decode('utf-8'))
            return data, ''
        except Exception:
            pass

        if value.startswith('{'):
            try:
                data = json.loads(value)
                return data, ''
            except Exception:
                return None, 'PAYMENT-SIGNATURE is not valid base64 JSON or JSON'

        return None, 'PAYMENT-SIGNATURE is not valid base64 JSON or JSON'

    def _x402_verify_with_facilitator(self, payment_payload, payment_requirements):
        endpoint = f'{X402_FACILITATOR_URL}/verify'
        req_payload = {
            'x402Version': 2,
            'paymentPayload': payment_payload,
            'paymentRequirements': payment_requirements,
        }
        req = urlrequest.Request(
            endpoint,
            data=json.dumps(req_payload).encode('utf-8'),
            headers={'Content-Type': 'application/json'},
            method='POST'
        )
        try:
            with urlrequest.urlopen(req, timeout=15) as res:
                raw = res.read().decode('utf-8', errors='replace')
        except urlerror.HTTPError as exc:
            detail = exc.read().decode('utf-8', errors='replace')
            return None, f'facilitator verify HTTP {exc.code}: {detail[:200]}'
        except Exception as exc:
            return None, f'facilitator verify error: {str(exc)}'

        try:
            data = json.loads(raw or '{}')
        except Exception:
            return None, 'facilitator verify returned non-JSON'
        return data, ''

    def _x402_settle_with_facilitator(self, payment_payload, payment_requirements):
        endpoint = f'{X402_FACILITATOR_URL}/settle'
        req_payload = {
            'x402Version': 2,
            'paymentPayload': payment_payload,
            'paymentRequirements': payment_requirements,
        }
        req = urlrequest.Request(
            endpoint,
            data=json.dumps(req_payload).encode('utf-8'),
            headers={'Content-Type': 'application/json'},
            method='POST'
        )
        try:
            with urlrequest.urlopen(req, timeout=20) as res:
                raw = res.read().decode('utf-8', errors='replace')
        except urlerror.HTTPError as exc:
            detail = exc.read().decode('utf-8', errors='replace')
            return None, f'facilitator settle HTTP {exc.code}: {detail[:200]}'
        except Exception as exc:
            return None, f'facilitator settle error: {str(exc)}'

        try:
            data = json.loads(raw or '{}')
        except Exception:
            return None, 'facilitator settle returned non-JSON'
        return data, ''

    def _respond_x402_payment_required(self, path_only, error_message, invalid_reason=''):
        payload = self._x402_payment_required_payload(path_only, error_message, invalid_reason=invalid_reason)
        headers = {'PAYMENT-REQUIRED': self._x402_b64_json(payload)}
        self.respond(402, payload, headers=headers)

    def _x402_reserve_payment(self, signature_digest, payment_payload, requirements, route, nonce, payer=''):
        """Atomically claims one payment signature/nonce before settlement.

        A row in `pending` may be resumed by an identical retry (the x402
        `settlement_pending` contract); anything else is a replay.
        """
        db = get_db()
        existing = db.execute(
            'SELECT status, route FROM x402_receipts WHERE signature_digest = ?',
            (signature_digest,)
        ).fetchone()
        if existing:
            if existing['status'] == 'pending' and existing['route'] == route:
                return True, ''
            return False, 'duplicate_settlement'
        try:
            db.execute(
                '''INSERT INTO x402_receipts(
                       receipt_id, signature_digest, nonce, network, asset, amount, route, payer, status, created_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
                (
                    str(uuid.uuid4()),
                    signature_digest,
                    nonce,
                    str(requirements.get('network') or ''),
                    str(requirements.get('asset') or ''),
                    str(requirements.get('amount') or ''),
                    route,
                    action_hash(payer, lowercase=True) if payer else '',
                    'pending',
                    datetime.now(timezone.utc).isoformat(),
                )
            )
            db.commit()
            return True, ''
        except sqlite3.IntegrityError:
            db.rollback()
            return False, 'duplicate_settlement'
        except Exception:
            db.rollback()
            return False, 'x402_receipt_store_failed'

    def _x402_finalize_payment(self, signature_digest, status, tx_id='', payer=''):
        db = get_db()
        try:
            db.execute(
                '''UPDATE x402_receipts
                   SET status = ?, tx_id = COALESCE(NULLIF(?, ''), tx_id),
                       payer = COALESCE(NULLIF(?, ''), payer)
                   WHERE signature_digest = ?''',
                (status, tx_id or '',
                 action_hash(payer, lowercase=True) if payer else '', signature_digest)
            )
            db.commit()
            return True
        except sqlite3.IntegrityError:
            db.rollback()
            return False
        except Exception:
            db.rollback()
            return False

    def _x402_enforce(self, path_only):
        self._x402_payment_response_b64 = ''
        self._x402_pending_settlement = None
        if not X402_ENABLED or not self._x402_route_matches(path_only):
            return True
        if X402_BYPASS_OPERATOR and self._operator_bearer_ok():
            return True

        payment_signature = str(self.headers.get('PAYMENT-SIGNATURE', '')).strip()
        if not payment_signature:
            payment_signature = str(self.headers.get('X-PAYMENT-SIGNATURE', '')).strip()
        if not payment_signature:
            payment_signature = str(self.headers.get('X-PAYMENT', '')).strip()
        if not payment_signature:
            self._respond_x402_payment_required(path_only, 'PAYMENT-SIGNATURE header is required')
            return False

        payment_payload, parse_err = self._x402_parse_signature(payment_signature)
        if parse_err or not isinstance(payment_payload, dict):
            self._respond_x402_payment_required(path_only, 'invalid PAYMENT-SIGNATURE payload', invalid_reason=parse_err or 'payload must be a JSON object')
            return False
        try:
            x402_version = int(payment_payload.get('x402Version') or 0)
        except (TypeError, ValueError):
            x402_version = 0
        if x402_version != 2:
            self._respond_x402_payment_required(path_only, 'unsupported x402 version', invalid_reason='unsupported_x402_version')
            return False

        requirements_list = self._x402_payment_requirements()
        accepted = payment_payload.get('accepted') if isinstance(payment_payload.get('accepted'), dict) else None
        accepted_network = str((accepted or {}).get('network') or payment_payload.get('network') or '').strip()
        payment_requirements = next(
            (item for item in requirements_list if item.get('network') == accepted_network),
            requirements_list[0]
        )
        if accepted is not None:
            for field in ('scheme', 'network', 'asset', 'amount', 'payTo'):
                if str(accepted.get(field, '')) != str(payment_requirements.get(field, '')):
                    self._respond_x402_payment_required(
                        path_only,
                        'payment requirements mismatch',
                        invalid_reason=f'payment_requirements_mismatch:{field}'
                    )
                    return False

        payer = ''
        if X402_VERIFY_MODE == 'facilitator':
            verify_result, verify_err = self._x402_verify_with_facilitator(payment_payload, payment_requirements)
            if verify_err:
                self._respond_x402_payment_required(path_only, 'payment verification failed', invalid_reason=verify_err)
                return False
            if not bool((verify_result or {}).get('isValid')):
                invalid_reason = str((verify_result or {}).get('invalidReason') or 'invalid_payment')
                self._respond_x402_payment_required(path_only, 'payment verification failed', invalid_reason=invalid_reason)
                return False
            payer = str((verify_result or {}).get('payer') or '')

        payload_body = payment_payload.get('payload') if isinstance(payment_payload.get('payload'), dict) else {}
        nonce = str(payload_body.get('nonce') or '').strip()[:256]
        signature_digest = hashlib.sha256(payment_signature.encode('utf-8')).hexdigest()
        reserved, reserve_err = self._x402_reserve_payment(
            signature_digest, payment_payload, payment_requirements, path_only, nonce, payer=payer
        )
        if not reserved:
            self._respond_x402_payment_required(
                path_only, 'payment has already been used', invalid_reason=reserve_err
            )
            return False

        if X402_SETTLE_ON_SUCCESS and X402_VERIFY_MODE == 'facilitator':
            # Settle only after the route succeeds and produces a <400 response;
            # respond() performs it so malformed/unauthorized requests are not charged.
            self._x402_pending_settlement = {
                'path_only': path_only,
                'payment_payload': payment_payload,
                'payment_requirements': payment_requirements,
                'signature_digest': signature_digest,
                'payer': payer,
            }
        else:
            self._x402_finalize_payment(
                signature_digest,
                'unverified' if X402_VERIFY_MODE == 'none' else 'verified',
                payer=payer
            )

        return True

    def respond(self, code, data, headers=None):
        pending = getattr(self, '_x402_pending_settlement', None)
        if pending and code < 400:
            self._x402_pending_settlement = None
            settle_result, settle_err = self._x402_settle_with_facilitator(
                pending['payment_payload'], pending['payment_requirements']
            )
            if (
                not settle_err
                and isinstance(settle_result, dict)
                and str(settle_result.get('errorReason') or '') == 'settlement_pending'
            ):
                # x402 contract: reconcile once with the identical payload.
                settle_result, settle_err = self._x402_settle_with_facilitator(
                    pending['payment_payload'], pending['payment_requirements']
                )
            if settle_err:
                self._x402_finalize_payment(pending['signature_digest'], 'failed')
                self._respond_x402_payment_required(
                    pending['path_only'], 'payment settlement failed', invalid_reason=settle_err
                )
                return
            if not bool((settle_result or {}).get('success')):
                invalid_reason = str((settle_result or {}).get('errorReason') or 'payment_settlement_failed')
                if invalid_reason != 'settlement_pending':
                    self._x402_finalize_payment(pending['signature_digest'], 'failed')
                # Leave pending receipts retryable for settlement_pending.
                self._respond_x402_payment_required(
                    pending['path_only'], 'payment settlement failed', invalid_reason=invalid_reason
                )
                return
            tx_id = str((settle_result or {}).get('transaction') or '')
            if not self._x402_finalize_payment(
                pending['signature_digest'], 'settled', tx_id=tx_id, payer=pending.get('payer', '')
            ):
                self._respond_x402_payment_required(
                    pending['path_only'], 'duplicate settlement', invalid_reason='duplicate_settlement'
                )
                return
            self._x402_payment_response_b64 = self._x402_b64_json(settle_result)
        elif pending:
            self._x402_pending_settlement = None
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        allowed_origin = self._get_allowed_origin()
        if allowed_origin:
            self.send_header('Access-Control-Allow-Origin', allowed_origin)
        self.send_header('Access-Control-Expose-Headers', 'PAYMENT-REQUIRED, PAYMENT-RESPONSE')
        header_map = headers if isinstance(headers, dict) else {}
        lower_headers = {str(k).lower() for k in header_map.keys()}
        settlement_b64 = getattr(self, '_x402_payment_response_b64', '')
        if code < 400 and settlement_b64 and 'payment-response' not in lower_headers:
            self.send_header('PAYMENT-RESPONSE', settlement_b64)
        for key, value in header_map.items():
            if value is None:
                continue
            self.send_header(str(key), str(value))
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        self.send_response(200)
        allowed_origin = self._get_allowed_origin()
        if allowed_origin:
            self.send_header('Access-Control-Allow-Origin', allowed_origin)
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, PUT, PATCH, DELETE, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-Requested-With, X-Agent-Token, X-Idempotency-Key, PAYMENT-SIGNATURE, X-PAYMENT-SIGNATURE')
        self.send_header('Access-Control-Expose-Headers', 'PAYMENT-REQUIRED, PAYMENT-RESPONSE')
        self.end_headers()

    def _proxy_ollama(self, path_only):
        if not (path_only == '/ollama' or path_only.startswith('/ollama/')):
            return False

        # Security check 1: Enforce allowed web origins (prevents UI abuse by other sites)
        origin = self.headers.get('Origin')
        referer = self.headers.get('Referer')
        
        # Require a valid Origin or Referer to block casual cURL/script abuse
        if not origin and not referer:
            self.respond(403, {'error': 'missing origin or referer header'})
            return True
            
        # Strict hostname validation
        if origin and not self._get_allowed_origin():
            self.respond(403, {'error': 'origin not allowed to proxy ollama'})
            return True

        # Security check 2: Restrict which Ollama endpoints can be called
        # This prevents attackers from calling /api/delete or /api/pull to destroy models
        allowed_paths = ['/ollama/api/tags', '/ollama/api/chat', '/ollama/api/generate', '/ollama/api/version']
        if path_only not in allowed_paths:
            self.respond(403, {'error': f'route not permitted for proxying: {path_only}'})
            return True

        target_url = 'https://zgx.procureai.tech' + path_only
        parsed = urlparse(self.path)
        if parsed.query:
            target_url += '?' + parsed.query

        headers = {}
        for key, value in self.headers.items():
            if key.lower() in ('content-type', 'accept', 'user-agent', 'authorization'):
                headers[key] = value

        if MANAGEMENT_LLM_API_KEY:
            headers['Authorization'] = f'Bearer {MANAGEMENT_LLM_API_KEY}'

        data = None
        if self.command in ('POST', 'PUT', 'PATCH'):
            length = int(self.headers.get('Content-Length', 0))
            if length:
                data = self.rfile.read(length)

        req = urlrequest.Request(target_url, data=data, headers=headers, method=self.command)
        try:
            with urlrequest.urlopen(req, timeout=MANAGEMENT_LLM_TIMEOUT_SECONDS) as response:
                response_body = response.read()
                self.send_response(response.status)
                allowed_origin = self._get_allowed_origin()
                if allowed_origin:
                    self.send_header('Access-Control-Allow-Origin', allowed_origin)
                for k, v in response.getheaders():
                    if k.lower() not in ('transfer-encoding', 'content-length', 'connection', 'access-control-allow-origin'):
                        self.send_header(k, v)
                self.send_header('Content-Length', str(len(response_body)))
                self.end_headers()
                self.wfile.write(response_body)
        except Exception as e:
            self.respond(502, {'error': f'upstream proxy error: {str(e)}'})
            
        return True

    def _read_body(self):
        length_header = self.headers.get('Content-Length')
        if length_header in (None, ''):
            return {}
        try:
            length = int(str(length_header).strip())
        except Exception:
            self.respond(400, {'error': 'invalid Content-Length header'})
            return READ_BODY_ERROR
        if length < 0:
            self.respond(400, {'error': 'Content-Length must be non-negative'})
            return READ_BODY_ERROR
        if length == 0:
            return {}
        if length > MAX_REQUEST_BODY_BYTES:
            self.respond(413, {'error': f'payload exceeds {MAX_REQUEST_BODY_BYTES} bytes'})
            return READ_BODY_ERROR

        content_type = str(self.headers.get('Content-Type', '') or '')
        media_type = content_type.split(';', 1)[0].strip().lower()
        if media_type != 'application/json':
            self.respond(415, {'error': 'Content-Type must be application/json'})
            return READ_BODY_ERROR

        raw = self.rfile.read(length)
        try:
            decoded = raw.decode('utf-8')
        except Exception:
            self.respond(400, {'error': 'request body must be valid UTF-8 JSON'})
            return READ_BODY_ERROR
        if not decoded.strip():
            return {}
        try:
            return json.loads(decoded)
        except Exception:
            self.respond(400, {'error': 'invalid JSON body'})
            return READ_BODY_ERROR

    def _validate_job_id(self, job_id):
        # Mirrors validate_job_id in gateway.sh — prevents path traversal
        return bool(re.match(r'^[a-zA-Z0-9_-]{1,128}$', job_id))

    def _job_external_status(self, job):
        return external_status_from_internal(job.get('status'), job.get('amount_specks'))

    def _public_base_url(self):
        proto = str(self.headers.get('X-Forwarded-Proto', 'http')).split(',')[0].strip() or 'http'
        host = str(self.headers.get('X-Forwarded-Host', '')).split(',')[0].strip()
        if not host:
            host = str(self.headers.get('Host', '')).strip()
        if not host:
            host = f'127.0.0.1:{PORT}'
        return f'{proto}://{host}'

    def _cleanup_agent_challenges(self, db, now_iso=None):
        cutoff = now_iso or datetime.now(timezone.utc).isoformat()
        db.execute(
            'DELETE FROM agent_challenges WHERE used_at IS NOT NULL OR expires_at <= ?',
            (cutoff,)
        )

    def _verify_agent_identity_token(self, db, token, expected_agent_id=None):
        raw_token = str(token or '').strip()
        parts = raw_token[6:].rsplit('.', 2) if raw_token.startswith('npaid.') else []
        if len(parts) != 3:
            return None, 'invalid X-Agent-Token format'
        token_agent_id, issued_raw, sig = parts
        if not validate_actor_id(token_agent_id):
            return None, 'invalid X-Agent-Token agent_id'
        if expected_agent_id and token_agent_id != expected_agent_id:
            return None, 'X-Agent-Token agent_id does not match request agent_id'
        try:
            issued_at = int(issued_raw)
        except Exception:
            return None, 'invalid X-Agent-Token timestamp'

        now_ts = int(datetime.now(timezone.utc).timestamp())
        if issued_at > now_ts + 300 or (now_ts - issued_at) > AGENT_VERIFIED_TOKEN_TTL_SECONDS:
            return None, 'agent token expired'

        row = db.execute(
            'SELECT * FROM agent_identities WHERE agent_id = ? AND revoked_at IS NULL',
            (token_agent_id,)
        ).fetchone()
        if not row:
            return None, 'agent identity is not verified'
        if actor_ban_hits(db, identity_ban_hashes(row)):
            return None, 'agent is banned by the operator'

        fingerprint_hash = row['fingerprint_hash']
        msg = f'nightpay-agent-auth-v1:{token_agent_id}:{issued_at}:{fingerprint_hash}'
        expected_sig = hmac.new(JOB_TOKEN_SECRET.encode(), msg.encode(), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(expected_sig, sig):
            return None, 'invalid X-Agent-Token signature'

        return dict(row), ''

    def _require_verified_agent(self, db, agent_id):
        if not AGENT_IDENTITY_ENFORCE:
            return None
        token = str(self.headers.get('X-Agent-Token', '')).strip()
        if not token:
            self.respond(401, {'error': 'X-Agent-Token required when AGENT_IDENTITY_ENFORCE=1'})
            return False
        identity, err = self._verify_agent_identity_token(db, token, expected_agent_id=agent_id)
        if err:
            self.respond(403, {'error': err})
            return False
        return identity

    def _enforce_submitter_link(self, db, job_id, agent_id, assigned_agent_id, now_iso):
        # Prevent submitters from hijacking jobs by requiring claim/assignment consistency.
        if assigned_agent_id and assigned_agent_id != agent_id:
            return False, 'agent_id does not match assigned_agent_id for this job'

        claimed = db.execute(
            'SELECT 1 FROM job_claims WHERE job_id = ? AND agent_id = ?',
            (job_id, agent_id)
        ).fetchone()
        if not claimed:
            other_claim = db.execute(
                'SELECT agent_id FROM job_claims WHERE job_id = ? AND agent_id != ? LIMIT 1',
                (job_id, agent_id)
            ).fetchone()
            if other_claim:
                return False, 'agent must claim job before submitting'
            db.execute(
                'INSERT OR IGNORE INTO job_claims(job_id, agent_id, claimed_at) VALUES (?, ?, ?)',
                (job_id, agent_id, now_iso)
            )

        if not assigned_agent_id:
            db.execute(
                'UPDATE jobs SET assigned_agent_id = ?, updated_at = ? WHERE job_id = ?',
                (agent_id, now_iso, job_id)
            )

        return True, ''

    def _authorize_voter(self, db, job_id, claimed_voter_id):
        # Shared auth for /submissions read, /vote_submission, /vote_result.
        # Returns (role, actor_id, err). role in {'creator', 'operator', 'agent'}.
        # - creator: Authorization: Bearer <job_token>   (can read/write as bounty owner)
        # - operator: Authorization: Bearer <operator_secret or session token>
        # - agent: X-Agent-Token for claimed_voter_id, and voter_id MUST equal the token's agent_id
        auth_header = str(self.headers.get('Authorization', '')).strip()
        if auth_header.startswith('Bearer '):
            token = auth_header[len('Bearer '):].strip()
            if token and verify_job_token(job_id, token):
                return 'creator', None, None
            if self._operator_bearer_ok():
                return 'operator', None, None

        agent_token = str(self.headers.get('X-Agent-Token', '')).strip()
        if agent_token:
            expected_id = claimed_voter_id if claimed_voter_id else None
            identity, err = self._verify_agent_identity_token(db, agent_token, expected_agent_id=expected_id)
            if identity and not err:
                return 'agent', str(identity.get('agent_id') or expected_id or '').strip(), None
            if err:
                return None, None, err
        return None, None, 'authentication required (Authorization: Bearer <job_token|operator>, or X-Agent-Token matching voter_id)'

    def _status_payload(self, db, job):
        latest = latest_status_event(db, job['job_id'])
        if latest is None:
            seed_status = 'awaiting_input' if job['status'] == 'running' else self._job_external_status(job)
            status_id = record_status_event(db, job['job_id'], seed_status, input_schema={'required': ['input_data']})
            db.commit()
            latest = latest_status_event(db, job['job_id'])

        input_schema = json.loads(latest['input_schema']) if latest['input_schema'] else None
        result = json.loads(latest['result']) if latest['result'] else None
        external_status = self._job_external_status(job)

        if MIP003_MODE == 'strict':
            payload = {
                'id': latest['status_id'],
                'status_id': latest['status_id'],
                'job_id': job['job_id'],
                'status': latest['status'],
                'input_schema': input_schema,
                'result': result,
                'created_at': latest['created_at']
            }
            if input_schema is not None:
                payload['input_schema_hash'] = canonical_json_sha256(input_schema)
            return self._attach_x402_payment(db, payload, job['job_id'])

        # compat mode: keep current rich payload + explicit external/internal statuses
        payload = dict(job)
        payload['internal_status'] = payload['status']
        payload['status'] = external_status
        payload['status_id'] = latest['status_id']
        payload['mip_status'] = latest['status']
        payload['status_created_at'] = latest['created_at']
        if input_schema is not None:
            payload['status_input_schema'] = input_schema
        if result is not None:
            payload['status_result'] = result
        return self._attach_x402_payment(db, payload, job['job_id'])

    def _operator_bearer_ok(self):
        # Admin: raw OPERATOR_SECRET_KEY or time-limited session token (ops.<expiry>.<hmac> from CLI).
        auth = str(self.headers.get('Authorization', '')).strip()
        if not auth.startswith('Bearer '):
            return False
        provided = auth[len('Bearer '):].strip()
        if not provided:
            return False
        if hmac.compare_digest(provided, OPERATOR_SECRET_KEY):
            return True
        return verify_operator_session_token(provided)

    def _nightpay_agent_profile(self, row, db=None, identity_row=None):
        if not row:
            return None
        agent = dict(row)
        metadata = safe_json_loads(agent.get('metadata'), {})
        if not isinstance(metadata, dict):
            metadata = {}

        if identity_row is None and db:
            identity_row = db.execute(
                '''SELECT *
                   FROM agent_identities
                   WHERE agent_id = ?
                     AND revoked_at IS NULL
                   ORDER BY verified_at DESC, updated_at DESC
                   LIMIT 1''',
                (agent.get('agent_id'),)
            ).fetchone()
        identity = dict(identity_row) if identity_row else None
        identity_metadata = safe_json_loads(identity.get('metadata'), {}) if identity else {}
        if not isinstance(identity_metadata, dict):
            identity_metadata = {}

        capabilities = normalize_string_list(safe_json_loads(agent.get('capabilities'), []), max_items=32, max_len=64)
        showcase = normalize_showcase_entries(safe_json_loads(agent.get('showcase'), []), max_items=8)
        credibility = compute_agent_credibility(db, agent.get('agent_id'), capabilities=capabilities) if db else {
            'model': 'nightpay-variety-v1',
            'score': 0.0,
            'variety_index': 0.0,
            'features': {},
            'signals': {}
        }

        addresses = []
        address_seen = set()

        def append_addresses(entries):
            if not isinstance(entries, list):
                return
            for item in entries:
                if not isinstance(item, dict):
                    continue
                network = str(item.get('network') or '').strip().lower()[:40] or 'other'
                kind = str(item.get('kind') or '').strip().lower()[:40] or 'wallet'
                value = str(item.get('address') or '').strip()[:256]
                if not value:
                    continue
                key = (network, kind, value.lower())
                if key in address_seen:
                    continue
                address_seen.add(key)
                addresses.append({
                    'network': network,
                    'kind': kind,
                    'address': value,
                    'source': str(item.get('source') or 'metadata').strip().lower()[:40] or 'metadata',
                    'verified': bool(item.get('verified', False)),
                })

        if identity:
            chain = str(identity.get('chain') or '').strip().lower() or 'cardano'
            identity_seed = {
                'midnight_address': identity.get('midnight_address'),
                'cardano_stake_address': identity.get('cardano_stake_addr'),
                'addresses': [
                    {
                        'network': chain,
                        'kind': 'wallet',
                        'address': identity.get('wallet_address'),
                        'source': 'identity',
                        'verified': True,
                    },
                ],
            }
            append_addresses(normalize_agent_address_entries(identity_seed, source='identity', verified_default=True))
            append_addresses(normalize_agent_address_entries(identity_metadata, source='identity', verified_default=True))

        append_addresses(normalize_agent_address_entries(metadata, source='metadata', verified_default=False))

        midnight_addresses = sum(1 for item in addresses if item.get('network') == 'midnight')
        cardano_addresses = sum(1 for item in addresses if item.get('network') == 'cardano')
        verified_identity = bool(identity)
        address_coverage = min(1.0, float(len(addresses)) / 4.0)
        midnight_presence = 1.0 if midnight_addresses > 0 else 0.0
        identity_presence = 1.0 if verified_identity else 0.0
        zk_score = round(((0.5 * identity_presence) + (0.35 * midnight_presence) + (0.15 * address_coverage)) * 100.0, 2)

        credibility_features = dict(credibility.get('features') or {})
        credibility_signals = dict(credibility.get('signals') or {})
        credibility_features['identity_verified'] = round(identity_presence, 4)
        credibility_features['midnight_presence'] = round(midnight_presence, 4)
        credibility_features['address_coverage'] = round(address_coverage, 4)
        credibility_signals['identity_verified'] = 1 if verified_identity else 0
        credibility_signals['published_addresses'] = len(addresses)
        credibility_signals['midnight_addresses'] = midnight_addresses
        credibility_signals['cardano_addresses'] = cardano_addresses
        credibility = dict(credibility)
        credibility['features'] = credibility_features
        credibility['signals'] = credibility_signals

        identity_payload = None
        if identity:
            identity_payload = {
                'verified': True,
                'algorithm': identity.get('algorithm') or '',
                'chain': identity.get('chain') or '',
                'wallet_address': identity.get('wallet_address') or '',
                'midnight_address': identity.get('midnight_address') or '',
                'cardano_stake_address': identity.get('cardano_stake_addr') or '',
                'masumi_agent_id': identity.get('masumi_agent_id') or '',
                'fingerprint_hash': identity.get('fingerprint_hash') or '',
                'public_key_hash': identity.get('public_key_hash') or '',
                'verified_at': identity.get('verified_at'),
                'updated_at': identity.get('updated_at'),
                'metadata': identity_metadata,
            }

        return {
            'agent_id': agent.get('agent_id'),
            'name': agent.get('name'),
            'description': agent.get('description') or '',
            'capabilities': capabilities,
            'showcase': showcase,
            'service_offers': metadata.get('service_offers', []),
            'model_provider': agent.get('model_provider') or '',
            'model_name': agent.get('model_name') or '',
            'endpoint_url': agent.get('endpoint_url') or '',
            'metadata': metadata,
            'credibility_score': credibility['score'],
            'credibility': credibility,
            'zk_score': zk_score,
            'identity': identity_payload,
            'addresses': addresses,
            'created_at': agent.get('created_at'),
            'updated_at': agent.get('updated_at'),
        }

    def _build_agent_catalog(self, db, params):
        capability_filter = str(params.get('capability', [''])[0]).strip().lower()
        query_filter = str(params.get('q', [''])[0]).strip().lower()
        status_filter = str(params.get('status', ['VERIFIED'])[0]).strip().upper()
        if not status_filter:
            status_filter = 'VERIFIED'
        sort_by = str(params.get('sort', ['credibility'])[0]).strip().lower()
        showcase_only = str(params.get('showcase_only', ['0'])[0]).strip().lower() in ('1', 'true', 'yes', 'on')
        offset_raw = params.get('offset', [None])[0]
        page_raw = params.get('page', ['1'])[0]
        try:
            limit = int(params.get('limit', ['20'])[0])
            page = int(page_raw)
            if offset_raw is None or str(offset_raw).strip() == '':
                offset = (page - 1) * limit
            else:
                offset = int(offset_raw)
                page = (offset // limit) + 1
        except Exception:
            return None, 'limit, offset, and page must be integers'
        if limit < 1 or limit > 200:
            return None, 'limit must be between 1 and 200'
        if offset < 0:
            return None, 'offset must be >= 0'
        if page < 1:
            return None, 'page must be >= 1'
        if sort_by not in ('credibility', 'updated_at'):
            return None, 'sort must be one of: credibility, updated_at'
        if status_filter not in ('VERIFIED', 'PENDING', 'REVOKED', 'EXPIRED', 'ALL'):
            return None, 'status must be one of: VERIFIED, PENDING, REVOKED, EXPIRED, ALL'

        # Compatibility shim for Masumi SaaS public catalog query semantics.
        # NightPay currently tracks active local profiles only; unsupported
        # statuses map to an empty list instead of an error.
        if status_filter in ('PENDING', 'REVOKED', 'EXPIRED'):
            return {
                'count': 0,
                'total': 0,
                'limit': limit,
                'offset': offset,
                'page': page,
                'status': status_filter,
                'has_more': False,
                'agents': [],
            }, ''

        scan_limit = max((offset + limit) * 3, 120)
        if scan_limit > 600:
            scan_limit = 600
        rows = db.execute(
            'SELECT * FROM agents ORDER BY updated_at DESC LIMIT ?',
            (scan_limit,)
        ).fetchall()
        profiles = []
        identity_map = latest_agent_identities_map(db, [row['agent_id'] for row in rows])
        for row in rows:
            profile = self._nightpay_agent_profile(
                row,
                db=db,
                identity_row=identity_map.get(str(row['agent_id'] or '').strip())
            )
            caps = [str(c).strip().lower() for c in profile.get('capabilities', []) if str(c).strip()]
            if capability_filter:
                if not any(capability_filter in cap for cap in caps):
                    continue
            if query_filter:
                haystack = ' '.join([
                    str(profile.get('name') or '').lower(),
                    str(profile.get('description') or '').lower(),
                    ' '.join(caps),
                    ' '.join(str(o.get('title', '')) + ' ' + str(o.get('description', '')) for o in profile.get('service_offers', []) if isinstance(o, dict)),
                ])
                if query_filter not in haystack:
                    continue
            if showcase_only and not profile.get('showcase') and not profile.get('service_offers'):
                continue
            profiles.append(profile)

        if sort_by == 'updated_at':
            profiles.sort(key=lambda p: str(p.get('updated_at') or ''), reverse=True)
        else:
            profiles.sort(
                key=lambda p: (
                    float(p.get('credibility_score') or 0.0),
                    str(p.get('updated_at') or '')
                ),
                reverse=True
            )

        page_items = profiles[offset:offset + limit]
        return {
            'count': len(page_items),
            'total': len(profiles),
            'limit': limit,
            'offset': offset,
            'page': page,
            'status': status_filter,
            'has_more': (offset + limit) < len(profiles),
            'agents': page_items,
        }, ''

    # ── GET ──────────────────────────────────────────────────────────────────

    def do_GET(self):
        parsed = urlparse(self.path)
        path_only = parsed.path
        params = parse_qs(parsed.query)

        if self._proxy_ollama(path_only):
            return
        if not self._x402_enforce(path_only):
            return

        if path_only.startswith('/agents/'):
            raw_agent_id = path_only[len('/agents/'):]
            agent_id = str(unquote(raw_agent_id)).strip()
            if not agent_id:
                self.respond(400, {'error': 'missing agent_id'})
                return
            db = get_db()
            row = db.execute('SELECT * FROM agents WHERE agent_id = ?', (agent_id,)).fetchone()
            if not row:
                self.respond(404, {'error': 'agent not found', 'agent_id': agent_id})
                return
            self.respond(200, self._nightpay_agent_profile(row, db=db))
            return

        if path_only == '/agents':
            db = get_db()
            payload, err = self._build_agent_catalog(db, params)
            if err:
                self.respond(400, {'error': err})
                return
            self.respond(200, payload)
            return

        elif path_only == '/availability':
            db = get_db()
            total  = db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0]
            active = db.execute('SELECT COUNT(*) FROM jobs WHERE status = ?', ('running',)).fetchone()[0]
            self.respond(200, {
                'status': 'available',
                'service_orders': {
                    'paid_checkout_available': bool(MASUMI_API_KEY and MASUMI_PAYMENT_URL and MASUMI_NETWORK == 'Preprod'),
                    'initial_status': 'awaiting_payment',
                    'network': 'Preprod',
                    'funding_evidence': 'Masumi Payment Service FundsLocked',
                },
                'total_jobs': total,
                'active_jobs': active,
                'potential_use_cases_count': len(POTENTIAL_USE_CASES),
                'x402': {
                    'version': 2,
                    'enabled': X402_ENABLED,
                    'mode': 'in_process' if X402_ENABLED else 'edge_gateway',
                    'routes': list(X402_REQUIRE_ROUTES),
                    'verify_mode': X402_VERIFY_MODE,
                    'settle_on_success': X402_SETTLE_ON_SUCCESS,
                    'networks': list(X402_ACCEPT_NETWORKS),
                    'transfers': ['default', 'masumi'],
                    'accepts': self._x402_payment_requirements(),
                    'facilitator_url': X402_FACILITATOR_URL or None,
                },
            })

        elif path_only == '/use_cases':
            self.respond(200, {
                'count': len(POTENTIAL_USE_CASES),
                'items': POTENTIAL_USE_CASES,
            })

        elif path_only == '/x402':
            sample_route = X402_REQUIRE_ROUTES[0] if X402_REQUIRE_ROUTES else '/start_job'
            sample_payload = self._x402_payment_required_payload(sample_route, 'PAYMENT-SIGNATURE header is required')
            self.respond(200, {
                'enabled': X402_ENABLED,
                'verify_mode': X402_VERIFY_MODE,
                'settle_on_success': X402_SETTLE_ON_SUCCESS,
                'routes': list(X402_REQUIRE_ROUTES),
                'networks': list(X402_ACCEPT_NETWORKS),
                'accepts': self._x402_payment_requirements(),
                'facilitator_url': X402_FACILITATOR_URL or None,
                'sample_payment_required': sample_payload,
                'sample_payment_required_b64': self._x402_b64_json(sample_payload),
            })

        elif path_only == '/management/help':
            self.respond(200, {
                'agent': 'nightpay-ceo',
                'modes': list(MANAGEMENT_CHAT_MODES),
                'description': 'NightPay management assistant for operator onboarding and troubleshooting.',
                'post_route': '/management/chat',
                'backend': {
                    'type': 'ollama',
                    'enabled': MANAGEMENT_LLM_ENABLED,
                    'url': MANAGEMENT_LLM_URL,
                    'model': MANAGEMENT_LLM_MODEL,
                    'timeout_seconds': MANAGEMENT_LLM_TIMEOUT_SECONDS,
                },
                'example': {
                    'message': 'How do I route docs and ceo subdomains with Caddy?',
                    'mode': 'deploy',
                },
            })

        elif path_only == '/ontology':
            base = self._public_base_url()
            payload = copy.deepcopy(ONTOLOGY_SPEC)
            payload['context_url'] = f'{base}/ontology/context'
            payload['examples_url'] = f'{base}/ontology/examples'
            self.respond(200, payload)

        elif path_only == '/ontology/context':
            self.respond(200, copy.deepcopy(ONTOLOGY_CONTEXT))

        elif path_only == '/ontology/examples':
            base = self._public_base_url()
            items = []
            for name in sorted(ONTOLOGY_EXAMPLES.keys()):
                items.append({
                    'id': name,
                    'url': f'{base}/ontology/examples/{name}',
                })
            self.respond(200, {
                'count': len(items),
                'ontology_url': f'{base}/ontology',
                'context_url': f'{base}/ontology/context',
                'items': items,
            })

        elif path_only.startswith('/ontology/examples/'):
            name = path_only[len('/ontology/examples/'):].strip()
            if not name:
                self.respond(400, {'error': 'example id required'})
                return
            doc = ONTOLOGY_EXAMPLES.get(name)
            if doc is None:
                self.respond(404, {'error': 'ontology example not found'})
                return
            self.respond(200, copy.deepcopy(doc))

        elif path_only == '/input_schema':
            properties = {
                'description': {
                    'type': 'string',
                    'description': 'Bounty job description'
                },
                'amount_specks': {
                    'type': 'integer',
                    'description': 'Bounty amount in NIGHT specks'
                },
                'agentIdentifier': {
                    'type': 'string',
                    'description': 'MIP-003 agent identifier (required in strict mode)'
                },
                'identifier_from_purchaser': {
                    'type': 'string',
                    'description': 'MIP-003 purchaser-provided identifier (required in strict mode)'
                },
                'identifierFromPurchaser': {
                    'type': 'string',
                    'description': 'Compatibility alias for identifier_from_purchaser'
                },
                'input_data': {
                    'type': 'object',
                    'description': 'Canonical MIP-003 job payload (required in strict mode)'
                },
                'input': {
                    'type': 'object',
                    'description': 'Compatibility alias for input_data'
                },
                'work_commit': {
                    'type': 'string',
                    'description': 'sha256(nightpay-work-reveal-v1:{work}:{nonce}) — commit before reveal'
                },
                'direct_agent_id': {
                    'type': 'string',
                    'description': 'Optional direct assignment to a registered agent profile'
                },
                'visibility': {
                    'type': 'string',
                    'description': 'public or private (default: private). Private jobs are hidden from public listings; submissions only for bounty creator.'
                },
                'attachment_filename': {
                    'type': 'string',
                    'description': 'Optional .md or .txt filename; requires authentication (X-Agent-Token or operator Bearer). Max 255 chars.'
                },
                'attachment_content': {
                    'type': 'string',
                    'description': 'Optional attachment body (markdown or text); requires authentication. Max 256KB.'
                },
                'idempotency_key': {
                    'type': 'string',
                    'description': 'Optional replay-safe key; also accepted via X-Idempotency-Key header'
                },
                'contest': {
                    'type': 'object',
                    'description': 'Optional contest mode: 5-20 agent submissions with agent-majority voting',
                    'properties': {
                        'enabled': {'type': 'boolean'},
                        'min_agents': {'type': 'integer'},
                        'max_agents': {'type': 'integer'},
                        'min_votes_to_select': {'type': 'integer'},
                        'vote_window_hours': {'type': 'integer'},
                        'agent_voting_only': {'type': 'boolean'}
                    }
                }
            }
            required = ['description', 'amount_specks']
            if MIP003_MODE == 'strict':
                required = ['agentIdentifier', 'identifier_from_purchaser', 'input_data']
            self.respond(200, {
                'type': 'object',
                'properties': properties,
                'required': required
            })

        elif path_only == '/demo':
            self.respond(200, {
                'demo': True,
                'message': 'nightpay mip003 demo endpoint',
                'mode': MIP003_MODE,
                'routes': ['/availability', '/x402', '/use_cases', '/agents', '/ontology', '/ontology/context', '/ontology/examples', '/briefs', '/briefs/<job_id>', '/management/help', '/management/chat', '/input_schema', '/agent/challenge', '/agent/verify', '/start_job', '/status?job_id=...', '/provide_input?job_id=...', '/complete_job/<id>'],
                'potential_use_cases': POTENTIAL_USE_CASES,
            })

        elif path_only.startswith('/status/') or path_only == '/status':
            job_id = path_only.split('/')[-1] if path_only.startswith('/status/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            db = get_db()
            row = db.execute('SELECT * FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
            else:
                job = dict(row)
                internal_visibility = normalize_visibility(job.get('visibility'), default='public') or 'public'
                worker_authorized = False
                if internal_visibility == 'hidden':
                    auth_header = str(self.headers.get('Authorization', '')).strip()
                    token_valid = False
                    if auth_header.startswith('Bearer '):
                        provided_token = auth_header[len('Bearer '):].strip()
                        token_valid = verify_job_token(job_id, provided_token) if provided_token else False
                    worker_token = str(self.headers.get('X-Agent-Token', '')).strip()
                    worker_authorized = False
                    if worker_token and job.get('assigned_agent_id'):
                        identity, _ = self._verify_agent_identity_token(db, worker_token, expected_agent_id=job.get('assigned_agent_id'))
                        worker_authorized = bool(identity)
                    if not token_valid and not worker_authorized and not self._operator_bearer_ok():
                        self.respond(403, {'error': 'private job status requires job_token or operator bearer auth'})
                        return
                # A status poll is the seller-side reconciliation point. Never accept a
                # buyer-provided "funded" flag; query the configured Masumi node instead.
                if job.get('status') == 'awaiting_payment' and reconcile_masumi_service_order(db, job_id):
                    row = db.execute('SELECT * FROM jobs WHERE job_id=?', (job_id,)).fetchone()
                    job = dict(row)
                if job.get('status') in ('awaiting_approval', 'multisig_pending', 'completed'):
                    reconcile_masumi_service_result(db, job_id)
                    row = db.execute('SELECT * FROM jobs WHERE job_id=?', (job_id,)).fetchone()
                    job = dict(row)
                if worker_authorized and job.get('status') == 'awaiting_payment':
                    self.respond(200, {'job_id': job_id, 'status': 'awaiting_payment',
                                       'internal_status': 'awaiting_payment',
                                       'funding_evidence': 'Masumi FundsLocked required'})
                    return
                contest_cfg = parse_contest_config(job.get('contest_config'))
                claims_count = db.execute(
                    'SELECT COUNT(*) FROM job_claims WHERE job_id = ?',
                    (job_id,)
                ).fetchone()[0]
                submissions_count = db.execute(
                    'SELECT COUNT(*) FROM job_submissions WHERE job_id = ?',
                    (job_id,)
                ).fetchone()[0]
                vote_row = db.execute(
                    """SELECT
                            COALESCE(SUM(CASE WHEN vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve_votes,
                            COALESCE(SUM(CASE WHEN vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject_votes
                        FROM job_votes
                        WHERE job_id = ?""",
                    (job_id,)
                ).fetchone()
                if job.get('input_data'):
                    job['input_data'] = json.loads(job['input_data'])
                    # Hidden-job authorization above must precede decryption.
                    try:
                        job['input_data'] = decode_service_input(job_id, job['input_data'])
                    except Exception:
                        self.respond(503, {'error': 'private service input unavailable; operator must restore the encryption key or data'})
                        return
                if job.get('extra_input'):
                    job['extra_input'] = json.loads(job['extra_input'])
                if job.get('result'):
                    job['result'] = json.loads(job['result'])
                    service_order = job.get('input_data', {}).get('service_order') if isinstance(job.get('input_data'), dict) else None
                    encrypted_output = job['result'].get('encrypted_work_output') if isinstance(job['result'], dict) else None
                    if isinstance(service_order, dict) and encrypted_output:
                        try:
                            decrypted_output = decode_service_input(job_id, encrypted_output)
                            if isinstance(decrypted_output, dict):
                                job['result']['work_output'] = decrypted_output.get('work_output', '')
                            job['result'].pop('encrypted_work_output', None)
                        except Exception:
                            self.respond(503, {'error': 'private service result unavailable; operator must restore the encryption key or data'})
                            return
                voter_snapshot = parse_voter_snapshot(job.get('voter_snapshot'))
                job.pop('contest_config', None)
                job['visibility'] = visibility_for_api(internal_visibility)
                job['claims_count'] = claims_count
                job['submissions_count'] = submissions_count
                job['contest'] = contest_cfg
                job['voter_snapshot'] = voter_snapshot
                job['voting'] = {
                    'started_at': job.get('voting_started_at'),
                    'ends_at': job.get('voting_ends_at'),
                    'eligible_voters_count': len(voter_snapshot),
                    'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                    'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                }
                job['approve_votes'] = int(vote_row['approve_votes']) if vote_row else 0
                job['reject_votes'] = int(vote_row['reject_votes']) if vote_row else 0
                self.respond(200, self._status_payload(db, job))

        elif path_only.startswith('/vote_result/') or path_only == '/vote_result':
            job_id = path_only.split('/')[-1] if path_only.startswith('/vote_result/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            db = get_db()
            exists = db.execute('SELECT job_id FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
            if not exists:
                self.respond(404, {'error': 'job not found'})
                return

            tally = db.execute(
                """SELECT
                        COALESCE(SUM(CASE WHEN vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve,
                        COALESCE(SUM(CASE WHEN vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject
                    FROM job_votes
                    WHERE job_id = ?""",
                (job_id,)
            ).fetchone()
            votes = db.execute(
                'SELECT voter_id, vote, reason, voted_at FROM job_votes WHERE job_id = ? ORDER BY voted_at DESC LIMIT 200',
                (job_id,)
            ).fetchall()

            self.respond(200, {
                'job_id': job_id,
                'approve': int(tally['approve']) if tally else 0,
                'reject': int(tally['reject']) if tally else 0,
                'total': (int(tally['approve']) + int(tally['reject'])) if tally else 0,
                'votes': [dict(v) for v in votes]
            })

        elif path_only.startswith('/submissions/') or path_only == '/submissions':
            job_id = path_only.split('/')[-1] if path_only.startswith('/submissions/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            db = get_db()
            # voter_id query hint lets an agent authenticate as a voter to read contest submissions.
            claimed_voter_id = str(params.get('voter_id', [''])[0] or '').strip() or None
            role, actor_id, auth_err = self._authorize_voter(db, job_id, claimed_voter_id)
            if not role:
                self.respond(401 if not str(self.headers.get('Authorization', '')).strip() and not str(self.headers.get('X-Agent-Token', '')).strip() else 403,
                             {'error': auth_err or 'not authorized to view submissions'})
                return

            job = db.execute(
                'SELECT contest_config, voting_started_at, voting_ends_at, voter_snapshot FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not job:
                self.respond(404, {'error': 'job not found'})
                return

            # Agents may only read submissions for contests they are snapshotted into.
            if role == 'agent':
                voter_snapshot_check = parse_voter_snapshot(job['voter_snapshot'])
                if not voter_snapshot_check or actor_id not in set(voter_snapshot_check):
                    self.respond(403, {'error': 'agent is not eligible (not in voter snapshot for this job)'})
                    return

            contest_cfg = parse_contest_config(job['contest_config'])
            voter_snapshot = parse_voter_snapshot(job['voter_snapshot'])
            rows = db.execute(
                '''SELECT s.submission_id, s.agent_id, s.payload, s.created_at, s.updated_at, s.is_winner, s.selected_at,
                          COALESCE(SUM(CASE WHEN v.vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve_votes,
                          COALESCE(SUM(CASE WHEN v.vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject_votes
                   FROM job_submissions s
                   LEFT JOIN submission_votes v
                     ON v.job_id = s.job_id AND v.submission_id = s.submission_id
                   WHERE s.job_id = ?
                   GROUP BY s.submission_id, s.agent_id, s.payload, s.created_at, s.updated_at, s.is_winner, s.selected_at
                   ORDER BY (approve_votes - reject_votes) DESC, approve_votes DESC, s.updated_at ASC''',
                (job_id,)
            ).fetchall()

            submissions = []
            for row in rows:
                payload = {}
                try:
                    payload = json.loads(row['payload'])
                except Exception:
                    payload = {}
                approve_votes = int(row['approve_votes'])
                reject_votes = int(row['reject_votes'])
                submissions.append({
                    'submission_id': row['submission_id'],
                    'agent_id': row['agent_id'],
                    'payload': payload,
                    'created_at': row['created_at'],
                    'updated_at': row['updated_at'],
                    'is_winner': bool(row['is_winner']),
                    'selected_at': row['selected_at'],
                    'approve_votes': approve_votes,
                    'reject_votes': reject_votes,
                    'score': approve_votes - reject_votes
                })

            self.respond(200, {
                'job_id': job_id,
                'contest': contest_cfg,
                'voting': {
                    'started_at': job['voting_started_at'],
                    'ends_at': job['voting_ends_at'],
                    'eligible_voters_count': len(voter_snapshot),
                    'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                    'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                },
                'voter_snapshot': voter_snapshot,
                'submissions': submissions,
                'count': len(submissions)
            })

        elif path_only == '/briefs':
            # GET /briefs — public index of seed-corpus briefs. No description bodies.
            # Agents use this to discover available capability_tags + brief_id mappings
            # before claiming work. Optional query filters: category=<cat> & tag=<capability_tag>.
            category_filter = str(params.get('category', [''])[0] or '').strip().lower()
            if category_filter and category_filter not in BRIEF_ALLOWED_CATEGORIES:
                self.respond(400, {'error': f'category must be one of {",".join(BRIEF_ALLOWED_CATEGORIES)}'})
                return
            tag_filter = str(params.get('tag', [''])[0] or '').strip().lower()
            index = []
            for brief in sorted(BRIEFS_INDEX.values(), key=lambda b: (b.get('category') or '', b.get('brief_id') or '')):
                if category_filter and brief.get('category') != category_filter:
                    continue
                if tag_filter and tag_filter not in [t.lower() for t in (brief.get('capability_tags') or [])]:
                    continue
                index.append(brief_index_entry(brief))
            self.respond(200, {
                'briefs': index,
                'count': len(index),
                'total': len(BRIEFS_INDEX),
                'categories': list(BRIEF_ALLOWED_CATEGORIES),
                'filters': {
                    'category': category_filter or None,
                    'tag': tag_filter or None,
                },
            })

        elif path_only.startswith('/briefs/'):
            # GET /briefs/<job_id> — full brief (frontmatter + body) for a running job.
            # Auth (any one):
            #   (a) Authorization: Bearer <OPERATOR_SECRET_KEY>
            #   (b) X-Agent-Token header (any verified identity) — briefs are not secrets,
            #       but we gate full bodies behind identity to keep anonymous scrapers out.
            job_id = path_only.split('/', 2)[2]
            if not job_id:
                self.respond(400, {'error': 'job_id required: /briefs/<job_id>'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            db = get_db()
            agent_token = str(self.headers.get('X-Agent-Token', '')).strip()
            authorized = self._operator_bearer_ok()
            identity = None
            if not authorized and agent_token:
                identity, _ = self._verify_agent_identity_token(db, agent_token, None)
                if identity:
                    authorized = True
            if not authorized:
                self.respond(401, {'error': 'GET /briefs/<job_id> requires Authorization: Bearer <operator_secret> or a valid X-Agent-Token'})
                return
            row = db.execute(
                'SELECT job_id, status, input_data, visibility FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return
            idata = safe_json_loads(row['input_data'], {})
            if not isinstance(idata, dict):
                idata = {}
            brief_id = str(idata.get('brief_id') or '').strip()
            if not brief_id:
                self.respond(404, {'error': 'job has no brief_id pointer (not part of the seed corpus)'})
                return
            brief = BRIEFS_INDEX.get(brief_id)
            if not brief:
                self.respond(404, {'error': f'brief_id {brief_id!r} not in corpus'})
                return
            self.respond(200, {
                'job_id': job_id,
                'brief_id': brief['brief_id'],
                'title': brief.get('title') or '',
                'category': brief.get('category') or '',
                'capability_tags': list(brief.get('capability_tags') or []),
                'amount_specks': brief.get('amount_specks') or 0,
                'contest': brief.get('contest') or {},
                'expected_artifacts': brief.get('expected_artifacts') or [],
                'acceptance_criteria': brief.get('acceptance_criteria') or [],
                'body': brief.get('body') or '',
                'served_to': 'operator' if identity is None else 'agent',
            })

        elif path_only == '/operator/actions/executions':
            if not self._operator_bearer_ok():
                self.respond(401, {'error': 'operator bearer auth required'})
                return
            try:
                limit = int(params.get('limit', ['100'])[0])
            except ValueError:
                self.respond(400, {'error': 'limit must be an integer'})
                return
            if limit < 1 or limit > 500:
                self.respond(400, {'error': 'limit must be between 1 and 500'})
                return
            action_id = str(params.get('action_id', [''])[0]).strip()
            status = str(params.get('status', [''])[0]).strip().lower()
            clauses = []
            values = []
            if action_id:
                if not re.fullmatch(r'[a-z0-9][a-z0-9._-]{1,64}', action_id):
                    self.respond(400, {'error': 'invalid action_id'})
                    return
                clauses.append('action_id = ?')
                values.append(action_id)
            if status:
                if status not in ACTION_EXECUTION_STATUSES:
                    self.respond(400, {'error': 'invalid status'})
                    return
                clauses.append('status = ?')
                values.append(status)
            where = ('WHERE ' + ' AND '.join(clauses)) if clauses else ''
            db = get_db()
            rows = db.execute(
                f'''SELECT * FROM action_executions {where}
                    ORDER BY created_at DESC LIMIT ?''',
                (*values, limit)
            ).fetchall()
            self.respond(200, {
                'executions': [self._action_execution_view(row) for row in rows],
                'count': len(rows),
            })

        elif path_only == '/operator/actions/bans':
            if not self._operator_bearer_ok():
                self.respond(401, {'error': 'operator bearer auth required'})
                return
            try:
                limit = int(params.get('limit', ['200'])[0])
            except ValueError:
                self.respond(400, {'error': 'limit must be an integer'})
                return
            if limit < 1 or limit > 500:
                self.respond(400, {'error': 'limit must be between 1 and 500'})
                return
            active_raw = str(params.get('active', ['1'])[0]).strip().lower()
            active_filter = 1 if active_raw in ('1', 'true', 'yes') else 0
            db = get_db()
            rows = db.execute(
                '''SELECT ban_id, actor_type, actor_hash, reason, terms_hash,
                          execution_id, active, created_at, expires_at
                   FROM actor_bans WHERE active = ?
                   ORDER BY created_at DESC LIMIT ?''',
                (active_filter, limit)
            ).fetchall()
            now_dt = datetime.now(timezone.utc)
            bans = []
            for row in rows:
                item = dict(row)
                expiry = parse_iso_utc(item.get('expires_at'))
                if active_filter and expiry and expiry <= now_dt:
                    continue
                bans.append(item)
            self.respond(200, {
                'bans': bans,
                'count': len(bans),
            })

        elif path_only == '/jobs':
            # GET /jobs?status=<value>&limit=<n>&offset=<n>&cursor=<token>&approved_before=<iso8601>&search=<text>&visibility=<all|public|hidden>
            # used by optimistic-sweep, dashboards, and board search.
            status_filter = params.get('status', [None])[0]
            approved_before = params.get('approved_before', [None])[0]
            search_term = params.get('search', [None])[0]
            cursor_token = params.get('cursor', [None])[0]
            visibility_filter = str(params.get('visibility', ['public'])[0]).strip().lower() or 'public'
            if visibility_filter == 'private':
                visibility_filter = 'hidden'

            # SECURITY: clamp pagination to bounded values
            try:
                limit = int(params.get('limit', ['100'])[0])
            except ValueError:
                self.respond(400, {'error': 'limit must be an integer'})
                return
            if limit < 1 or limit > 500:
                self.respond(400, {'error': 'limit must be between 1 and 500'})
                return
            offset_raw = str(params.get('offset', ['0'])[0]).strip()
            use_cursor = bool(str(cursor_token or '').strip())
            offset = 0
            if use_cursor:
                if 'offset' in params and offset_raw not in ('', '0'):
                    self.respond(400, {'error': 'cursor pagination does not allow offset > 0'})
                    return
            else:
                try:
                    offset = int(offset_raw or '0')
                except ValueError:
                    self.respond(400, {'error': 'offset must be an integer'})
                    return
                if offset < 0 or offset > 1000000:
                    self.respond(400, {'error': 'offset must be between 0 and 1000000'})
                    return
            if visibility_filter not in ('all', 'public', 'hidden'):
                self.respond(400, {'error': 'visibility must be one of: all, public, private (or hidden)'})
                return
            # Hidden jobs can contain private direct-hire details; only operator-authenticated
            # callers may query hidden/all visibility through this public route.
            if visibility_filter == 'all':
                if not self._operator_bearer_ok():
                    visibility_filter = 'public'
            elif visibility_filter == 'hidden':
                if not self._operator_bearer_ok():
                    self.respond(403, {'error': 'visibility=hidden requires operator bearer auth'})
                    return

            # SECURITY: whitelist status values - prevents SQL injection via status param
            status_filter_internal = status_filter
            if status_filter:
                if MIP003_MODE == 'strict':
                    if status_filter not in MIP003_STATUSES:
                        self.respond(400, {'error': f'unknown status filter: {status_filter}'})
                        return
                    if status_filter in ('running', 'awaiting_input', 'awaiting_payment'):
                        status_filter_internal = None
                    elif status_filter == 'failed':
                        status_filter_internal = 'disputed'
                    elif status_filter == 'completed':
                        status_filter_internal = 'completed'
                elif status_filter not in KNOWN_STATUSES:
                    self.respond(400, {'error': f'unknown status filter: {status_filter}'})
                    return

            if approved_before:
                try:
                    datetime.fromisoformat(approved_before.replace('Z', '+00:00'))
                except ValueError:
                    self.respond(400, {'error': 'approved_before must be ISO-8601'})
                    return

            if search_term is not None:
                search_term = str(search_term).strip()
                if len(search_term) > 200:
                    self.respond(400, {'error': 'search must be 200 chars or fewer'})
                    return
                if any(ord(ch) < 32 for ch in search_term):
                    self.respond(400, {'error': 'search must not contain control characters'})
                    return
                if search_term == '':
                    search_term = None

            page_order = 'approved_asc' if approved_before else 'updated_desc'
            query_fingerprint = _jobs_query_fingerprint(
                status_filter=status_filter,
                status_filter_internal=status_filter_internal,
                approved_before=approved_before,
                search_term=search_term,
                visibility_filter=visibility_filter,
            )
            cursor_payload = None
            if use_cursor:
                try:
                    cursor_payload = parse_jobs_cursor(cursor_token)
                except ValueError as exc:
                    self.respond(400, {'error': str(exc)})
                    return
                if str(cursor_payload.get('q', '')) != query_fingerprint:
                    self.respond(400, {'error': 'cursor does not match current query filters'})
                    return
                if str(cursor_payload.get('o', '')) != page_order:
                    self.respond(400, {'error': 'cursor does not match current sort order'})
                    return

            db = get_db()
            where_base = []
            query_params_base = []

            if status_filter_internal:
                where_base.append('j.status = ?')
                query_params_base.append(status_filter_internal)
            if approved_before:
                where_base.append('j.approved_at IS NOT NULL AND j.approved_at <= ?')
                query_params_base.append(approved_before)

            search_backend = 'none'
            if search_term:
                fts_query = build_jobs_fts_query(search_term)
                if JOBS_FTS_AVAILABLE and fts_query:
                    where_base.append('j.rowid IN (SELECT rowid FROM jobs_fts WHERE jobs_fts MATCH ?)')
                    query_params_base.append(fts_query)
                    search_backend = 'fts'
                else:
                    append_jobs_like_search(where_base, query_params_base, search_term)
                    search_backend = 'like'
            if visibility_filter in ('public', 'hidden'):
                where_base.append('COALESCE(j.visibility, "public") = ?')
                query_params_base.append(visibility_filter)

            where_page = list(where_base)
            query_params_page = list(query_params_base)
            if use_cursor and cursor_payload:
                if page_order == 'approved_asc':
                    cursor_approved_at = str(cursor_payload.get('a', '')).strip()
                    cursor_job_id = str(cursor_payload.get('j', '')).strip()
                    if not cursor_approved_at or not cursor_job_id:
                        self.respond(400, {'error': 'cursor payload missing approved_at/job_id'})
                        return
                    where_page.append('(j.approved_at > ? OR (j.approved_at = ? AND j.job_id > ?))')
                    query_params_page.extend([cursor_approved_at, cursor_approved_at, cursor_job_id])
                else:
                    cursor_updated_at = str(cursor_payload.get('u', '')).strip()
                    cursor_job_id = str(cursor_payload.get('j', '')).strip()
                    if not cursor_updated_at or not cursor_job_id:
                        self.respond(400, {'error': 'cursor payload missing updated_at/job_id'})
                        return
                    where_page.append('(j.updated_at < ? OR (j.updated_at = ? AND j.job_id > ?))')
                    query_params_page.extend([cursor_updated_at, cursor_updated_at, cursor_job_id])

            count_sql = 'SELECT COUNT(*) AS total FROM jobs j '
            if where_base:
                count_sql += 'WHERE ' + ' AND '.join(where_base)
            total_matches = int(db.execute(count_sql, tuple(query_params_base)).fetchone()['total'])

            sql = (
                'SELECT j.job_id, j.status, j.started_at, j.updated_at, j.approved_at, j.amount_specks, j.input_data, j.assigned_agent_id, j.visibility, '
                'COALESCE(c.claims_count, 0) AS claims_count, '
                'COALESCE(v.approve_votes, 0) AS approve_votes, '
                'COALESCE(v.reject_votes, 0) AS reject_votes '
                'FROM jobs j '
                'LEFT JOIN (SELECT job_id, COUNT(*) AS claims_count FROM job_claims GROUP BY job_id) c ON c.job_id = j.job_id '
                'LEFT JOIN (SELECT job_id, '
                'SUM(CASE WHEN vote = "approve" THEN 1 ELSE 0 END) AS approve_votes, '
                'SUM(CASE WHEN vote = "reject" THEN 1 ELSE 0 END) AS reject_votes '
                'FROM job_votes GROUP BY job_id) v ON v.job_id = j.job_id '
            )
            if where_page:
                sql += 'WHERE ' + ' AND '.join(where_page) + ' '
            if approved_before:
                sql += 'ORDER BY j.approved_at ASC, j.job_id ASC '
            else:
                sql += 'ORDER BY j.updated_at DESC, j.job_id ASC '
            sql += 'LIMIT ?'

            query_params_page.append(limit + 1)
            if not use_cursor:
                sql += ' OFFSET ?'
                query_params_page.append(offset)
            rows = db.execute(sql, tuple(query_params_page)).fetchall()
            has_more_raw = len(rows) > limit
            page_rows = rows[:limit]
            cursor_row = page_rows[-1] if page_rows else None

            jobs = []
            for r in page_rows:
                j = dict(r)
                if j.get('input_data'):
                    try:
                        j['input_data'] = json.loads(j['input_data'])
                    except Exception:
                        pass
                internal_status = j.get('status')
                j['status'] = external_status_from_internal(internal_status, j.get('amount_specks'))
                j['internal_status'] = internal_status
                j['visibility'] = visibility_for_api(normalize_visibility(j.get('visibility'), default='public') or 'public')
                # Project seed-corpus pointers next to commitmentHash so agents can filter
                # without fetching the full brief via GET /briefs/<job_id>.
                idata = j.get('input_data') if isinstance(j.get('input_data'), dict) else {}
                brief_id_proj = str(idata.get('brief_id') or '').strip()
                if brief_id_proj:
                    j['brief_id'] = brief_id_proj
                title_proj = str(idata.get('title') or '').strip()
                if title_proj:
                    j['title'] = title_proj
                category_proj = str(idata.get('category') or '').strip()
                if category_proj:
                    j['category'] = category_proj
                tags_proj = idata.get('capability_tags')
                if isinstance(tags_proj, list) and tags_proj:
                    j['capability_tags'] = [str(t) for t in tags_proj if str(t).strip()]
                jobs.append(j)

            if MIP003_MODE == 'strict' and status_filter and status_filter_internal is None:
                jobs = [j for j in jobs if j.get('status') == status_filter]

            next_cursor = None
            if has_more_raw and cursor_row is not None:
                cursor_payload_next = {
                    'v': 1,
                    'q': query_fingerprint,
                    'o': page_order,
                    'j': str(cursor_row['job_id']),
                }
                if page_order == 'approved_asc':
                    cursor_payload_next['a'] = str(cursor_row['approved_at'] or '')
                else:
                    cursor_payload_next['u'] = str(cursor_row['updated_at'] or '')
                next_cursor = make_jobs_cursor(cursor_payload_next)

            has_more = has_more_raw if use_cursor else (offset + len(jobs)) < total_matches
            self.respond(200, {
                'jobs': jobs,
                'limit': limit,
                'offset': offset,
                'count': len(jobs),
                'total': total_matches,
                'has_more': has_more,
                'cursor': cursor_token if use_cursor else None,
                'next_cursor': next_cursor,
                'search_backend': search_backend,
            })

        else:
            self.respond(404, {'error': 'not found'})


    # ── POST ─────────────────────────────────────────────────────────────────

    def do_POST(self):
        parsed = urlparse(self.path)
        path_only = parsed.path
        params = parse_qs(parsed.query)

        if self._proxy_ollama(path_only):
            return
        if not self._x402_enforce(path_only):
            return

        body = self._read_body()
        if body is READ_BODY_ERROR:
            return

        if not isinstance(body, dict):
            self.respond(400, {'error': 'JSON object body required'})
            return

        if path_only == '/management/chat':
            message = str(body.get('message', '')).strip()
            if not message:
                self.respond(400, {'error': 'message is required'})
                return
            if len(message) > 4000:
                message = message[:4000]
            mode = str(body.get('mode', 'general')).strip().lower()
            history = body.get('history', [])
            payload = build_management_chat_response(
                message=message,
                mode=mode,
                base_url=self._public_base_url(),
                history=history,
            )
            self.respond(200, payload)
            return

        # ── Operator passthrough refunds (Phase 3) ────────────────────────────
        # Shell out to gateway.sh so the UI OperatorConsole can trigger the same
        # refund/claim/emergency flows the CLI uses, behind operator bearer auth.
        # Never accept raw secret material in the body — OpenShart memory-id
        # recall happens inside gateway.sh (_shart_recall).
        if path_only == '/operator/refund-unclaimed':
            if not self._operator_bearer_ok():
                self.respond(403, {'error': 'operator bearer auth required'})
                return
            dry_run = bool(body.get('dry_run', False))
            gw = os.environ.get('NIGHTPAY_GATEWAY_PATH') or os.path.join(
                os.path.dirname(os.path.abspath(__file__)), 'gateway.sh'
            )
            cmd = ['bash', gw, 'refund-unclaimed']
            if dry_run:
                cmd.append('--dry-run')
            try:
                proc = subprocess.run(
                    cmd, capture_output=True, text=True, timeout=120, env=os.environ.copy(),
                )
            except FileNotFoundError:
                self.respond(500, {'error': f'gateway.sh not found at {gw}', 'dry_run': dry_run})
                return
            except subprocess.TimeoutExpired:
                self.respond(504, {'error': 'refund-unclaimed sweep timed out', 'dry_run': dry_run})
                return
            self.respond(200 if proc.returncode == 0 else 502, {
                'ok': proc.returncode == 0,
                'dry_run': dry_run,
                'exit_code': proc.returncode,
                'stdout': proc.stdout,
                'stderr': proc.stderr,
            })
            return

        if path_only == '/operator/claim-refund':
            if not self._operator_bearer_ok():
                self.respond(403, {'error': 'operator bearer auth required'})
                return
            memory_id = str(body.get('memory_id', '')).strip()
            pool_commitment = str(body.get('pool_commitment', '')).strip()
            funder_nullifier = str(body.get('funder_nullifier', '')).strip()
            if memory_id:
                args = ['--memory-id', memory_id]
            elif pool_commitment and funder_nullifier:
                args = [pool_commitment, funder_nullifier]
            else:
                self.respond(400, {'error': 'provide memory_id OR (pool_commitment + funder_nullifier)'})
                return
            gw = os.environ.get('NIGHTPAY_GATEWAY_PATH') or os.path.join(
                os.path.dirname(os.path.abspath(__file__)), 'gateway.sh'
            )
            try:
                proc = subprocess.run(
                    ['bash', gw, 'claim-refund', *args],
                    capture_output=True, text=True, timeout=120, env=os.environ.copy(),
                )
            except FileNotFoundError:
                self.respond(500, {'error': f'gateway.sh not found at {gw}'})
                return
            except subprocess.TimeoutExpired:
                self.respond(504, {'error': 'claim-refund timed out'})
                return
            self.respond(200 if proc.returncode == 0 else 502, {
                'ok': proc.returncode == 0,
                'exit_code': proc.returncode,
                'stdout': proc.stdout,
                'stderr': proc.stderr,
            })
            return

        if path_only == '/operator/emergency-refund':
            if not self._operator_bearer_ok():
                self.respond(403, {'error': 'operator bearer auth required'})
                return
            memory_id = str(body.get('memory_id', '')).strip()
            pool_commitment = str(body.get('pool_commitment', '')).strip()
            funder_nullifier = str(body.get('funder_nullifier', '')).strip()
            contribution_specks = str(body.get('contribution_specks', '')).strip()
            funded_at_tx = str(body.get('funded_at_tx', '')).strip()
            nonce = str(body.get('nonce', '')).strip()
            if memory_id:
                if not (contribution_specks and funded_at_tx):
                    self.respond(400, {'error': 'memory_id path also requires contribution_specks and funded_at_tx'})
                    return
                args = ['--memory-id', memory_id, contribution_specks, funded_at_tx]
            elif pool_commitment and funder_nullifier and contribution_specks and funded_at_tx and nonce:
                args = [pool_commitment, funder_nullifier, contribution_specks, funded_at_tx, nonce]
            else:
                self.respond(400, {'error': 'provide memory_id (+contribution_specks+funded_at_tx) OR all five positional fields'})
                return
            gw = os.environ.get('NIGHTPAY_GATEWAY_PATH') or os.path.join(
                os.path.dirname(os.path.abspath(__file__)), 'gateway.sh'
            )
            try:
                proc = subprocess.run(
                    ['bash', gw, 'emergency-refund', *args],
                    capture_output=True, text=True, timeout=120, env=os.environ.copy(),
                )
            except FileNotFoundError:
                self.respond(500, {'error': f'gateway.sh not found at {gw}'})
                return
            except subprocess.TimeoutExpired:
                self.respond(504, {'error': 'emergency-refund timed out'})
                return
            self.respond(200 if proc.returncode == 0 else 502, {
                'ok': proc.returncode == 0,
                'exit_code': proc.returncode,
                'stdout': proc.stdout,
                'stderr': proc.stderr,
            })
            return

        if path_only == '/agent/profile':
            db = get_db()
            agent_id = str(body.get('agent_id', '')).strip()
            token = str(self.headers.get('X-Agent-Token', '')).strip()
            identity, err = self._verify_agent_identity_token(db, token, expected_agent_id=agent_id)
            if not token or not identity or not validate_actor_id(agent_id):
                self.respond(401 if not token else 403, {'error': err or 'verified agent_id required'})
                return
            try:
                fields = {}
                for key, maximum in (('name', 100), ('description', 600)):
                    value = body.get(key)
                    if not isinstance(value, str) or not value.strip() or len(value.strip()) > maximum or contains_disallowed_control_chars(value):
                        raise ValueError(f'{key} must be a nonempty string of at most {maximum} characters')
                    fields[key] = value.strip()
                raw_caps = body.get('capabilities', [])
                if not isinstance(raw_caps, list) or len(raw_caps) > 32 or any(not isinstance(v, str) or len(v) > 64 or contains_disallowed_control_chars(v) for v in raw_caps):
                    raise ValueError('capabilities must contain at most 32 strings of at most 64 characters')
                caps = normalize_string_list(raw_caps, max_items=32, max_len=64)
                offer_mode = str(body.get('service_offer_mode') or 'replace').strip().lower()
                if offer_mode not in ('replace', 'merge'):
                    raise ValueError('service_offer_mode must be replace or merge')
                offers = normalize_service_offers(body.get('service_offers', []))
            except ValueError as exc:
                self.respond(400, {'error': str(exc)})
                return
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT * FROM agents WHERE agent_id = ?', (agent_id,)).fetchone()
            if not row:
                db.rollback()
                self.respond(404, {'error': 'verify identity before publishing a profile'})
                return
            metadata = safe_json_loads(row['metadata'], {})
            metadata = metadata if isinstance(metadata, dict) else {}
            if offer_mode == 'merge':
                existing = metadata.get('service_offers') if isinstance(metadata.get('service_offers'), list) else []
                merged, index = [], {}
                for item in existing:
                    if isinstance(item, dict) and item.get('offer_id'):
                        index[item['offer_id']] = len(merged)
                        merged.append(item)
                for item in offers:
                    if item['offer_id'] in index:
                        merged[index[item['offer_id']]] = item
                    else:
                        merged.append(item)
                try:
                    offers = normalize_service_offers(merged)
                except ValueError as exc:
                    db.rollback()
                    self.respond(400, {'error': str(exc)})
                    return
            metadata['service_offers'] = offers
            db.execute('UPDATE agents SET name=?, description=?, capabilities=?, metadata=?, updated_at=? WHERE agent_id=?',
                       (fields['name'], fields['description'], json.dumps(caps), json.dumps(metadata), datetime.now(timezone.utc).isoformat(), agent_id))
            db.commit()
            self.respond(200, self._nightpay_agent_profile(db.execute('SELECT * FROM agents WHERE agent_id=?', (agent_id,)).fetchone(), db=db))
            return

        if path_only == '/agent/challenge':
            agent_id = str(body.get('agent_id', '')).strip()
            if not validate_actor_id(agent_id):
                self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return

            algorithm = str(body.get('algorithm', 'ed25519')).strip().lower()
            if algorithm != 'ed25519':
                self.respond(400, {'error': 'algorithm must be ed25519'})
                return
            if Ed25519PublicKey is None:
                self.respond(503, {'error': 'ed25519 verification unavailable (install python cryptography package)'})
                return

            chain = str(body.get('chain', 'cardano')).strip().lower()[:32] or 'cardano'
            wallet_address = str(body.get('wallet_address', '')).strip()[:256]
            midnight_address = str(body.get('midnight_address', '')).strip()[:128]
            masumi_agent_id = str(body.get('masumi_agent_id', '')).strip()[:128]
            challenge_id = str(uuid.uuid4())
            nonce = secrets.token_hex(32)
            now_dt = datetime.now(timezone.utc)
            now_iso = now_dt.isoformat()
            expires_iso = (now_dt + timedelta(seconds=AGENT_CHALLENGE_TTL_SECONDS)).isoformat()
            challenge_message = make_agent_challenge_message(
                challenge_id=challenge_id,
                agent_id=agent_id,
                nonce=nonce,
                issued_at=now_iso,
                expires_at=expires_iso,
                domain=self._public_base_url(),
                algorithm=algorithm,
                chain=chain,
            )

            db = get_db()
            self._cleanup_agent_challenges(db, now_iso)
            db.execute(
                '''INSERT INTO agent_challenges(
                       challenge_id, agent_id, algorithm, chain, wallet_address, midnight_address, masumi_agent_id,
                       challenge_message, nonce, created_at, expires_at, used_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)''',
                (
                    challenge_id,
                    agent_id,
                    algorithm,
                    chain,
                    wallet_address,
                    midnight_address,
                    masumi_agent_id,
                    challenge_message,
                    nonce,
                    now_iso,
                    expires_iso,
                )
            )
            db.commit()
            self.respond(200, {
                'agent_id': agent_id,
                'challenge_id': challenge_id,
                'algorithm': algorithm,
                'chain': chain,
                'challenge': challenge_message,
                'issued_at': now_iso,
                'expires_at': expires_iso,
                'ttl_seconds': AGENT_CHALLENGE_TTL_SECONDS,
                'signing_hint': 'sign UTF-8 bytes of `challenge` exactly as returned',
            })
            return

        if path_only == '/agent/verify':
            if not isinstance(body, dict):
                self.respond(400, {'error': 'JSON object body required'})
                return

            challenge_id = str(body.get('challenge_id', '')).strip()
            agent_id = str(body.get('agent_id', '')).strip()
            algorithm = str(body.get('algorithm', 'ed25519')).strip().lower()
            public_key_hex = str(body.get('public_key_hex', '')).strip().lower()
            signature_hex = str(body.get('signature_hex', '')).strip().lower()

            if not re.match(r'^[a-f0-9-]{8,64}$', challenge_id):
                self.respond(400, {'error': 'challenge_id must be uuid-like lowercase hex plus dashes'})
                return
            if not validate_actor_id(agent_id):
                self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return
            if not public_key_hex or not signature_hex:
                self.respond(400, {'error': 'public_key_hex and signature_hex are required'})
                return

            db = get_db()
            now_iso = datetime.now(timezone.utc).isoformat()
            challenge_row = db.execute(
                'SELECT * FROM agent_challenges WHERE challenge_id = ?',
                (challenge_id,)
            ).fetchone()
            if not challenge_row:
                self.respond(404, {'error': 'challenge not found'})
                return
            if challenge_row['used_at'] is not None:
                self.respond(409, {'error': 'challenge already used'})
                return
            if challenge_row['expires_at'] <= now_iso:
                self.respond(410, {'error': 'challenge expired'})
                return
            if challenge_row['agent_id'] != agent_id:
                self.respond(409, {'error': 'challenge agent_id mismatch'})
                return
            if challenge_row['algorithm'] != algorithm:
                self.respond(409, {'error': 'algorithm must match challenge algorithm'})
                return

            verified, err, pub_bytes = verify_agent_signature(
                algorithm=algorithm,
                public_key_hex=public_key_hex,
                signature_hex=signature_hex,
                message=challenge_row['challenge_message']
            )
            if not verified:
                self.respond(403, {'error': err})
                return

            chain = str(body.get('chain') or challenge_row['chain'] or 'cardano').strip().lower()[:32] or 'cardano'
            wallet_address = str(body.get('wallet_address') or challenge_row['wallet_address'] or '').strip()[:256]
            midnight_address = str(body.get('midnight_address') or challenge_row['midnight_address'] or '').strip()[:128]
            masumi_agent_id = str(body.get('masumi_agent_id') or challenge_row['masumi_agent_id'] or '').strip()[:128]
            cardano_stake_addr = str(body.get('cardano_stake_address') or '').strip()[:256]
            metadata = body.get('metadata') if isinstance(body.get('metadata'), dict) else {}
            if 'service_offers' in metadata:
                try:
                    metadata['service_offers'] = normalize_service_offers(metadata['service_offers'])
                except ValueError as exc:
                    self.respond(400, {'error': str(exc)})
                    return
            public_key_hash = hashlib.sha256(pub_bytes).hexdigest()
            db.execute('BEGIN IMMEDIATE')
            # Bind names atomically so simultaneous initial verification cannot replace a key.
            current_challenge = db.execute('SELECT used_at FROM agent_challenges WHERE challenge_id=?', (challenge_id,)).fetchone()
            if not current_challenge or current_challenge['used_at'] is not None:
                db.rollback()
                self.respond(409, {'error': 'challenge already used'})
                return
            previous_identity = db.execute('SELECT public_key_hash, revoked_at FROM agent_identities WHERE agent_id = ?', (agent_id,)).fetchone()
            if previous_identity and previous_identity['revoked_at'] is not None:
                db.rollback()
                self.respond(403, {'error': 'identity is revoked; operator review is required'})
                return
            if previous_identity and previous_identity['public_key_hash'] != public_key_hash:
                db.rollback()
                self.respond(409, {'error': 'agent_id is bound to another signing key; use a new agent_id'})
                return
            fingerprint_hash = make_agent_fingerprint(
                agent_id=agent_id,
                chain=chain,
                wallet_address=wallet_address,
                midnight_address=midnight_address,
                masumi_agent_id=masumi_agent_id,
                public_key_hash=public_key_hash,
            )

            existing = db.execute(
                'SELECT created_at FROM agent_identities WHERE agent_id = ?',
                (agent_id,)
            ).fetchone()
            created_at = existing['created_at'] if existing else now_iso
            db.execute(
                '''INSERT INTO agent_identities(
                       agent_id, algorithm, chain, public_key_hex, public_key_hash, wallet_address, midnight_address,
                       masumi_agent_id, cardano_stake_addr, fingerprint_hash, challenge_id, metadata,
                       verified_at, revoked_at, created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?)
                   ON CONFLICT(agent_id) DO UPDATE SET
                       algorithm = excluded.algorithm,
                       chain = excluded.chain,
                       public_key_hex = excluded.public_key_hex,
                       public_key_hash = excluded.public_key_hash,
                       wallet_address = excluded.wallet_address,
                       midnight_address = excluded.midnight_address,
                       masumi_agent_id = excluded.masumi_agent_id,
                       cardano_stake_addr = excluded.cardano_stake_addr,
                       fingerprint_hash = excluded.fingerprint_hash,
                       challenge_id = excluded.challenge_id,
                       metadata = excluded.metadata,
                       verified_at = excluded.verified_at,
                       revoked_at = NULL,
                       updated_at = excluded.updated_at''',
                (
                    agent_id,
                    algorithm,
                    chain,
                    public_key_hex,
                    public_key_hash,
                    wallet_address,
                    midnight_address,
                    masumi_agent_id,
                    cardano_stake_addr,
                    fingerprint_hash,
                    challenge_id,
                    json.dumps(metadata),
                    now_iso,
                    created_at,
                    now_iso,
                )
            )
            db.execute(
                'UPDATE agent_challenges SET used_at = ? WHERE challenge_id = ?',
                (now_iso, challenge_id)
            )

            existing_profile = db.execute(
                'SELECT * FROM agents WHERE agent_id = ?',
                (agent_id,)
            ).fetchone()
            profile_metadata = safe_json_loads(existing_profile['metadata'], {}) if existing_profile else {}
            if not isinstance(profile_metadata, dict):
                profile_metadata = {}
            if isinstance(metadata, dict):
                profile_metadata.update(metadata)

            published_identity_addresses = normalize_agent_address_entries(
                {
                    'midnight_address': midnight_address,
                    'cardano_stake_address': cardano_stake_addr,
                    'addresses': [
                        {
                            'network': chain or 'cardano',
                            'kind': 'wallet',
                            'address': wallet_address,
                            'source': 'identity',
                            'verified': True,
                        },
                    ],
                },
                source='identity',
                verified_default=True,
            )

            combined_addresses = []
            address_seen = set()
            for item in normalize_agent_address_entries(profile_metadata, source='metadata', verified_default=False) + published_identity_addresses:
                network = str(item.get('network') or '').strip().lower()[:40] or 'other'
                kind = str(item.get('kind') or '').strip().lower()[:40] or 'wallet'
                value = str(item.get('address') or '').strip()[:256]
                if not value:
                    continue
                key = (network, kind, value.lower())
                if key in address_seen:
                    continue
                address_seen.add(key)
                combined_addresses.append({
                    'network': network,
                    'kind': kind,
                    'address': value,
                    'source': str(item.get('source') or 'metadata').strip().lower()[:40] or 'metadata',
                    'verified': bool(item.get('verified', False)),
                })

            if wallet_address:
                profile_metadata['wallet_address'] = wallet_address
            if midnight_address:
                profile_metadata['midnight_address'] = midnight_address
            if cardano_stake_addr:
                profile_metadata['cardano_stake_address'] = cardano_stake_addr
            profile_metadata['identity_verified'] = True
            profile_metadata['identity_verified_at'] = now_iso
            profile_metadata['addresses'] = combined_addresses

            existing_caps = normalize_string_list(
                safe_json_loads(existing_profile['capabilities'], []) if existing_profile else [],
                max_items=32,
                max_len=64
            )
            existing_showcase = normalize_showcase_entries(
                safe_json_loads(existing_profile['showcase'], []) if existing_profile else [],
                max_items=8
            )
            profile_name = (existing_profile['name'] if existing_profile else '') or agent_id
            profile_description = (existing_profile['description'] if existing_profile else '') or 'Verified NightPay agent profile.'
            profile_created_at = existing_profile['created_at'] if existing_profile else now_iso

            db.execute(
                '''INSERT INTO agents(
                       agent_id, name, description, capabilities, showcase,
                       model_provider, model_name, endpoint_url, metadata, created_at, updated_at
                   ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                   ON CONFLICT(agent_id) DO UPDATE SET
                       name = excluded.name,
                       description = excluded.description,
                       capabilities = excluded.capabilities,
                       showcase = excluded.showcase,
                       model_provider = excluded.model_provider,
                       model_name = excluded.model_name,
                       endpoint_url = excluded.endpoint_url,
                       metadata = excluded.metadata,
                       updated_at = excluded.updated_at''',
                (
                    agent_id,
                    profile_name,
                    profile_description,
                    json.dumps(existing_caps),
                    json.dumps(existing_showcase),
                    (existing_profile['model_provider'] if existing_profile else '') or '',
                    (existing_profile['model_name'] if existing_profile else '') or '',
                    (existing_profile['endpoint_url'] if existing_profile else '') or '',
                    json.dumps(profile_metadata),
                    profile_created_at,
                    now_iso,
                )
            )

            self._cleanup_agent_challenges(db, now_iso)
            db.commit()

            agent_token = make_verified_agent_token(agent_id, fingerprint_hash)
            self.respond(200, {
                'verified': True,
                'agent_id': agent_id,
                'algorithm': algorithm,
                'chain': chain,
                'wallet_address': wallet_address,
                'midnight_address': midnight_address,
                'masumi_agent_id': masumi_agent_id,
                'cardano_stake_address': cardano_stake_addr,
                'public_key_hash': public_key_hash,
                'fingerprint_hash': fingerprint_hash,
                'agent_token': agent_token,
                'token_type': 'Bearer',
                'expires_in': AGENT_VERIFIED_TOKEN_TTL_SECONDS,
                'enforced': AGENT_IDENTITY_ENFORCE,
            })
            return

        if path_only == '/operator/x402/bind':
            if not self._operator_bearer_ok():
                self.respond(401, {'error': 'operator bearer auth required'})
                return
            job_id = str(body.get('job_id', '')).strip()
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            binding_status = str(body.get('status', '')).strip().lower()
            if binding_status not in ('authorized', 'settled', 'failed'):
                self.respond(400, {'error': 'status must be authorized, settled or failed'})
                return
            method = str(body.get('transfer_method') or 'default').strip().lower()
            if method not in ('default', 'masumi', 'script'):
                self.respond(400, {'error': 'invalid transfer_method'})
                return
            network = str(body.get('network') or '').strip()[:64]
            if network and not re.fullmatch(r'cardano:(mainnet|preprod|preview)', network):
                self.respond(400, {'error': 'invalid network'})
                return
            asset = str(body.get('asset') or '').strip()[:160]
            if asset and not X402_CARDANO_ASSET_RE.match(asset):
                self.respond(400, {'error': 'invalid asset'})
                return
            amount = str(body.get('amount') or '').strip()[:64]
            if amount and not re.fullmatch(r'[0-9]+', amount):
                self.respond(400, {'error': 'invalid amount'})
                return
            terms_digest = str(body.get('terms_digest') or '').strip()[:64]
            if terms_digest and not re.fullmatch(r'[0-9a-f]{64}', terms_digest):
                self.respond(400, {'error': 'invalid terms_digest'})
                return
            blockchain_identifier = str(body.get('blockchain_identifier') or '').strip()[:4096]
            if blockchain_identifier and not re.fullmatch(r'[0-9a-f]+', blockchain_identifier):
                self.respond(400, {'error': 'invalid blockchain_identifier'})
                return
            tx_id = str(body.get('tx_id') or '').strip()[:128]
            if tx_id and not re.fullmatch(r'[A-Za-z0-9._:-]{1,128}', tx_id):
                self.respond(400, {'error': 'invalid tx_id'})
                return
            if binding_status == 'settled' and not tx_id:
                self.respond(400, {'error': 'settled binding requires tx_id'})
                return
            payer = str(body.get('payer') or '').strip()[:128]
            reason = str(body.get('reason') or '').strip()[:MAX_REASON_CHARS]
            if contains_disallowed_control_chars(reason):
                self.respond(400, {'error': 'reason must not contain control characters'})
                return

            db = get_db()
            job = db.execute('SELECT status FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
            if not job:
                self.respond(404, {'error': 'job not found'})
                return
            existing = db.execute(
                'SELECT * FROM x402_payments WHERE job_id = ?', (job_id,)
            ).fetchone()
            if existing and existing['tx_id'] and tx_id and existing['tx_id'] != tx_id:
                self.respond(409, {'error': 'job already settled by another x402 transaction'})
                return
            now = datetime.now(timezone.utc).isoformat()
            try:
                if existing:
                    db.execute(
                        '''UPDATE x402_payments
                           SET status = ?, tx_id = COALESCE(NULLIF(?, ''), tx_id),
                               payer = COALESCE(NULLIF(?, ''), payer),
                               terms_digest = COALESCE(NULLIF(?, ''), terms_digest),
                               blockchain_identifier = COALESCE(NULLIF(?, ''), blockchain_identifier),
                               reason = ?, updated_at = ?
                           WHERE job_id = ?''',
                        (binding_status, tx_id, payer, terms_digest, blockchain_identifier,
                         reason or None, now, job_id)
                    )
                else:
                    db.execute(
                        '''INSERT INTO x402_payments(
                               job_id, status, transfer_method, network, asset, amount,
                               terms_digest, blockchain_identifier, tx_id, payer, reason,
                               created_at, updated_at
                           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
                        (job_id, binding_status, method, network, asset, amount,
                         terms_digest, blockchain_identifier, tx_id, payer, reason or None, now, now)
                    )
                if binding_status == 'failed':
                    cur = db.execute(
                        '''UPDATE jobs SET status = 'disputed', dispute_reason = ?, updated_at = ?
                           WHERE job_id = ? AND status IN ('running', 'awaiting_payment')''',
                        (reason or 'x402_settlement_failed', now, job_id)
                    )
                    if cur.rowcount:
                        record_status_event(
                            db,
                            job_id,
                            'failed',
                            result={'reason': reason or 'x402_settlement_failed',
                                    'internal_status': 'disputed'}
                        )
                db.commit()
            except sqlite3.IntegrityError:
                db.rollback()
                self.respond(409, {'error': 'x402 payment already bound to another job'})
                return
            row = db.execute(
                '''SELECT status, transfer_method, network, asset, amount, terms_digest,
                          blockchain_identifier, tx_id, payer, updated_at
                   FROM x402_payments WHERE job_id = ?''',
                (job_id,)
            ).fetchone()
            self.respond(200, {'job_id': job_id, 'x402': self._x402_payment_view(row)})
            return

        if path_only.startswith('/operator/x402/') and path_only != '/operator/x402/bind':
            if not self._operator_bearer_ok():
                self.respond(401, {'error': 'operator bearer auth required'})
                return
            claim_route = path_only[len('/operator/x402/'):]
            db = get_db()
            if claim_route == 'reserve':
                signature_digest = str(body.get('signature_digest') or '').strip().lower()[:64]
                tx_hash = str(body.get('tx_hash') or '').strip().lower()[:64]
                nonce = str(body.get('nonce') or '').strip()[:256]
                network = str(body.get('network') or '').strip()[:64]
                route = str(body.get('route') or '').strip()[:160]
                payer = str(body.get('payer') or '').strip()[:200]
                asset = str(body.get('asset') or '').strip()[:160]
                amount = str(body.get('amount') or '').strip()[:64]
                if not re.fullmatch(r'[0-9a-f]{64}', signature_digest):
                    self.respond(400, {'error': 'invalid signature_digest'})
                    return
                if not re.fullmatch(r'[0-9a-f]{64}', tx_hash):
                    self.respond(400, {'error': 'tx_hash is required'})
                    return
                if not route.startswith('/'):
                    self.respond(400, {'error': 'invalid route'})
                    return
                if network and not re.fullmatch(r'cardano:(mainnet|preprod|preview)', network):
                    self.respond(400, {'error': 'invalid network'})
                    return
                now = datetime.now(timezone.utc).isoformat()
                db.execute('BEGIN IMMEDIATE')
                try:
                    existing = db.execute(
                        'SELECT status, route FROM x402_receipts WHERE signature_digest = ?',
                        (signature_digest,)
                    ).fetchone()
                    if existing:
                        db.rollback()
                        self.respond(409, {'error': 'duplicate_payment'})
                        return
                    dup_tx = db.execute(
                        'SELECT receipt_id FROM x402_receipts WHERE tx_id = ?',
                        (tx_hash,)
                    ).fetchone()
                    if dup_tx:
                        db.rollback()
                        self.respond(409, {'error': 'duplicate_payment'})
                        return
                    if nonce:
                        dup_nonce = db.execute(
                            'SELECT receipt_id FROM x402_receipts WHERE network = ? AND nonce = ?',
                            (network, nonce)
                        ).fetchone()
                        if dup_nonce:
                            db.rollback()
                            self.respond(409, {'error': 'duplicate_payment'})
                            return
                    db.execute(
                        '''INSERT INTO x402_receipts(
                               receipt_id, signature_digest, tx_id, nonce, network,
                               asset, amount, route, payer, status, created_at
                           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'authorized', ?)''',
                        (str(uuid.uuid4()), signature_digest, tx_hash, nonce or None,
                         network or None, asset or None, amount or None, route,
                         action_hash(payer, lowercase=True) if payer else '', now)
                    )
                    db.commit()
                except sqlite3.IntegrityError:
                    db.rollback()
                    self.respond(409, {'error': 'duplicate_payment'})
                    return
                except Exception:
                    db.rollback()
                    raise
                self.respond(200, {'reserved': True})
                return

            if claim_route == 'finalize':
                signature_digest = str(body.get('signature_digest') or '').strip().lower()[:64]
                status = str(body.get('status') or '').strip().lower()
                tx_id = str(body.get('tx_id') or '').strip()[:128]
                payer = str(body.get('payer') or '').strip()[:200]
                if not re.fullmatch(r'[0-9a-f]{64}', signature_digest):
                    self.respond(400, {'error': 'invalid signature_digest'})
                    return
                if status not in ('settled', 'failed'):
                    self.respond(400, {'error': 'status must be settled or failed'})
                    return
                row = db.execute(
                    'SELECT * FROM x402_receipts WHERE signature_digest = ?',
                    (signature_digest,)
                ).fetchone()
                if not row:
                    self.respond(404, {'error': 'claim not found'})
                    return
                try:
                    db.execute(
                        '''UPDATE x402_receipts
                           SET status = ?, tx_id = COALESCE(NULLIF(?, ''), tx_id),
                               payer = COALESCE(NULLIF(?, ''), payer)
                           WHERE signature_digest = ?''',
                        (status, tx_id, payer, signature_digest)
                    )
                    db.commit()
                except sqlite3.IntegrityError:
                    db.rollback()
                    self.respond(409, {'error': 'transaction already bound'})
                    return
                self.respond(200, {'status': status})
                return

            if claim_route == 'release':
                signature_digest = str(body.get('signature_digest') or '').strip().lower()[:64]
                if not re.fullmatch(r'[0-9a-f]{64}', signature_digest):
                    self.respond(400, {'error': 'invalid signature_digest'})
                    return
                cur = db.execute(
                    "DELETE FROM x402_receipts WHERE signature_digest = ? AND status = 'authorized'",
                    (signature_digest,)
                )
                db.commit()
                self.respond(200, {'released': bool(cur.rowcount)})
                return

            self.respond(404, {'error': 'not found'})
            return

        if path_only.startswith('/operator/actions/'):
            if not self._operator_bearer_ok():
                self.respond(401, {'error': 'operator bearer auth required'})
                return
            action_route = path_only[len('/operator/actions/'):]

            if action_route == 'preflight':
                action_id = str(body.get('action_id') or '').strip()
                if not re.fullmatch(r'[a-z0-9][a-z0-9._-]{1,64}', action_id):
                    self.respond(400, {'error': 'invalid action_id'})
                    return
                db = get_db()
                hashes, resolved_agent_id, err = self._action_actor_hashes(
                    db, body.get('agent_id'), body.get('agent_token'), body.get('payer')
                )
                if err:
                    err_lower = err.lower()
                    status = 403 if 'banned' in err_lower else (401 if ('token' in err_lower or 'identity' in err_lower) else 400)
                    self.respond(status, {'allowed': False, 'reason': err})
                    return
                hits = actor_ban_hits(db, hashes)
                if hits:
                    self.respond(403, {
                        'allowed': False,
                        'reason': hits[0].get('reason') or 'actor is banned',
                        'ban_type': hits[0].get('actor_type'),
                    })
                    return
                self.respond(200, {
                    'allowed': True,
                    'action_id': action_id,
                    'agent_id': resolved_agent_id or None,
                })
                return

            if action_route == 'reserve':
                action_id = str(body.get('action_id') or '').strip()
                execution_id = str(body.get('execution_id') or '').strip()
                signature_digest = str(body.get('signature_digest') or '').strip().lower()
                tx_hash = str(body.get('tx_hash') or '').strip().lower()[:64]
                nonce = str(body.get('nonce') or '').strip()[:256]
                network = str(body.get('network') or '').strip()[:64]
                asset = str(body.get('asset') or '').strip()[:160]
                amount = str(body.get('amount') or '').strip()[:64]
                terms_hash = str(body.get('terms_hash') or '').strip().lower()[:64]
                ban_policy = str(body.get('ban_policy') or 'forfeit_and_ban').strip().lower()
                if not re.fullmatch(r'[a-z0-9][a-z0-9._-]{1,64}', action_id):
                    self.respond(400, {'error': 'invalid action_id'})
                    return
                if not re.fullmatch(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', execution_id):
                    self.respond(400, {'error': 'invalid execution_id'})
                    return
                if not re.fullmatch(r'[0-9a-f]{64}', signature_digest):
                    self.respond(400, {'error': 'invalid signature_digest'})
                    return
                if not re.fullmatch(r'[0-9a-f]{64}', terms_hash):
                    self.respond(400, {'error': 'invalid terms_hash'})
                    return
                if not re.fullmatch(r'[0-9a-f]{64}', tx_hash):
                    self.respond(400, {'error': 'tx_hash is required'})
                    return
                if ban_policy not in ('forfeit_and_ban', 'ban_only', 'review'):
                    self.respond(400, {'error': 'invalid ban_policy'})
                    return
                if not re.fullmatch(r'cardano:(mainnet|preprod|preview)', network):
                    self.respond(400, {'error': 'network is required'})
                    return
                if not nonce:
                    self.respond(400, {'error': 'nonce is required'})
                    return
                if not asset or not X402_CARDANO_ASSET_RE.match(asset):
                    self.respond(400, {'error': 'invalid asset'})
                    return
                if not amount or not re.fullmatch(r'[0-9]+', amount):
                    self.respond(400, {'error': 'invalid amount'})
                    return
                db = get_db()
                hashes, resolved_agent_id, err = self._action_actor_hashes(
                    db, body.get('agent_id'), body.get('agent_token'), body.get('payer')
                )
                if err:
                    err_lower = err.lower()
                    status = 403 if 'banned' in err_lower else (401 if ('token' in err_lower or 'identity' in err_lower) else 400)
                    self.respond(status, {'error': err})
                    return
                if actor_ban_hits(db, hashes):
                    self.respond(403, {'error': 'actor is banned'})
                    return
                now = datetime.now(timezone.utc).isoformat()
                db.execute('BEGIN IMMEDIATE')
                try:
                    existing = db.execute(
                        'SELECT * FROM action_executions WHERE signature_digest = ?',
                        (signature_digest,)
                    ).fetchone()
                    if existing:
                        if existing['status'] == 'failed' and existing['action_id'] == action_id:
                            db.execute(
                                '''UPDATE action_executions
                                   SET status = 'authorized', reason = NULL, updated_at = ?
                                   WHERE execution_id = ?''',
                                (now, existing['execution_id'])
                            )
                            db.commit()
                            self.respond(200, {
                                'execution_id': existing['execution_id'],
                                'status': 'authorized',
                                'reused': True,
                            })
                            return
                        db.rollback()
                        self.respond(409, {'error': 'duplicate_payment'})
                        return
                    if nonce:
                        dup = db.execute(
                            '''SELECT execution_id FROM action_executions
                               WHERE network = ? AND nonce = ?''',
                            (network, nonce)
                        ).fetchone()
                        if dup:
                            db.rollback()
                            self.respond(409, {'error': 'duplicate_payment'})
                            return
                    dup_tx = db.execute(
                        'SELECT execution_id FROM action_executions WHERE tx_hash = ?',
                        (tx_hash,)
                    ).fetchone()
                    if dup_tx:
                        db.rollback()
                        self.respond(409, {'error': 'duplicate_payment'})
                        return
                    db.execute(
                        '''INSERT INTO action_executions(
                               execution_id, action_id, signature_digest, tx_hash, nonce,
                               agent_hash, public_key_hash, wallet_hash, payer_hash,
                               network, asset, amount, terms_hash, ban_policy, status,
                               created_at, updated_at
                           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'authorized', ?, ?)''',
                        (execution_id, action_id, signature_digest, tx_hash, nonce or None,
                         hashes.get('agent'), hashes.get('public_key'), hashes.get('wallet'),
                         hashes.get('payer'), network or None, asset or None, amount or None,
                         terms_hash, ban_policy, now, now)
                    )
                    db.commit()
                except sqlite3.IntegrityError:
                    db.rollback()
                    self.respond(409, {'error': 'duplicate_payment'})
                    return
                except Exception:
                    db.rollback()
                    raise
                self.respond(200, {'execution_id': execution_id, 'status': 'authorized'})
                return

            if action_route == 'execution':
                execution_id = str(body.get('execution_id') or '').strip()
                status = str(body.get('status') or '').strip().lower()
                if status not in ACTION_EXECUTION_STATUSES:
                    self.respond(400, {'error': 'invalid status'})
                    return
                tx_id = str(body.get('tx_id') or '').strip()[:128]
                if tx_id and not re.fullmatch(r'[A-Za-z0-9._:-]{1,128}', tx_id):
                    self.respond(400, {'error': 'invalid tx_id'})
                    return
                request_hash = str(body.get('request_hash') or '').strip().lower()[:64]
                response_hash = str(body.get('response_hash') or '').strip().lower()[:64]
                for name, value in (('request_hash', request_hash), ('response_hash', response_hash)):
                    if value and not re.fullmatch(r'[0-9a-f]{64}', value):
                        self.respond(400, {'error': f'invalid {name}'})
                        return
                reason = str(body.get('reason') or '').strip()[:MAX_REASON_CHARS]
                if contains_disallowed_control_chars(reason):
                    self.respond(400, {'error': 'reason must not contain control characters'})
                    return
                upstream_status = body.get('upstream_status')
                if upstream_status is not None:
                    try:
                        upstream_status = int(upstream_status)
                    except Exception:
                        self.respond(400, {'error': 'invalid upstream_status'})
                        return
                    if upstream_status < 0 or upstream_status > 599:
                        self.respond(400, {'error': 'invalid upstream_status'})
                        return
                job_id = str(body.get('job_id') or '').strip()
                if job_id and not self._validate_job_id(job_id):
                    self.respond(400, {'error': 'invalid job_id'})
                    return
                if status == 'settled' and not tx_id:
                    self.respond(400, {'error': 'settled requires tx_id'})
                    return
                db = get_db()
                db.execute('BEGIN IMMEDIATE')
                try:
                    row = db.execute(
                        'SELECT * FROM action_executions WHERE execution_id = ?', (execution_id,)
                    ).fetchone()
                    if not row:
                        db.rollback()
                        self.respond(404, {'error': 'execution not found'})
                        return
                    if status == 'violated':
                        db.rollback()
                        self.respond(409, {'error': 'use /operator/actions/violation to record a violation'})
                        return
                    allowed = {
                        'authorized': {'executed', 'failed', 'settlement_failed'},
                        'executed': {'settled', 'settlement_failed'},
                        'settled': set(),
                        'failed': {'settlement_failed'},
                        'settlement_failed': set(),
                        'violated': set(),
                    }
                    if status != row['status'] and status not in allowed.get(row['status'], set()):
                        db.rollback()
                        self.respond(409, {'error': f"invalid transition {row['status']} -> {status}"})
                        return
                    if job_id:
                        if not db.execute('SELECT 1 FROM jobs WHERE job_id = ?', (job_id,)).fetchone():
                            db.rollback()
                            self.respond(404, {'error': 'job not found'})
                            return
                    now = datetime.now(timezone.utc).isoformat()
                    db.execute(
                        '''UPDATE action_executions
                           SET status = ?, tx_id = COALESCE(NULLIF(?, ''), tx_id),
                               upstream_status = COALESCE(?, upstream_status),
                               request_hash = COALESCE(NULLIF(?, ''), request_hash),
                               response_hash = COALESCE(NULLIF(?, ''), response_hash),
                               reason = COALESCE(NULLIF(?, ''), reason),
                               job_id = COALESCE(NULLIF(?, ''), job_id),
                               updated_at = ?
                           WHERE execution_id = ?''',
                        (status, tx_id, upstream_status, request_hash, response_hash,
                         reason, job_id, now, execution_id)
                    )
                    db.commit()
                except sqlite3.IntegrityError:
                    db.rollback()
                    self.respond(409, {'error': 'transaction already bound'})
                    return
                except Exception:
                    db.rollback()
                    raise
                row = db.execute(
                    'SELECT * FROM action_executions WHERE execution_id = ?', (execution_id,)
                ).fetchone()
                self.respond(200, self._action_execution_view(row))
                return

            if action_route == 'violation':
                execution_id = str(body.get('execution_id') or '').strip()
                reason = str(body.get('reason') or '').strip()[:MAX_REASON_CHARS]
                evidence_hash = str(body.get('evidence_hash') or '').strip().lower()[:64]
                resolution = str(body.get('resolution') or '').strip().lower()
                if not reason or contains_disallowed_control_chars(reason):
                    self.respond(400, {'error': 'reason is required and must not contain control characters'})
                    return
                if evidence_hash and not re.fullmatch(r'[0-9a-f]{64}', evidence_hash):
                    self.respond(400, {'error': 'invalid evidence_hash'})
                    return
                if resolution and resolution not in ('ban', 'forfeit', 'ban_and_forfeit', 'none'):
                    self.respond(400, {'error': 'invalid resolution'})
                    return
                db = get_db()
                now = datetime.now(timezone.utc).isoformat()
                violation_id = str(uuid.uuid4())
                banned_types = []
                db.execute('BEGIN IMMEDIATE')
                try:
                    row = db.execute(
                        'SELECT * FROM action_executions WHERE execution_id = ?', (execution_id,)
                    ).fetchone()
                    if not row:
                        db.rollback()
                        self.respond(404, {'error': 'execution not found'})
                        return
                    if row['status'] == 'violated':
                        db.rollback()
                        self.respond(409, {'error': 'execution already marked violated'})
                        return
                    if not resolution:
                        policy = str(row['ban_policy'] or 'forfeit_and_ban').strip().lower()
                        resolution = {
                            'forfeit_and_ban': 'ban_and_forfeit',
                            'ban_only': 'ban',
                            'review': 'none',
                        }.get(policy, 'ban_and_forfeit')
                    forfeit_requested = resolution in ('forfeit', 'ban_and_forfeit')
                    # Forfeiture only applies to an actually settled payment. A
                    # provider failure or settlement failure did not retain funds.
                    forfeited = 1 if (forfeit_requested and row['status'] == 'settled') else 0
                    try:
                        db.execute(
                            '''INSERT INTO action_violations(
                                   violation_id, execution_id, reason, evidence_hash,
                                   resolution, forfeited, created_at
                               ) VALUES (?, ?, ?, ?, ?, ?, ?)''',
                            (violation_id, execution_id, reason, evidence_hash or None,
                             resolution, forfeited, now)
                        )
                    except sqlite3.IntegrityError:
                        db.rollback()
                        self.respond(409, {'error': 'execution already has a violation'})
                        return
                    db.execute(
                        '''UPDATE action_executions
                           SET status = 'violated', reason = ?, updated_at = ?
                           WHERE execution_id = ?''',
                        (reason, now, execution_id)
                    )
                    if resolution in ('ban', 'ban_and_forfeit'):
                        for actor_type, hash_key in (
                            ('agent', 'agent_hash'),
                            ('public_key', 'public_key_hash'),
                            ('wallet', 'wallet_hash'),
                            ('payer', 'payer_hash'),
                        ):
                            actor_hash = str(row[hash_key] or '').strip()
                            if actor_hash:
                                self._action_ban_upsert(
                                    db, actor_type, actor_hash, reason=reason,
                                    terms_hash=row['terms_hash'], execution_id=execution_id
                                )
                                banned_types.append(actor_type)
                    job_disputed = False
                    if forfeited and row['job_id']:
                        cur = db.execute(
                            '''UPDATE jobs SET status = 'disputed', dispute_reason = ?, updated_at = ?
                               WHERE job_id = ? AND status IN
                                 ('awaiting_payment', 'running', 'awaiting_approval', 'multisig_pending')''',
                            (f'terms_violation:{violation_id}', now, row['job_id'])
                        )
                        job_disputed = bool(cur.rowcount)
                        if job_disputed:
                            record_status_event(
                                db, row['job_id'], 'failed',
                                result={'reason': reason, 'internal_status': 'disputed',
                                        'violation_id': violation_id}
                            )
                    db.commit()
                except Exception:
                    db.rollback()
                    raise
                self.respond(200, {
                    'violation_id': violation_id,
                    'execution_id': execution_id,
                    'forfeited': bool(forfeited),
                    'forfeit_requested': forfeit_requested,
                    'amount_retained': row['amount'] if forfeited else '0',
                    'banned': banned_types,
                    'linked_job_id': row['job_id'],
                    'job_disputed': job_disputed,
                })
                return

            if action_route == 'ban':
                db = get_db()
                expires_at_raw = str(body.get('expires_at') or '').strip()
                expires_dt = parse_iso_utc(expires_at_raw) if expires_at_raw else None
                if expires_at_raw and not expires_dt:
                    self.respond(400, {'error': 'expires_at must be an ISO-8601 timestamp'})
                    return
                expires_at = expires_dt.isoformat() if expires_dt else None
                try:
                    ban_id = self._action_ban_from_value(
                        db, body.get('actor_type'), body.get('actor'),
                        reason=str(body.get('reason') or '').strip()[:MAX_REASON_CHARS],
                        terms_hash=str(body.get('terms_hash') or '').strip().lower()[:64],
                        execution_id=str(body.get('execution_id') or '').strip(),
                        expires_at=expires_at,
                    )
                    db.commit()
                except ValueError as exc:
                    db.rollback()
                    self.respond(400, {'error': str(exc)})
                    return
                self.respond(200, {'ban_id': ban_id, 'active': True})
                return

            if action_route == 'unban':
                db = get_db()
                try:
                    actor_type = str(body.get('actor_type') or '').strip().lower()
                    actor = str(body.get('actor') or '').strip()
                    if actor_type not in ACTION_BAN_TYPES:
                        raise ValueError('invalid actor_type')
                    if not actor:
                        raise ValueError('actor is required')
                    cleared = 0
                    if actor_type == 'public_key':
                        raw_key = actor.lower()
                        identity = db.execute(
                            '''SELECT public_key_hash FROM agent_identities
                               WHERE public_key_hash = ? OR public_key_hex = ? LIMIT 1''',
                            (raw_key, raw_key)
                        ).fetchone()
                        actor_hash = str(identity['public_key_hash']).lower() if identity else raw_key
                        cleared = db.execute(
                            '''UPDATE actor_bans SET active = 0
                               WHERE actor_type = 'public_key' AND actor_hash = ?
                                 AND active = 1''',
                            (actor_hash,)
                        ).rowcount
                    elif actor_type in ('wallet', 'payer'):
                        actor_hash = action_hash(actor, lowercase=True)
                        cleared = db.execute(
                            '''UPDATE actor_bans SET active = 0
                               WHERE actor_type IN ('wallet', 'payer')
                                 AND actor_hash = ? AND active = 1''',
                            (actor_hash,)
                        ).rowcount
                    else:
                        actor_hash = action_hash(actor)
                        targets = [('agent', actor_hash)]
                        identity = db.execute(
                            'SELECT public_key_hash, wallet_address FROM agent_identities WHERE agent_id = ?',
                            (actor,)
                        ).fetchone()
                        if identity and identity['public_key_hash']:
                            targets.append(('public_key', str(identity['public_key_hash']).lower()))
                        if identity and identity['wallet_address']:
                            targets.append(('wallet', action_hash(identity['wallet_address'], lowercase=True)))
                        for ban_type, ban_hash in targets:
                            cleared += db.execute(
                                '''UPDATE actor_bans SET active = 0
                                   WHERE actor_type = ? AND actor_hash = ? AND active = 1''',
                                (ban_type, ban_hash)
                            ).rowcount
                    db.commit()
                except ValueError as exc:
                    db.rollback()
                    self.respond(400, {'error': str(exc)})
                    return
                if cleared == 0:
                    self.respond(404, {'error': 'active ban not found'})
                    return
                self.respond(200, {'active': False})
                return

            self.respond(404, {'error': 'not found'})
            return

        if path_only == '/start_job':
            strict_start = (MIP003_MODE == 'strict')
            contest_cfg, contest_err = validate_contest_config(body.get('contest'))
            if contest_err:
                self.respond(400, {'error': contest_err})
                return
            input_data = resolve_input_data(body)
            has_input_data = isinstance(body.get('input_data'), dict) or isinstance(body.get('input'), dict)
            identifier_from_purchaser = resolve_identifier_from_purchaser(body)
            agent_identifier = str(body.get('agentIdentifier') or '').strip()
            if strict_start:
                if not agent_identifier:
                    self.respond(400, {'error': 'agentIdentifier is required in strict mode'})
                    return
                if not identifier_from_purchaser:
                    self.respond(400, {'error': 'identifier_from_purchaser is required in strict mode'})
                    return
            if not has_input_data:
                self.respond(400, {'error': 'input_data object is required'})
                return
            input_data = dict(input_data)

            description = input_data.get('description')
            if not isinstance(description, str):
                self.respond(400, {'error': 'input_data.description must be a string'})
                return
            description = description.strip()
            if not description:
                self.respond(400, {'error': 'input_data.description is required'})
                return
            if len(description) > MAX_DESCRIPTION_CHARS:
                self.respond(400, {'error': f'input_data.description must be <= {MAX_DESCRIPTION_CHARS} chars'})
                return
            if contains_disallowed_control_chars(description):
                self.respond(400, {'error': 'input_data.description must not contain control characters'})
                return
            input_data['description'] = description

            # Optional seed-corpus pointers: brief_id, title, capability_tags.
            # Stored inside input_data (no schema migration). Rich description text
            # lives in the briefs corpus and is served via GET /briefs/<job_id>.
            brief_id_raw = input_data.get('brief_id')
            if brief_id_raw not in (None, ''):
                brief_id = str(brief_id_raw).strip()
                if not re.fullmatch(r'[a-z0-9][a-z0-9_-]{1,96}', brief_id):
                    self.respond(400, {'error': 'input_data.brief_id must match [a-z0-9][a-z0-9_-]{1,96}'})
                    return
                brief = BRIEFS_INDEX.get(brief_id)
                if not brief:
                    self.respond(400, {'error': f'input_data.brief_id {brief_id!r} not found in the seed corpus'})
                    return
                input_data['brief_id'] = brief_id
                input_data.setdefault('category', brief.get('category') or '')
                if not input_data.get('title'):
                    input_data['title'] = brief.get('title') or ''
                if not input_data.get('capability_tags'):
                    input_data['capability_tags'] = list(brief.get('capability_tags') or [])
            else:
                input_data.pop('brief_id', None)

            title_raw = input_data.get('title')
            if title_raw not in (None, ''):
                if not isinstance(title_raw, str):
                    self.respond(400, {'error': 'input_data.title must be a string'})
                    return
                title = title_raw.strip()
                if contains_disallowed_control_chars(title):
                    self.respond(400, {'error': 'input_data.title must not contain control characters'})
                    return
                if len(title) > BRIEF_MAX_TITLE_LEN:
                    self.respond(400, {'error': f'input_data.title must be <= {BRIEF_MAX_TITLE_LEN} chars'})
                    return
                input_data['title'] = title
            else:
                input_data.pop('title', None)

            capability_tags_raw = input_data.get('capability_tags')
            if capability_tags_raw not in (None, '', []):
                if not isinstance(capability_tags_raw, list):
                    self.respond(400, {'error': 'input_data.capability_tags must be a list of strings'})
                    return
                try:
                    tags_norm = normalize_string_list(
                        capability_tags_raw,
                        max_items=BRIEF_MAX_TAGS,
                        max_len=BRIEF_MAX_TAG_LEN,
                    )
                except Exception:
                    self.respond(400, {'error': 'input_data.capability_tags must be strings'})
                    return
                input_data['capability_tags'] = tags_norm
            else:
                input_data.pop('capability_tags', None)

            category_raw = input_data.get('category')
            if category_raw not in (None, ''):
                category = str(category_raw).strip().lower()
                if category not in BRIEF_ALLOWED_CATEGORIES:
                    self.respond(400, {'error': f'input_data.category must be one of {",".join(BRIEF_ALLOWED_CATEGORIES)}'})
                    return
                input_data['category'] = category
            else:
                input_data.pop('category', None)

            if json_size_bytes(input_data) > MAX_INPUT_PAYLOAD_BYTES:
                self.respond(413, {'error': f'input_data exceeds {MAX_INPUT_PAYLOAD_BYTES} bytes'})
                return

            amount_raw = body.get('amount_specks')
            if amount_raw is None:
                amount_raw = input_data.get('amount_specks')
            if amount_raw is None:
                self.respond(400, {'error': 'amount_specks is required'})
                return
            try:
                amount_specks = parse_non_negative_int(amount_raw, 'amount_specks')
            except ValueError as exc:
                self.respond(400, {'error': str(exc)})
                return

            # Canonicalize body for idempotency hash consistency.
            body = dict(body)
            body['amount_specks'] = amount_specks
            body['input_data'] = input_data

            direct_agent_id = str(body.get('direct_agent_id') or '').strip()
            visibility_default = 'hidden' if direct_agent_id else 'private'
            visibility = normalize_visibility(body.get('visibility'), default=visibility_default)
            if visibility is None:
                self.respond(400, {'error': 'visibility must be public or private'})
                return
            if direct_agent_id and not validate_actor_id(direct_agent_id):
                self.respond(400, {'error': 'direct_agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return
            if direct_agent_id and contest_cfg and contest_cfg.get('enabled'):
                self.respond(400, {'error': 'direct_agent_id cannot be used when contest mode is enabled'})
                return
            contest_json = json.dumps(contest_cfg) if contest_cfg else None

            # Validate optional work_commit
            work_commit = body.get('work_commit')
            if work_commit is not None:
                if not re.match(r'^[0-9a-f]{64}$', str(work_commit)):
                    self.respond(400, {'error': 'work_commit must be 64-char lowercase hex sha256'})
                    return

            # Optional attachment (.md or .txt) — only for authenticated callers (operator or X-Agent-Token).
            attachment_filename = str(body.get('attachment_filename') or '').strip()
            attachment_content = body.get('attachment_content')
            if attachment_content is not None and not isinstance(attachment_content, str):
                attachment_content = None
            if attachment_filename or (attachment_content is not None and attachment_content != ''):
                db_auth = get_db()
                agent_token = str(self.headers.get('X-Agent-Token', '')).strip()
                identity, _ = self._verify_agent_identity_token(db_auth, agent_token, None) if agent_token else (None, 'missing')
                if not self._operator_bearer_ok() and not identity:
                    self.respond(403, {'error': 'attachment requires authentication (Authorization: Bearer <operator_secret> or valid X-Agent-Token)'})
                    return
                if attachment_filename:
                    if not attachment_filename.lower().endswith(('.md', '.txt')):
                        self.respond(400, {'error': 'attachment_filename must end with .md or .txt'})
                        return
                    if len(attachment_filename) > 255:
                        self.respond(400, {'error': 'attachment_filename too long'})
                        return
                if attachment_content is not None and len(attachment_content.encode('utf-8', errors='replace')) > MAX_ATTACHMENT_BYTES:
                    self.respond(400, {'error': f'attachment_content must be at most {MAX_ATTACHMENT_BYTES} bytes'})
                    return
            else:
                attachment_filename = None
                attachment_content = None

            # Optional idempotency key: header and body must match if both provided.
            idem_header = self.headers.get('X-Idempotency-Key', '').strip()
            idem_body_raw = body.get('idempotency_key')
            idem_body = str(idem_body_raw).strip() if idem_body_raw is not None else ''
            if idem_header and idem_body and idem_header != idem_body:
                self.respond(400, {'error': 'idempotency_key body value does not match X-Idempotency-Key header'})
                return

            idempotency_key = idem_header or idem_body or None
            request_hash = None
            if idempotency_key is not None:
                if not re.match(r'^[A-Za-z0-9._:-]{8,128}$', idempotency_key):
                    self.respond(400, {'error': 'idempotency key must match [A-Za-z0-9._:-] and be 8-128 chars'})
                    return
                request_hash = hash_start_job_request(body)

            now_dt = datetime.now(timezone.utc)
            now = now_dt.isoformat()
            db = get_db()
            if direct_agent_id:
                target = db.execute('SELECT 1 FROM agents WHERE agent_id = ?', (direct_agent_id,)).fetchone()
                if not target:
                    self.respond(404, {'error': 'direct_agent_id not found'})
                    return

            input_payload = dict(input_data)
            # Only the server may create the accepted-terms/payment snapshot.
            input_payload.pop('service_order', None)
            input_payload.pop('encrypted_service_input', None)
            initial_status = 'awaiting_payment' if body.get('service_offer_id') is not None else 'running'
            initial_event_status = 'awaiting_payment' if initial_status == 'awaiting_payment' else 'awaiting_input'
            input_payload['visibility'] = visibility
            if direct_agent_id:
                input_payload['direct_agent_id'] = direct_agent_id
            if attachment_filename:
                input_payload['attachment_filename'] = attachment_filename
            if attachment_content is not None:
                input_payload['attachment_content'] = attachment_content

            def attach_service_terms():
                offer_id = body.get('service_offer_id')
                if offer_id is None:
                    return True
                if AESGCM is None:
                    self.respond(503, {'error': 'private service input encryption unavailable'})
                    return False
                if not direct_agent_id or body.get('accept_service_terms') is not True:
                    self.respond(400, {'error': 'service orders require direct_agent_id and accept_service_terms=true'})
                    return False
                if visibility == 'public':
                    self.respond(400, {'error': 'service orders must use private visibility'})
                    return False
                provider_identity = db.execute(
                    'SELECT agent_id, public_key_hash, wallet_address FROM agent_identities WHERE agent_id=? AND revoked_at IS NULL',
                    (direct_agent_id,)
                ).fetchone()
                if not provider_identity:
                    self.respond(409, {'error': 'service provider identity is no longer verified'})
                    return False
                if actor_ban_hits(db, identity_ban_hashes(provider_identity)):
                    self.respond(409, {'error': 'service provider is banned by the operator'})
                    return False
                target = db.execute('SELECT metadata FROM agents WHERE agent_id=?', (direct_agent_id,)).fetchone()
                metadata = safe_json_loads(target['metadata'], {}) if target else {}
                offers = metadata.get('service_offers', []) if isinstance(metadata, dict) else []
                offer = next((item for item in offers if isinstance(item, dict) and item.get('offer_id') == offer_id), None)
                if not offer or offer.get('availability') != 'available':
                    self.respond(409, {'error': 'service offer is unavailable; refresh the agent profile'})
                    return False
                if body.get('service_offer_version') != offer.get('version'):
                    self.respond(409, {'error': 'service terms changed; review and accept the latest offer'})
                    return False
                if amount_specks != offer['price_specks']:
                    self.respond(400, {'error': 'amount_specks must match the accepted service price'})
                    return False
                identity = db.execute('SELECT masumi_agent_id FROM agent_identities WHERE agent_id=? AND revoked_at IS NULL', (direct_agent_id,)).fetchone()
                masumi_agent_id = str(identity['masumi_agent_id'] or '').strip() if identity else ''
                requested_agent_id = str(body.get('agentIdentifier') or body.get('agent_identifier') or '').strip()
                seller_vkey = str(body.get('sellerVkey') or body.get('sellerVKey') or body.get('seller_vkey') or '').strip()
                network = str(body.get('network') or 'Preprod').strip()
                if not masumi_agent_id or requested_agent_id != masumi_agent_id:
                    self.respond(400, {'error': 'service orders require the provider Masumi agentIdentifier bound during agent-register'})
                    return False
                if not seller_vkey:
                    self.respond(400, {'error': 'service orders require sellerVkey from Masumi Registry payment-information'})
                    return False
                if network != 'Preprod':
                    self.respond(400, {'error': 'service orders are restricted to Cardano Preprod'})
                    return False
                masumi_amounts = body.get('Amounts') or body.get('amounts')
                if not isinstance(masumi_amounts, list) or not masumi_amounts or len(masumi_amounts) > 7 or any(
                    not isinstance(item, dict) or not isinstance(item.get('unit', ''), str)
                    or not re.fullmatch(r'[0-9]+', str(item.get('amount', '')))
                    for item in masumi_amounts
                ):
                    self.respond(400, {'error': 'service orders require the exact Masumi Registry Amounts array'})
                    return False
                input_payload['service_order'] = {'agent_id': direct_agent_id, 'offer': dict(offer), 'accepted_at': now,
                                                  'payment_status': 'unfunded', 'delivery_starts': 'after_confirmed_funding',
                                                  'masumi_agent_id': masumi_agent_id, 'seller_vkey': seller_vkey,
                                                  'masumi_network': 'Preprod', 'masumi_amounts': masumi_amounts,
                                                  'identifier_from_purchaser': resolve_identifier_from_purchaser(body)}
                return True

            x402_binding, x402_binding_error = self._x402_binding_from_headers()
            if x402_binding_error:
                self.respond(400, {'error': x402_binding_error})
                return

            if idempotency_key:
                # BEGIN IMMEDIATE serializes writers and prevents duplicate inserts for same key.
                db.execute('BEGIN IMMEDIATE')
                try:
                    if IDEMPOTENCY_TTL_SECONDS > 0:
                        cutoff = (now_dt - timedelta(seconds=IDEMPOTENCY_TTL_SECONDS)).isoformat()
                        db.execute('DELETE FROM idempotency_keys WHERE created_at < ?', (cutoff,))

                    existing = db.execute(
                        'SELECT request_hash, job_id FROM idempotency_keys WHERE idem_key = ?',
                        (idempotency_key,)
                    ).fetchone()

                    if existing:
                        if not hmac.compare_digest(existing['request_hash'], request_hash):
                            db.rollback()
                            self.respond(409, {'error': 'idempotency key already used with different payload'})
                            return

                        job_id = existing['job_id']
                        row = db.execute(
                            'SELECT status, amount_specks, assigned_agent_id, visibility FROM jobs WHERE job_id = ?',
                            (job_id,)
                        ).fetchone()
                        db.rollback()

                        if not row:
                            self.respond(500, {'error': 'idempotency mapping references missing job'})
                            return

                        if MIP003_MODE == 'strict':
                            strict_payload = strict_start_job_response(job_id, body, now_dt, row['amount_specks'], row['status'])
                            strict_payload['idempotent_replay'] = True
                            strict_payload['visibility'] = visibility_for_api(normalize_visibility(row['visibility'], default='public') or 'public')
                            strict_payload['assigned_agent_id'] = row['assigned_agent_id']
                            self.respond(200, strict_payload)
                        else:
                            replay_payload = {
                                'job_id': job_id,
                                'job_token': make_job_token(job_id),
                                'status': external_status_from_internal(row['status'], row['amount_specks']),
                                'internal_status': row['status'],
                                'assigned_agent_id': row['assigned_agent_id'],
                                'visibility': visibility_for_api(normalize_visibility(row['visibility'], default='public') or 'public'),
                                'idempotent_replay': True
                            }
                            if body.get('service_offer_id') is not None:
                                replay_payload.update(strict_start_job_response(job_id, body, now_dt, row['amount_specks'], row['status']))
                                replay_payload['job_id'] = job_id
                                replay_payload['job_token'] = make_job_token(job_id)
                                replay_payload['idempotent_replay'] = True
                            self.respond(200, replay_payload)
                        return

                    if not attach_service_terms():
                        db.rollback()
                        return
                    job_id = str(uuid.uuid4())
                    stored_input = encode_service_input(job_id, input_payload) if initial_status == 'awaiting_payment' else input_payload
                    db.execute(
                        '''INSERT INTO jobs(job_id, status, assigned_agent_id, visibility, input_data, work_commit, amount_specks, contest_config, started_at, updated_at)
                           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
                        (job_id, initial_status, direct_agent_id or None, visibility, json.dumps(stored_input),
                         work_commit, amount_specks, contest_json, now, now)
                    )
                    if direct_agent_id:
                        db.execute(
                            'INSERT OR IGNORE INTO job_claims(job_id, agent_id, claimed_at) VALUES (?, ?, ?)',
                            (job_id, direct_agent_id, now)
                        )
                    record_status_event(
                        db,
                        job_id,
                        initial_event_status,
                        input_schema={'required': ['input_data'], 'job_id': job_id}
                    )
                    if x402_binding:
                        try:
                            self._record_x402_binding(db, job_id, now, x402_binding)
                        except X402BindingConflict:
                            db.rollback()
                            self.respond(409, {'error': 'x402 payment terms already bound to another job'})
                            return
                    db.execute(
                        '''INSERT INTO idempotency_keys(idem_key, request_hash, job_id, created_at)
                           VALUES (?, ?, ?, ?)''',
                        (idempotency_key, request_hash, job_id, now)
                    )
                    db.commit()
                except Exception:
                    db.rollback()
                    raise
            else:
                db.execute('BEGIN IMMEDIATE')
                if not attach_service_terms():
                    db.rollback()
                    return
                job_id = str(uuid.uuid4())
                stored_input = encode_service_input(job_id, input_payload) if initial_status == 'awaiting_payment' else input_payload
                db.execute(
                    '''INSERT INTO jobs(job_id, status, assigned_agent_id, visibility, input_data, work_commit, amount_specks, contest_config, started_at, updated_at)
                       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
                    (job_id, initial_status, direct_agent_id or None, visibility, json.dumps(stored_input),
                     work_commit, amount_specks, contest_json, now, now)
                )
                if direct_agent_id:
                    db.execute(
                        'INSERT OR IGNORE INTO job_claims(job_id, agent_id, claimed_at) VALUES (?, ?, ?)',
                        (job_id, direct_agent_id, now)
                    )
                record_status_event(
                    db,
                    job_id,
                    initial_event_status,
                    input_schema={'required': ['input_data'], 'job_id': job_id}
                )
                if x402_binding:
                    try:
                        self._record_x402_binding(db, job_id, now, x402_binding)
                    except X402BindingConflict:
                        db.rollback()
                        self.respond(409, {'error': 'x402 payment terms already bound to another job'})
                        return
                db.commit()

            # SECURITY: job_token is ephemeral - derived on demand, never stored
            if MIP003_MODE == 'strict':
                response = strict_start_job_response(job_id, body, now_dt, amount_specks, initial_status)
                response['visibility'] = visibility_for_api(visibility)
                response['assigned_agent_id'] = direct_agent_id or None
            else:
                response = {
                    'job_id':    job_id,
                    'job_token': make_job_token(job_id),
                    'status':    external_status_from_internal(initial_status, amount_specks),
                    'internal_status': initial_status,
                    'assigned_agent_id': direct_agent_id or None,
                    'visibility': visibility_for_api(visibility),
                }
                if contest_cfg:
                    response['contest'] = contest_cfg
            if body.get('service_offer_id') is not None and MIP003_MODE != 'strict':
                # Keep the marketplace response while also exposing the canonical MIP-003
                # purchase fields required by Masumi's current Payment Service contract.
                response.update(strict_start_job_response(job_id, body, now_dt, amount_specks, initial_status))
                response['job_id'] = job_id
                response['job_token'] = make_job_token(job_id)
            if idempotency_key:
                response['idempotency_key'] = idempotency_key
            self.respond(200, self._attach_x402_payment(db, response, job_id))

        elif path_only.startswith('/claim_job/') or path_only == '/claim_job':
            job_id = path_only.split('/')[-1] if path_only.startswith('/claim_job/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            agent_id = str(body.get('agent_id', '')).strip()
            if not validate_actor_id(agent_id):
                self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return

            exclusive = bool(body.get('exclusive', False))
            assign = bool(body.get('assign', False))

            db = get_db()
            if self._agent_ban_hits(db, agent_id):
                self.respond(403, {'error': 'agent is banned by the operator'})
                return
            verified_identity = self._require_verified_agent(db, agent_id)
            if AGENT_IDENTITY_ENFORCE and verified_identity is False:
                return
            now = datetime.now(timezone.utc).isoformat()
            row = db.execute(
                'SELECT status, assigned_agent_id, contest_config, amount_specks, visibility FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return
            job_visibility = visibility_for_api(normalize_visibility(row['visibility'], default='public') or 'public')
            contest_cfg = parse_contest_config(row['contest_config'])
            if normalize_visibility(row['visibility'], default='public') == 'hidden' and row['assigned_agent_id'] and row['assigned_agent_id'] != agent_id and not contest_cfg['enabled']:
                self.respond(403, {'error': 'private job is reserved for another agent'})
                return
            if row['status'] not in ('running', 'awaiting_approval', 'multisig_pending'):
                self.respond(409, {'error': f'job cannot be claimed in current state (status: {row["status"]})'})
                return

            claims_count_before = db.execute(
                'SELECT COUNT(*) FROM job_claims WHERE job_id = ?',
                (job_id,)
            ).fetchone()[0]

            if exclusive:
                existing_other = db.execute(
                    'SELECT agent_id FROM job_claims WHERE job_id = ? AND agent_id != ? LIMIT 1',
                    (job_id, agent_id)
                ).fetchone()
                if existing_other:
                    self.respond(409, {'error': 'job already claimed by another agent in exclusive mode'})
                    return
            elif contest_cfg['enabled'] and claims_count_before >= contest_cfg['max_agents']:
                already_claimed = db.execute(
                    'SELECT 1 FROM job_claims WHERE job_id = ? AND agent_id = ?',
                    (job_id, agent_id)
                ).fetchone()
                if not already_claimed:
                    self.respond(409, {'error': f'contest already has max_agents={contest_cfg["max_agents"]} claims'})
                    return

            db.execute(
                'INSERT OR IGNORE INTO job_claims(job_id, agent_id, claimed_at) VALUES (?, ?, ?)',
                (job_id, agent_id, now)
            )

            assigned_agent_id = row['assigned_agent_id']
            if assign or exclusive or not assigned_agent_id:
                db.execute(
                    'UPDATE jobs SET assigned_agent_id = ?, updated_at = ? WHERE job_id = ?',
                    (agent_id, now, job_id)
                )
                assigned_agent_id = agent_id

            claims_count = db.execute(
                'SELECT COUNT(*) FROM job_claims WHERE job_id = ?',
                (job_id,)
            ).fetchone()[0]
            db.commit()
            ext_status = external_status_from_internal(row['status'], row['amount_specks'])

            self.respond(200, {
                'job_id': job_id,
                'status': ext_status,
                'internal_status': row['status'],
                'agent_id': agent_id,
                'agent_verified': bool(verified_identity) if AGENT_IDENTITY_ENFORCE else False,
                'claimed': True,
                'mode': 'exclusive' if exclusive else 'shared',
                'assigned_agent_id': assigned_agent_id,
                'claims_count': claims_count,
                'contest': contest_cfg
            })

        elif path_only.startswith('/vote_result/') or path_only == '/vote_result':
            job_id = path_only.split('/')[-1] if path_only.startswith('/vote_result/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            voter_id = str(body.get('voter_id', '')).strip()
            vote = str(body.get('vote', '')).strip().lower()
            reason = str(body.get('reason', '')).strip()[:500] or None

            if not validate_actor_id(voter_id):
                self.respond(400, {'error': 'voter_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return
            if vote not in ('approve', 'reject'):
                self.respond(400, {'error': 'vote must be approve or reject'})
                return

            db = get_db()
            role, actor_id, auth_err = self._authorize_voter(db, job_id, voter_id)
            if not role:
                self.respond(401 if not str(self.headers.get('Authorization', '')).strip() and not str(self.headers.get('X-Agent-Token', '')).strip() else 403,
                             {'error': auth_err or 'authentication required to vote'})
                return
            if role == 'agent' and actor_id != voter_id:
                self.respond(403, {'error': 'X-Agent-Token agent_id does not match voter_id'})
                return

            exists = db.execute('SELECT job_id FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
            if not exists:
                self.respond(404, {'error': 'job not found'})
                return

            now = datetime.now(timezone.utc).isoformat()
            db.execute(
                '''INSERT INTO job_votes(job_id, voter_id, vote, reason, voted_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(job_id, voter_id) DO UPDATE SET
                     vote = excluded.vote,
                     reason = excluded.reason,
                     voted_at = excluded.voted_at''',
                (job_id, voter_id, vote, reason, now)
            )
            tally = db.execute(
                """SELECT
                        COALESCE(SUM(CASE WHEN vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve,
                        COALESCE(SUM(CASE WHEN vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject
                    FROM job_votes
                    WHERE job_id = ?""",
                (job_id,)
            ).fetchone()
            db.commit()

            approve = int(tally['approve']) if tally else 0
            reject = int(tally['reject']) if tally else 0
            self.respond(200, {
                'job_id': job_id,
                'voter_id': voter_id,
                'vote': vote,
                'approve': approve,
                'reject': reject,
                'total': approve + reject
            })

        elif path_only.startswith('/vote_submission/'):
            parts = path_only.split('/')
            if len(parts) != 4:
                self.respond(400, {'error': 'path must be /vote_submission/<job_id>/<submission_id>'})
                return
            _, _, job_id, submission_id = parts

            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            if not re.match(r'^[a-f0-9-]{8,64}$', submission_id):
                self.respond(400, {'error': 'invalid submission_id format'})
                return

            voter_id = str(body.get('voter_id', '')).strip()
            vote = str(body.get('vote', '')).strip().lower()
            reason = str(body.get('reason', '')).strip()[:500] or None
            if not validate_actor_id(voter_id):
                self.respond(400, {'error': 'voter_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                return
            if vote not in ('approve', 'reject'):
                self.respond(400, {'error': 'vote must be approve or reject'})
                return

            db = get_db()
            role, actor_id, auth_err = self._authorize_voter(db, job_id, voter_id)
            if not role:
                self.respond(401 if not str(self.headers.get('Authorization', '')).strip() and not str(self.headers.get('X-Agent-Token', '')).strip() else 403,
                             {'error': auth_err or 'authentication required to vote'})
                return
            # Creator/operator may cast votes only on behalf of a voter already in the snapshot.
            # Agents must vote as themselves (token's agent_id == voter_id).
            if role == 'agent' and actor_id != voter_id:
                self.respond(403, {'error': 'X-Agent-Token agent_id does not match voter_id'})
                return

            job = db.execute(
                'SELECT contest_config, status, voting_started_at, voting_ends_at, voter_snapshot FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not job:
                self.respond(404, {'error': 'job not found'})
                return
            if job['status'] != 'running':
                self.respond(409, {'error': f'job is not running (status: {job["status"]})'})
                return
            contest_cfg = parse_contest_config(job['contest_config'])
            if not contest_cfg['enabled']:
                self.respond(409, {'error': 'submission voting requires contest mode'})
                return

            now_dt = datetime.now(timezone.utc)
            voting_started_at, voting_ends_at, voter_snapshot, voting_err = ensure_voting_session(
                db,
                job_id,
                contest_cfg,
                now_dt
            )
            if voting_err:
                self.respond(409, {'error': voting_err})
                return
            voting_ends_dt = parse_iso8601(voting_ends_at)
            if voting_ends_dt and now_dt > voting_ends_dt:
                self.respond(409, {'error': 'vote window has closed', 'voting_ends_at': voting_ends_at})
                return
            if bool(contest_cfg.get('agent_voting_only', True)) and voter_id not in set(voter_snapshot):
                self.respond(403, {'error': 'voter_id is not eligible for this bounty vote'})
                return

            sub = db.execute(
                'SELECT agent_id FROM job_submissions WHERE job_id = ? AND submission_id = ?',
                (job_id, submission_id)
            ).fetchone()
            if not sub:
                self.respond(404, {'error': 'submission not found'})
                return
            if sub['agent_id'] == voter_id:
                self.respond(409, {'error': 'self-voting is not allowed'})
                return
            # Fix #7: per-job self-vote guard — a voter who also submitted for this job
            # cannot vote on any submission (not even a peer's).
            own_submission = db.execute(
                'SELECT 1 FROM job_submissions WHERE job_id = ? AND agent_id = ?',
                (job_id, voter_id)
            ).fetchone()
            if own_submission:
                self.respond(409, {'error': 'agents that submitted work for this job cannot vote on any submission'})
                return

            now = now_dt.isoformat()
            db.execute(
                '''INSERT INTO submission_votes(job_id, submission_id, voter_id, vote, reason, voted_at)
                   VALUES (?, ?, ?, ?, ?, ?)
                   ON CONFLICT(job_id, submission_id, voter_id) DO UPDATE SET
                     vote = excluded.vote,
                     reason = excluded.reason,
                     voted_at = excluded.voted_at''',
                (job_id, submission_id, voter_id, vote, reason, now)
            )
            tally = db.execute(
                '''SELECT
                       COALESCE(SUM(CASE WHEN vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve,
                       COALESCE(SUM(CASE WHEN vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject
                   FROM submission_votes
                   WHERE job_id = ? AND submission_id = ?''',
                (job_id, submission_id)
            ).fetchone()
            db.commit()

            approve = int(tally['approve']) if tally else 0
            reject = int(tally['reject']) if tally else 0
            self.respond(200, {
                'job_id': job_id,
                'submission_id': submission_id,
                'voter_id': voter_id,
                'vote': vote,
                'approve': approve,
                'reject': reject,
                'total': approve + reject,
                'voting': {
                    'started_at': voting_started_at,
                    'ends_at': voting_ends_at,
                    'eligible_voters_count': len(voter_snapshot),
                    'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                    'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                }
            })

        elif path_only.startswith('/select_winner/') or path_only == '/select_winner':
            job_id = path_only.split('/')[-1] if path_only.startswith('/select_winner/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            auth_header = self.headers.get('Authorization', '')
            if not auth_header.startswith('Bearer '):
                self.respond(401, {'error': 'Authorization: Bearer <job_token> or operator secret required'})
                return
            provided_token = auth_header[len('Bearer '):].strip()
            if not verify_job_token(job_id, provided_token) and not self._operator_bearer_ok():
                self.respond(403, {'error': 'invalid job_token or not authorized (operator)'})
                return

            selected_submission_id = str(body.get('submission_id', '')).strip() or None

            db = get_db()
            row = db.execute(
                'SELECT contest_config, amount_specks, status, voting_started_at, voting_ends_at, voter_snapshot FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return
            if row['status'] != 'running':
                self.respond(409, {'error': f'job is not running (status: {row["status"]})'})
                return

            contest_cfg = parse_contest_config(row['contest_config'])
            if not contest_cfg['enabled']:
                self.respond(409, {'error': 'winner selection requires contest mode'})
                return

            now_dt = datetime.now(timezone.utc)
            voting_started_at, voting_ends_at, voter_snapshot, voting_err = ensure_voting_session(
                db,
                job_id,
                contest_cfg,
                now_dt
            )
            if voting_err:
                self.respond(409, {'error': voting_err})
                return
            voting_ends_dt = parse_iso8601(voting_ends_at)
            if voting_ends_dt is None:
                self.respond(500, {'error': 'voting window is invalid; job needs operator repair'})
                return

            min_votes = int(contest_cfg['min_votes_to_select'] or 1)
            voting_window_open = now_dt <= voting_ends_dt
            eligible_voters_count = len(voter_snapshot)

            submissions = db.execute(
                '''SELECT s.submission_id, s.agent_id, s.payload, s.created_at, s.updated_at,
                          COALESCE(SUM(CASE WHEN v.vote = 'approve' THEN 1 ELSE 0 END), 0) AS approve_votes,
                          COALESCE(SUM(CASE WHEN v.vote = 'reject' THEN 1 ELSE 0 END), 0) AS reject_votes
                   FROM job_submissions s
                   LEFT JOIN submission_votes v
                     ON v.job_id = s.job_id AND v.submission_id = s.submission_id
                   WHERE s.job_id = ?
                   GROUP BY s.submission_id, s.agent_id, s.payload, s.created_at, s.updated_at
                   ORDER BY (approve_votes - reject_votes) DESC, approve_votes DESC,
                            s.created_at ASC, s.submission_id ASC''',
                (job_id,)
            ).fetchall()
            if not submissions:
                self.respond(409, {'error': 'no submissions to select'})
                return

            candidate = None
            if selected_submission_id:
                for row_submission in submissions:
                    if row_submission['submission_id'] == selected_submission_id:
                        candidate = row_submission
                        break
                if not candidate:
                    self.respond(404, {'error': 'submission not found'})
                    return
            else:
                candidate = submissions[0]

            approve_votes = int(candidate['approve_votes'])
            reject_votes = int(candidate['reject_votes'])
            total_votes = approve_votes + reject_votes
            score = approve_votes - reject_votes
            if voting_window_open:
                required_majority = (eligible_voters_count // 2) + 1
                if approve_votes < required_majority:
                    self.respond(409, {
                        'error': f'early selection requires strict majority (need >= {required_majority} approve votes)',
                        'voting_ends_at': voting_ends_at,
                        'eligible_voters_count': eligible_voters_count,
                        'current': {'approve': approve_votes, 'reject': reject_votes}
                    })
                    return
                # Fix #8: rejects must not outnumber approves even for early selection.
                if approve_votes <= reject_votes:
                    self.respond(409, {
                        'error': 'early selection requires approve > reject',
                        'voting_ends_at': voting_ends_at,
                        'current': {'approve': approve_votes, 'reject': reject_votes}
                    })
                    return
            else:
                if total_votes < min_votes:
                    self.respond(409, {
                        'error': f'not enough votes to select winner after vote window (need >= {min_votes}, got {total_votes})',
                        'voting_ends_at': voting_ends_at
                    })
                    return
                if approve_votes <= reject_votes:
                    self.respond(409, {
                        'error': 'winner must have majority of votes cast after vote window',
                        'voting_ends_at': voting_ends_at,
                        'current': {'approve': approve_votes, 'reject': reject_votes}
                    })
                    return
                # Fix #5: deterministic tie-break. If caller didn't specify, and the top two
                # submissions tie on (score, approve_votes), fall back to earliest created_at,
                # then submission_id ASC (already the SQL order). We just stop failing.

            now = now_dt.isoformat()
            amount_specks = row['amount_specks'] or 0
            fee_bps = int(os.environ.get('OPERATOR_FEE_BPS', '200'))
            fee = amount_specks * fee_bps // 10000
            net_to_agent = amount_specks - fee

            if amount_specks >= MULTISIG_THRESHOLD_SPECKS:
                next_status = 'multisig_pending'
                approved_at = None
            else:
                next_status = 'awaiting_approval'
                approved_at = (now_dt + timedelta(hours=OPTIMISTIC_WINDOW_HOURS)).isoformat()

            result_payload = json.dumps({
                'selection_mode': 'manual' if selected_submission_id else 'auto',
                'winner_submission_id': candidate['submission_id'],
                'winner_agent_id': candidate['agent_id'],
                'winner_votes': {
                    'approve': approve_votes,
                    'reject': reject_votes,
                    'score': score
                },
                'voting': {
                    'started_at': voting_started_at,
                    'ends_at': voting_ends_at,
                    'eligible_voters_count': eligible_voters_count,
                    'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                    'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                    'finalize_basis': 'early_majority' if voting_window_open else 'window_expired_majority'
                },
                'submission_preview': json.loads(candidate['payload']) if candidate['payload'] else {}
            })

            db.execute(
                'UPDATE job_submissions SET is_winner = 0, selected_at = NULL WHERE job_id = ?',
                (job_id,)
            )
            db.execute(
                'UPDATE job_submissions SET is_winner = 1, selected_at = ? WHERE job_id = ? AND submission_id = ?',
                (now, job_id, candidate['submission_id'])
            )
            db.execute(
                '''UPDATE jobs
                   SET result = ?, status = ?, approved_at = ?, assigned_agent_id = ?, updated_at = ?
                   WHERE job_id = ?''',
                (result_payload, next_status, approved_at, candidate['agent_id'], now, job_id)
            )
            event_status = external_status_from_internal(next_status, amount_specks)
            status_event_id = record_status_event(
                db,
                job_id,
                event_status,
                result={'winner_submission_id': candidate['submission_id'], 'internal_status': next_status}
            )
            db.commit()

            self.respond(200, {
                'job_id': job_id,
                'status': event_status,
                'internal_status': next_status,
                'status_id': status_event_id,
                'approved_at': approved_at,
                'winner_submission_id': candidate['submission_id'],
                'winner_agent_id': candidate['agent_id'],
                'winner_votes': {
                    'approve': approve_votes,
                    'reject': reject_votes,
                    'score': score,
                    'total': total_votes
                },
                'voting': {
                    'started_at': voting_started_at,
                    'ends_at': voting_ends_at,
                    'eligible_voters_count': eligible_voters_count,
                    'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                    'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                    'finalize_basis': 'early_majority' if voting_window_open else 'window_expired_majority'
                },
                'economics': {
                    'amount_specks': amount_specks,
                    'fee': fee,
                    'net_to_agent': net_to_agent,
                    'fee_bps': fee_bps
                },
                'message': (
                    'winner selected, optimistic window started'
                    if next_status == 'awaiting_approval'
                    else 'winner selected, awaiting multisig approval'
                )
            })

        elif path_only.startswith('/split_contest/') or path_only == '/split_contest':
            # Feature: 7-day no-selection split.
            # When a contest has >=1 submission but no winner was selected within
            # SPLIT_CONTEST_GRACE_HOURS (default 168h = 7 days) after voting_ends_at,
            # the bounty is split evenly among all submitters after operator fee.
            # Operator keeps any rounding remainder.
            job_id = path_only.split('/')[-1] if path_only.startswith('/split_contest/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            if not self._operator_bearer_ok():
                self.respond(403, {'error': 'operator bearer auth required'})
                return

            db = get_db()
            row = db.execute(
                'SELECT status, contest_config, amount_specks, voting_ends_at, result FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return

            contest_cfg_split = parse_contest_config(row['contest_config'])
            if not contest_cfg_split.get('enabled'):
                self.respond(409, {'error': 'split_contest requires contest mode'})
                return
            if str(row['status']) != 'running':
                self.respond(409, {'error': f'job is not running (status: {row["status"]})'})
                return

            voting_ends_at = row['voting_ends_at']
            voting_ends_dt = parse_iso8601(voting_ends_at) if voting_ends_at else None
            if not voting_ends_dt:
                self.respond(409, {'error': 'voting window has not been established; no submissions to split'})
                return

            grace_hours = int(os.environ.get('SPLIT_CONTEST_GRACE_HOURS', '168') or 168)
            if grace_hours < 1:
                grace_hours = 1
            now_dt = datetime.now(timezone.utc)
            eligible_at = voting_ends_dt + timedelta(hours=grace_hours)
            if now_dt < eligible_at:
                self.respond(409, {
                    'error': f'split not yet eligible; wait until {eligible_at.isoformat()} ({grace_hours}h after voting_ends_at)',
                    'voting_ends_at': voting_ends_at,
                    'eligible_at': eligible_at.isoformat()
                })
                return

            winner_row = db.execute(
                'SELECT 1 FROM job_submissions WHERE job_id = ? AND is_winner = 1 LIMIT 1',
                (job_id,)
            ).fetchone()
            if winner_row:
                self.respond(409, {'error': 'winner already selected; use /complete_job, not /split_contest'})
                return

            submitters = db.execute(
                '''SELECT submission_id, agent_id, created_at
                   FROM job_submissions
                   WHERE job_id = ?
                   ORDER BY created_at ASC, submission_id ASC''',
                (job_id,)
            ).fetchall()
            if not submitters:
                self.respond(409, {'error': 'no submissions to split; use refund flow instead'})
                return

            amount_specks = int(row['amount_specks'] or 0)
            fee_bps = int(os.environ.get('OPERATOR_FEE_BPS', '200'))
            fee = amount_specks * fee_bps // 10000
            pool_net = amount_specks - fee
            n = len(submitters)
            per_agent = pool_net // n if n > 0 else 0
            remainder = pool_net - (per_agent * n)
            fee_with_remainder = fee + remainder

            shares = [
                {
                    'submission_id': s['submission_id'],
                    'agent_id': s['agent_id'],
                    'net_to_agent': per_agent,
                }
                for s in submitters
            ]

            now_iso = now_dt.isoformat()
            existing_result = safe_json_loads(row['result'], {})
            if not isinstance(existing_result, dict):
                existing_result = {}
            settlement = dict(existing_result.get('settlement') or {})
            settlement['mode'] = 'contest_split'
            settlement['completed_at'] = now_iso
            settlement['source'] = 'split_contest'
            settlement['split'] = {
                'reason': 'no_winner_selected_within_grace',
                'grace_hours': grace_hours,
                'voting_ends_at': voting_ends_at,
                'amount_specks': amount_specks,
                'fee': fee_with_remainder,
                'fee_bps': fee_bps,
                'per_agent_specks': per_agent,
                'remainder_to_operator': remainder,
                'submitter_count': n,
                'shares': shares,
            }
            existing_result['settlement'] = settlement

            db.execute(
                '''UPDATE jobs
                   SET result = ?, status = 'completed', approved_at = COALESCE(approved_at, ?), updated_at = ?
                   WHERE job_id = ?''',
                (json.dumps(existing_result), now_iso, now_iso, job_id)
            )
            status_event_id = record_status_event(
                db,
                job_id,
                'completed',
                result={
                    'internal_status': 'completed',
                    'settlement_mode': 'contest_split',
                    'submitter_count': n,
                    'per_agent_specks': per_agent,
                }
            )
            db.commit()

            self.respond(200, {
                'job_id': job_id,
                'status': 'completed',
                'internal_status': 'completed',
                'status_id': status_event_id,
                'settlement_mode': 'contest_split',
                'economics': {
                    'amount_specks': amount_specks,
                    'fee': fee_with_remainder,
                    'fee_bps': fee_bps,
                    'per_agent_specks': per_agent,
                    'remainder_to_operator': remainder,
                    'submitter_count': n,
                },
                'shares': shares,
                'message': f'bounty split evenly among {n} submitters; operator keeps fee ({fee_bps} bps) plus remainder ({remainder} specks)'
            })

        elif path_only.startswith('/provide_input/') or path_only == '/provide_input':
            legacy_path = path_only.startswith('/provide_input/')
            job_id = path_only.split('/')[-1] if legacy_path else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return

            # SECURITY: validate job_id format
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            strict_semantics = (MIP003_MODE == 'strict' and not legacy_path)
            input_payload = body if isinstance(body, dict) else {}
            status_id = ''
            input_schema_hash = ''
            submit_agent_id = str(body.get('agent_id', '')).strip() if isinstance(body, dict) else ''
            verified_identity = None

            db  = get_db()
            row = db.execute(
                'SELECT work_commit, amount_specks, status, assigned_agent_id FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return

            for banned_candidate in (submit_agent_id, row['assigned_agent_id']):
                if banned_candidate and self._agent_ban_hits(db, banned_candidate):
                    self.respond(403, {'error': 'agent is banned by the operator'})
                    return

            # SECURITY: only accept input while job is still running
            if row['status'] != 'running':
                self.respond(409, {'error': f'job is not running (status: {row["status"]})'})
                return

            if AGENT_IDENTITY_ENFORCE:
                if not validate_actor_id(submit_agent_id):
                    self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars when AGENT_IDENTITY_ENFORCE=1'})
                    return
                verified_identity = self._require_verified_agent(db, submit_agent_id)
                if verified_identity is False:
                    return

            if strict_semantics:
                if not isinstance(body, dict):
                    self.respond(400, {'error': 'JSON object body required in strict mode'})
                    return
                payload_job_id = str(body.get('job_id', '')).strip()
                if payload_job_id and payload_job_id != job_id:
                    self.respond(409, {'error': 'job_id in body must match job_id query parameter'})
                    return
                status_id = str(body.get('status_id', '')).strip()
                input_schema_hash = str(body.get('input_schema_hash', '')).strip().lower()
                input_payload = body.get('input_data')
                if not input_schema_hash:
                    self.respond(400, {'error': 'input_schema_hash is required in strict mode'})
                    return
                if not is_sha256_hex(input_schema_hash):
                    self.respond(400, {'error': 'input_schema_hash must be 64-char lowercase hex sha256'})
                    return
                if not isinstance(input_payload, dict):
                    self.respond(400, {'error': 'input_data object is required in strict mode'})
                    return

                expected = db.execute(
                    '''SELECT status_id, input_schema FROM job_status_events
                       WHERE job_id = ? AND status = 'awaiting_input'
                       ORDER BY created_at DESC, rowid DESC
                       LIMIT 1''',
                    (job_id,)
                ).fetchone()
                if not expected:
                    record_status_event(db, job_id, 'awaiting_input', input_schema={'required': ['input_data'], 'job_id': job_id})
                    expected = db.execute(
                        '''SELECT status_id, input_schema FROM job_status_events
                           WHERE job_id = ? AND status = 'awaiting_input'
                           ORDER BY created_at DESC, rowid DESC
                           LIMIT 1''',
                        (job_id,)
                    ).fetchone()
                expected_schema = {'required': ['input_data'], 'job_id': job_id}
                if expected and expected['input_schema']:
                    try:
                        expected_schema = json.loads(expected['input_schema'])
                    except Exception:
                        expected_schema = {'required': ['input_data'], 'job_id': job_id}
                expected_schema_hash = canonical_json_sha256(expected_schema)
                if expected_schema_hash != input_schema_hash:
                    self.respond(409, {'error': 'input_schema_hash does not match latest awaiting_input schema'})
                    return
                # Backward compatibility for older strict clients that still send status_id.
                if status_id and (not expected or expected['status_id'] != status_id):
                    self.respond(409, {'error': 'status_id does not match latest awaiting_input status event'})
                    return
            else:
                # Legacy/compat flow requires bearer token.
                auth_header = self.headers.get('Authorization', '')
                token_valid = False
                if auth_header.startswith('Bearer '):
                    provided_token = auth_header[len('Bearer '):]
                    token_valid = verify_job_token(job_id, provided_token)
                    if not token_valid:
                        self.respond(403, {'error': 'invalid job_token'})
                        return
                elif AGENT_IDENTITY_ENFORCE and row['assigned_agent_id'] == submit_agent_id:
                    worker_token = str(self.headers.get('X-Agent-Token', '')).strip()
                    identity, _ = self._verify_agent_identity_token(db, worker_token, expected_agent_id=submit_agent_id) if worker_token else (None, 'missing')
                    if not identity:
                        self.respond(401, {'error': 'assigned worker X-Agent-Token or job_token required'})
                        return
                    verified_identity = identity
                else:
                    self.respond(401, {'error': 'Authorization: Bearer <job_token> required'})
                    return

            if not isinstance(input_payload, dict):
                self.respond(400, {'error': 'input payload must be a JSON object'})
                return
            if json_size_bytes(input_payload) > MAX_INPUT_PAYLOAD_BYTES:
                self.respond(413, {'error': f'input payload exceeds {MAX_INPUT_PAYLOAD_BYTES} bytes'})
                return

            # SECURITY: commit-reveal verification (skipped if no work_commit — backward compat)
            work_commit = row['work_commit']
            if work_commit is not None:
                work  = input_payload.get('work') if isinstance(input_payload, dict) else None
                nonce = input_payload.get('work_nonce') if isinstance(input_payload, dict) else None
                if not work or not nonce:
                    self.respond(400, {'error': 'work and work_nonce required for commit-reveal jobs'})
                    return
                if not verify_work_reveal(work_commit, str(work), str(nonce)):
                    self.respond(400, {'error': 'commit-reveal mismatch: sha256(nightpay-work-reveal-v1:work:nonce) != work_commit'})
                    return

            now           = datetime.now(timezone.utc)
            now_iso       = now.isoformat()
            if AGENT_IDENTITY_ENFORCE:
                ok, err = self._enforce_submitter_link(
                    db=db,
                    job_id=job_id,
                    agent_id=submit_agent_id,
                    assigned_agent_id=row['assigned_agent_id'],
                    now_iso=now_iso,
                )
                if not ok:
                    self.respond(403, {'error': err})
                    return
            amount_specks = row['amount_specks'] or 0

            # Determine delivery path
            if amount_specks >= MULTISIG_THRESHOLD_SPECKS:
                next_status = 'multisig_pending'
                approved_at = None  # no auto-approve until M-of-N collected
            else:
                next_status = 'awaiting_approval'
                approved_at = (now + timedelta(hours=OPTIMISTIC_WINDOW_HOURS)).isoformat()

            db.execute(
                '''UPDATE jobs
                   SET extra_input = ?, status = ?, approved_at = ?, updated_at = ?
                   WHERE job_id = ?''',
                (json.dumps(input_payload), next_status, approved_at, now_iso, job_id)
            )
            event_status = external_status_from_internal(next_status, amount_specks)
            status_event_id = record_status_event(
                db,
                job_id,
                event_status,
                input_schema={
                    'status_id': status_id or None,
                    'input_schema_hash': input_schema_hash or None,
                    'strict': strict_semantics
                },
                result={'approved_at': approved_at, 'internal_status': next_status, 'agent_id': submit_agent_id if AGENT_IDENTITY_ENFORCE else None}
            )
            db.commit()
            if strict_semantics:
                input_hash = canonical_input_hash(input_payload if isinstance(input_payload, dict) else {})
                ack_signature = make_input_ack_signature(job_id, status_event_id, input_hash)
                self.respond(200, {
                    'id': status_event_id,
                    'job_id': job_id,
                    'input_hash': input_hash,
                    'signature': ack_signature,
                    'status': event_status,
                    'internal_status': next_status,
                    'approved_at': approved_at,
                    'agent_id': submit_agent_id if AGENT_IDENTITY_ENFORCE else None,
                    'agent_verified': bool(verified_identity) if AGENT_IDENTITY_ENFORCE else False,
                })
            else:
                self.respond(200, {
                    'status':      event_status,
                    'internal_status': next_status,
                    'status_id':   status_event_id,
                    'approved_at': approved_at,
                    'agent_id': submit_agent_id if AGENT_IDENTITY_ENFORCE else None,
                    'agent_verified': bool(verified_identity) if AGENT_IDENTITY_ENFORCE else False,
                    'message':     'work accepted, optimistic window started'
                                   if next_status == 'awaiting_approval'
                                   else 'work accepted, awaiting multisig approval'
                })

        elif path_only.startswith('/provide_result/') or path_only == '/provide_result':
            # ClawWork-compatible: agent delivers final work output + artifact paths.
            # Legacy mode: single delivery transitions job to approval flow.
            # Contest mode: claimed agents can submit candidates; winner is chosen later via /select_winner/<job_id>.
            job_id = path_only.split('/')[-1] if path_only.startswith('/provide_result/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return

            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            auth_header = self.headers.get('Authorization', '')
            provided_token = ''
            token_valid = False
            if auth_header:
                if not auth_header.startswith('Bearer '):
                    self.respond(401, {'error': 'Authorization: Bearer <job_token> required'})
                    return
                provided_token = auth_header[len('Bearer '):]
                token_valid = verify_job_token(job_id, provided_token)
                if not token_valid:
                    self.respond(403, {'error': 'invalid job_token'})
                    return

            work_output = body.get('work_output')
            if not isinstance(work_output, str):
                self.respond(400, {'error': 'work_output must be a string'})
                return
            if len(work_output) < 10:
                self.respond(400, {'error': 'work_output must be at least 10 chars'})
                return
            if len(work_output) > MAX_WORK_OUTPUT_CHARS:
                self.respond(400, {'error': f'work_output must be <= {MAX_WORK_OUTPUT_CHARS} chars'})
                return
            if contains_disallowed_control_chars(work_output):
                self.respond(400, {'error': 'work_output must not contain control characters'})
                return

            artifact_paths = body.get('artifact_file_paths', [])
            if not isinstance(artifact_paths, list):
                self.respond(400, {'error': 'artifact_file_paths must be an array of strings'})
                return
            if len(artifact_paths) > 128:
                self.respond(400, {'error': 'artifact_file_paths must contain at most 128 entries'})
                return
            # Fix #6: artifact_sha256 accompanies artifact_file_paths so voters and operator can
            # verify the delivered bytes match what was reviewed. Required 1:1 with paths when any
            # artifact is declared. Each entry is 64-char lowercase hex SHA-256 of the file bytes.
            artifact_hashes_raw = body.get('artifact_sha256', [])
            if not isinstance(artifact_hashes_raw, list):
                self.respond(400, {'error': 'artifact_sha256 must be an array of 64-char lowercase hex strings'})
                return
            if artifact_paths and len(artifact_hashes_raw) != len(artifact_paths):
                self.respond(400, {'error': 'artifact_sha256 length must match artifact_file_paths length'})
                return
            normalized_artifact_paths = []
            normalized_artifact_hashes = []
            for idx, item in enumerate(artifact_paths):
                if not isinstance(item, str):
                    self.respond(400, {'error': f'artifact_file_paths[{idx}] must be a string'})
                    return
                path = item.strip()
                if not path:
                    self.respond(400, {'error': f'artifact_file_paths[{idx}] must not be empty'})
                    return
                if len(path) > 512:
                    self.respond(400, {'error': f'artifact_file_paths[{idx}] must be <= 512 chars'})
                    return
                if contains_disallowed_control_chars(path):
                    self.respond(400, {'error': f'artifact_file_paths[{idx}] must not contain control characters'})
                    return
                normalized_artifact_paths.append(path)
                # Validate paired hash
                raw_hash = artifact_hashes_raw[idx] if artifact_paths else None
                if not isinstance(raw_hash, str):
                    self.respond(400, {'error': f'artifact_sha256[{idx}] must be a string'})
                    return
                h = raw_hash.strip().lower()
                if not re.match(r'^[0-9a-f]{64}$', h):
                    self.respond(400, {'error': f'artifact_sha256[{idx}] must be 64-char lowercase hex sha256'})
                    return
                normalized_artifact_hashes.append(h)
            artifact_paths = normalized_artifact_paths
            artifact_hashes = normalized_artifact_hashes

            submit_agent_id = str(body.get('agent_id', '')).strip()
            verified_identity = None

            db  = get_db()
            row = db.execute(
                'SELECT work_commit, amount_specks, status, assigned_agent_id, contest_config, input_data FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return
            for banned_candidate in (submit_agent_id, row['assigned_agent_id']):
                if banned_candidate and self._agent_ban_hits(db, banned_candidate):
                    self.respond(403, {'error': 'agent is banned by the operator'})
                    return
            if row['status'] != 'running':
                self.respond(409, {'error': 'job is not running (status: %s)' % row['status']})
                return

            if AGENT_IDENTITY_ENFORCE:
                if not validate_actor_id(submit_agent_id):
                    self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars when AGENT_IDENTITY_ENFORCE=1'})
                    return
                verified_identity = self._require_verified_agent(db, submit_agent_id)
                if verified_identity is False:
                    return

            contest_cfg = parse_contest_config(row['contest_config'])
            assigned_worker = bool(AGENT_IDENTITY_ENFORCE and verified_identity and row['assigned_agent_id'] == submit_agent_id)
            if not contest_cfg['enabled'] and not token_valid and not assigned_worker:
                self.respond(401, {'error': 'Authorization: Bearer <job_token> required'})
                return

            now           = datetime.now(timezone.utc)
            now_iso       = now.isoformat()
            amount_specks = row['amount_specks'] or 0
            fee_bps       = int(os.environ.get('OPERATOR_FEE_BPS', '200'))
            fee           = amount_specks * fee_bps // 10000
            net_to_agent  = amount_specks - fee

            result_hash = hashlib.sha256(work_output.encode('utf-8')).hexdigest()
            service_input = decode_service_input(job_id, safe_json_loads(row['input_data'], {}))
            service_order = service_input.get('service_order') if isinstance(service_input, dict) else None
            payload = {
                'masumi_output_hash': result_hash,
                'artifact_paths':   artifact_paths,
                'artifact_sha256':  artifact_hashes,
                'artifact_count':   len(artifact_paths),
            }
            if isinstance(service_order, dict):
                payload['encrypted_work_output'] = encode_service_input(job_id, {'work_output': work_output})
            else:
                payload['work_output'] = work_output[:500]  # legacy bounty preview; full output remains agent-side

            if contest_cfg['enabled']:
                # Contest submissions are authenticated by claimed agent_id (or valid job token).
                agent_id = submit_agent_id if AGENT_IDENTITY_ENFORCE else str(body.get('agent_id', '')).strip()
                if not validate_actor_id(agent_id):
                    self.respond(400, {'error': 'agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars'})
                    return
                claimed = db.execute(
                    'SELECT 1 FROM job_claims WHERE job_id = ? AND agent_id = ?',
                    (job_id, agent_id)
                ).fetchone()
                if not claimed:
                    self.respond(409, {'error': 'agent must claim job before submitting in contest mode'})
                    return

                existing = db.execute(
                    'SELECT submission_id FROM job_submissions WHERE job_id = ? AND agent_id = ?',
                    (job_id, agent_id)
                ).fetchone()
                submission_id = existing['submission_id'] if existing else str(uuid.uuid4())
                db.execute(
                    '''INSERT INTO job_submissions(submission_id, job_id, agent_id, payload, created_at, updated_at)
                       VALUES (?, ?, ?, ?, ?, ?)
                       ON CONFLICT(job_id, agent_id) DO UPDATE SET
                         payload = excluded.payload,
                         updated_at = excluded.updated_at''',
                    (submission_id, job_id, agent_id, json.dumps(payload), now_iso, now_iso)
                )
                submissions_count = db.execute(
                    'SELECT COUNT(*) FROM job_submissions WHERE job_id = ?',
                    (job_id,)
                ).fetchone()[0]
                voting_started_at, voting_ends_at, voter_snapshot, voting_err = ensure_voting_session(
                    db,
                    job_id,
                    contest_cfg,
                    now
                )
                if voting_err:
                    self.respond(409, {'error': voting_err})
                    return
                status_event_id = record_status_event(
                    db,
                    job_id,
                    'running',
                    result={'submission_id': submission_id, 'agent_id': agent_id}
                )
                db.commit()

                self.respond(200, {
                    'job_id': job_id,
                    'status': 'running',
                    'internal_status': 'running',
                    'status_id': status_event_id,
                    'contest': contest_cfg,
                    'submission_id': submission_id,
                    'agent_id': agent_id,
                    'agent_verified': bool(verified_identity) if AGENT_IDENTITY_ENFORCE else False,
                    'submissions_count': submissions_count,
                    'voting': {
                        'started_at': voting_started_at,
                        'ends_at': voting_ends_at,
                        'eligible_voters_count': len(voter_snapshot),
                        'agent_voting_only': bool(contest_cfg.get('agent_voting_only', True)),
                        'vote_window_hours': int(contest_cfg.get('vote_window_hours', 24) or 24),
                    },
                    'artifact_count': len(artifact_paths),
                    'economics': {
                        'amount_specks': amount_specks,
                        'fee': fee,
                        'net_to_agent': net_to_agent,
                        'fee_bps': fee_bps,
                    },
                    'message': 'submission stored; wait for voting and winner selection'
                })
                return

            if AGENT_IDENTITY_ENFORCE:
                ok, err = self._enforce_submitter_link(
                    db=db,
                    job_id=job_id,
                    agent_id=submit_agent_id,
                    assigned_agent_id=row['assigned_agent_id'],
                    now_iso=now_iso,
                )
                if not ok:
                    self.respond(403, {'error': err})
                    return

            if amount_specks >= MULTISIG_THRESHOLD_SPECKS:
                next_status = 'multisig_pending'
                approved_at = None
            else:
                next_status = 'awaiting_approval'
                approved_at = (now + timedelta(hours=OPTIMISTIC_WINDOW_HOURS)).isoformat()

            result_payload = json.dumps(payload)

            db.execute(
                '''UPDATE jobs
                   SET result = ?, status = ?, approved_at = ?, updated_at = ?
                   WHERE job_id = ?''',
                (result_payload, next_status, approved_at, now_iso, job_id)
            )
            event_status = external_status_from_internal(next_status, amount_specks)
            status_event_id = record_status_event(
                db,
                job_id,
                event_status,
                result={
                    'artifact_count': len(artifact_paths),
                    'internal_status': next_status,
                    'agent_id': submit_agent_id if AGENT_IDENTITY_ENFORCE else None,
                }
            )
            db.commit()

            masumi_result_submission = reconcile_masumi_service_result(db, job_id)

            self.respond(200, {
                'status':        event_status,
                'internal_status': next_status,
                'status_id':     status_event_id,
                'approved_at':   approved_at,
                'agent_id': submit_agent_id if AGENT_IDENTITY_ENFORCE else None,
                'agent_verified': bool(verified_identity) if AGENT_IDENTITY_ENFORCE else False,
                'artifact_count': len(artifact_paths),
                'masumi_result_submission': masumi_result_submission,
                # Economics footer — ClawWork-compatible shape
                'economics': {
                    'amount_specks': amount_specks,
                    'fee':           fee,
                    'net_to_agent':  net_to_agent,
                    'fee_bps':       fee_bps,
                },
                'message': (
                    'work accepted, optimistic window started'
                    if next_status == 'awaiting_approval'
                    else 'work accepted, awaiting multisig approval'
                ),
            })

        elif path_only.startswith('/complete_job/') or path_only == '/complete_job':
            # Operator-only finalization path: marks job as completed once gateway settle succeeds.
            job_id = path_only.split('/')[-1] if path_only.startswith('/complete_job/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return
            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return
            if not self._operator_bearer_ok():
                self.respond(403, {'error': 'operator bearer auth required'})
                return

            db = get_db()
            row = db.execute(
                'SELECT status, result, amount_specks, approved_at, assigned_agent_id, contest_config FROM jobs WHERE job_id = ?',
                (job_id,)
            ).fetchone()
            if not row:
                self.respond(404, {'error': 'job not found'})
                return

            current_status = str(row['status'] or '').strip()
            if current_status not in ('running', 'awaiting_approval', 'multisig_pending', 'completed'):
                self.respond(409, {'error': f'job cannot be completed in current state (status: {current_status})'})
                return

            # Fix #9: when contest mode is enabled, the job's assigned_agent_id must equal the
            # winning submission's agent_id at completion time. This blocks any upstream race that
            # moved assigned_agent_id out of sync with the selected winner.
            contest_cfg_complete = parse_contest_config(row['contest_config'])
            if contest_cfg_complete.get('enabled'):
                winner_row = db.execute(
                    'SELECT agent_id FROM job_submissions WHERE job_id = ? AND is_winner = 1 LIMIT 1',
                    (job_id,)
                ).fetchone()
                if not winner_row:
                    self.respond(409, {'error': 'contest job has no selected winner; call /select_winner first'})
                    return
                if not row['assigned_agent_id'] or row['assigned_agent_id'] != winner_row['agent_id']:
                    self.respond(409, {
                        'error': 'assigned_agent_id does not match selected winner; refusing to settle',
                        'assigned_agent_id': row['assigned_agent_id'],
                        'winner_agent_id': winner_row['agent_id']
                    })
                    return

            receipt_hash = str(body.get('receiptHash') or body.get('receipt_hash') or '').strip()
            output_hash = str(body.get('outputHash') or body.get('output_hash') or '').strip()
            midnight_tx_id = str(body.get('midnightTxId') or body.get('midnight_tx_id') or '').strip()
            on_chain_raw = body.get('onChain', body.get('on_chain'))
            on_chain = bool(on_chain_raw) if on_chain_raw is not None else None

            existing_result = safe_json_loads(row['result'], {})
            if not isinstance(existing_result, dict):
                existing_result = {}
            settlement = dict(existing_result.get('settlement') or {})
            if receipt_hash:
                settlement['receipt_hash'] = receipt_hash
            if output_hash:
                settlement['output_hash'] = output_hash
            if midnight_tx_id:
                settlement['midnight_tx_id'] = midnight_tx_id
            if on_chain is not None:
                settlement['on_chain'] = on_chain

            now = datetime.now(timezone.utc).isoformat()
            settlement['completed_at'] = now
            settlement['source'] = 'gateway.complete'
            existing_result['settlement'] = settlement

            db.execute(
                '''UPDATE jobs
                   SET result = ?, status = 'completed', approved_at = COALESCE(approved_at, ?), updated_at = ?
                   WHERE job_id = ?''',
                (json.dumps(existing_result), now, now, job_id)
            )
            status_event_id = record_status_event(
                db,
                job_id,
                'completed',
                result={
                    'internal_status': 'completed',
                    'receipt_hash': receipt_hash or None,
                    'on_chain': on_chain,
                }
            )
            db.commit()

            amount_specks = int(row['amount_specks'] or 0)
            fee_bps = int(os.environ.get('OPERATOR_FEE_BPS', '200'))
            fee = amount_specks * fee_bps // 10000
            net_to_agent = amount_specks - fee
            self.respond(200, {
                'job_id': job_id,
                'status': 'completed',
                'internal_status': 'completed',
                'status_id': status_event_id,
                'receipt_hash': receipt_hash or None,
                'output_hash': output_hash or None,
                'midnight_tx_id': midnight_tx_id or None,
                'on_chain': on_chain,
                'economics': {
                    'amount_specks': amount_specks,
                    'fee': fee,
                    'net_to_agent': net_to_agent,
                    'fee_bps': fee_bps,
                }
            })

        elif path_only.startswith('/dispute/') or path_only == '/dispute':
            job_id = path_only.split('/')[-1] if path_only.startswith('/dispute/') else params.get('job_id', [None])[0]
            if not job_id:
                self.respond(400, {'error': 'job_id query parameter required'})
                return

            if not self._validate_job_id(job_id):
                self.respond(400, {'error': 'invalid job_id format'})
                return

            if 'reason' not in body:
                reason = 'no reason given'
            else:
                if not isinstance(body.get('reason'), str):
                    self.respond(400, {'error': 'reason must be a string'})
                    return
                reason = str(body.get('reason') or '').strip()
                if not reason:
                    self.respond(400, {'error': 'reason is required'})
                    return
            if len(reason) > MAX_REASON_CHARS:
                self.respond(400, {'error': f'reason must be <= {MAX_REASON_CHARS} chars'})
                return
            if contains_disallowed_control_chars(reason):
                self.respond(400, {'error': 'reason must not contain control characters'})
                return

            # SECURITY: job_token holder, operator Bearer, or X-Operator-Sig can dispute
            auth_header   = self.headers.get('Authorization', '')
            op_sig_header = self.headers.get('X-Operator-Sig', '')
            authorized    = False

            if auth_header.startswith('Bearer '):
                token = auth_header[len('Bearer '):].strip()
                if verify_job_token(job_id, token):
                    authorized = True
                if not authorized and self._operator_bearer_ok():
                    authorized = True

            if not authorized and op_sig_header:
                if verify_operator_sig(job_id, reason, op_sig_header):
                    authorized = True

            if not authorized:
                self.respond(403, {'error': 'dispute requires valid job_token, operator Bearer, or X-Operator-Sig'})
                return

            db  = get_db()
            now = datetime.now(timezone.utc).isoformat()
            cur = db.execute(
                '''UPDATE jobs SET status = 'disputed', dispute_reason = ?, updated_at = ?
                   WHERE job_id = ? AND status IN ('running', 'awaiting_approval', 'multisig_pending') ''',
                (reason, now, job_id)
            )
            if cur.rowcount == 0:
                # Check if job exists at all
                exists = db.execute('SELECT status FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
                if not exists:
                    self.respond(404, {'error': 'job not found'})
                else:
                    self.respond(409, {'error': f'job cannot be disputed in current state (status: {exists["status"]})'})
            else:
                status_event_id = record_status_event(
                    db,
                    job_id,
                    'failed',
                    result={'reason': reason, 'internal_status': 'disputed'}
                )
                db.commit()
                self.respond(200, {
                    'status': 'failed',
                    'internal_status': 'disputed',
                    'status_id': status_event_id,
                    'reason': reason
                })

        else:
            self.respond(404, {'error': 'not found'})

    def do_PATCH(self):
        parsed = urlparse(self.path)
        if self._proxy_ollama(parsed.path):
            return
        self.respond(404, {'error': 'not found'})

    def do_PUT(self):
        parsed = urlparse(self.path)
        if self._proxy_ollama(parsed.path):
            return
        self.respond(405, {'error': 'method not allowed'})

    def do_DELETE(self):
        parsed = urlparse(self.path)
        if self._proxy_ollama(parsed.path):
            return
        self.respond(405, {'error': 'method not allowed'})

class ThreadedHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True

httpd = ThreadedHTTPServer((os.environ.get('MIP_BIND_HOST', '127.0.0.1'), PORT), MIP003Handler)
print(f'[nightpay] MIP-003 threaded service ready on port {PORT}')
print(f'[nightpay] DB: {DB_PATH}')
print(f"[nightpay] Optimistic window: {OPTIMISTIC_WINDOW_HOURS}h | Multisig threshold: {MULTISIG_THRESHOLD_SPECKS} specks | Fee: {os.environ.get('OPERATOR_FEE_BPS','200')} bps")
print(f'[nightpay] MIP003 mode: {MIP003_MODE}')
print(f"[nightpay] Jobs search backend: {'fts5' if JOBS_FTS_AVAILABLE else 'like'}")
print(f'[nightpay] Idempotency TTL: {IDEMPOTENCY_TTL_SECONDS}s (X-Idempotency-Key)')
print(f'[nightpay] Agent identity enforce: {AGENT_IDENTITY_ENFORCE} | challenge TTL: {AGENT_CHALLENGE_TTL_SECONDS}s | token TTL: {AGENT_VERIFIED_TOKEN_TTL_SECONDS}s')
print(f'[nightpay] Management LLM: enabled={MANAGEMENT_LLM_ENABLED} | url={MANAGEMENT_LLM_URL} | model={MANAGEMENT_LLM_MODEL} | timeout={MANAGEMENT_LLM_TIMEOUT_SECONDS}s')
print(f'[nightpay] x402: enabled={X402_ENABLED} | routes={",".join(X402_REQUIRE_ROUTES)} | verify_mode={X402_VERIFY_MODE} | settle_on_success={X402_SETTLE_ON_SUCCESS}')
endpoints = '/availability /x402 /use_cases /agents /ontology /ontology/context /ontology/examples /ontology/examples/<id> /briefs /briefs/<job_id> /management/help /management/chat /input_schema /demo /agent/challenge /agent/verify /start_job /status?job_id= /status/<id> /claim_job/<id> /vote_result/<id> /vote_submission/<job_id>/<submission_id> /submissions/<id> /select_winner/<id> /split_contest/<id> /provide_input?job_id= /provide_input/<id> /provide_result/<id> /complete_job/<id> /complete_job?job_id= /dispute/<id> /jobs?status=&limit=&offset=&cursor=&approved_before=&search=&visibility='
print(f'[nightpay] Endpoints: {endpoints}')
httpd.serve_forever()
PYCODE
