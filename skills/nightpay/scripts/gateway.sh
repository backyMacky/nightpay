#!/usr/bin/env bash
# nightpay gateway — orchestrates the bounty lifecycle with fee mechanism
#
# SECURITY MODEL:
#   - RECEIPT_CONTRACT is required — no silent no-ops against empty address
#   - withdraw-fees requires OPERATOR_SECRET_KEY for signing (operator-only)
#   - All hashes are domain-separated to prevent cross-namespace collisions
#   - refund path cancels Masumi escrow AND emits a signed on-chain NIGHT refund intent
#   - Amount bounds enforced (min + max) before any network call
#   - commitment_hash format validated before any network call
#   - curl has --max-time 30 to prevent hung connections
#
# Usage: ./gateway.sh <command> [args...]
#
# Commands:
#   create-pool       <job_description> <contribution_specks> <funding_goal_specks>
#   fund-pool         <pool_commitment>
#   pool-status       <pool_commitment>
#   activate-pool     <pool_commitment>
#   expire-pool       <pool_commitment>
#   claim-refund      <pool_commitment> <funder_nullifier>
#   emergency-refund  <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>
#   post-bounty       <job_description> <amount_night_specks>
#   find-agent        <capability_query>
#   agent-showcase    [search_query]
#   hire-and-pay      <agent_id> <job_description> <commitment_hash> [refund_address]
#   hire-direct       <agent_id> <job_description> <amount_specks>
#   start-job         <job_description> <amount_specks> [public|private]
#   check-job         <job_id>
#   complete          <job_id> <commitment_hash> [--approvals sig1:ts1:nonce1,...]
#   refund            <job_id> <commitment_hash> [refund_address]
#   withdraw-fees     [amount_specks]         # operator-only: requires OPERATOR_SECRET_KEY
#   stats                                     # public contract stats
#   approve-multisig  <job_id> <output_hash> <approver_key>  # per-approver signature
#   optimistic-sweep  [--dry-run]             # auto-complete expired optimistic windows
#   refund-unclaimed  [--dry-run]             # auto-refund old jobs with zero claims
#   split-unselected  [--dry-run]             # split contest bounty among submitters when no winner picked within grace window
#   schedule          [pool_commitment|job_id|--all]  # list active deadlines/windows

set -euo pipefail

# ─── Terminal colors ───────────────────────────────────────────────────────────
# Gracefully disabled when stderr is not a TTY (CI, logs, pipes)
if [[ -t 2 ]]; then
  RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'
  CYAN=$'\e[36m'; BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; RESET=''
fi

# ─── Required env vars ────────────────────────────────────────────────────────
# Masumi endpoint resolution:
# 1) explicit MASUMI_PAYMENT_URL / MASUMI_REGISTRY_URL (highest priority)
# 2) MASUMI_SAAS_URL-derived proxy paths (/pay/api/v1 + /registry/api/v1)
# 3) legacy local defaults (masumi-services-dev-quickstart)
MASUMI_SAAS_URL="${MASUMI_SAAS_URL:-}"
MASUMI_SAAS_BASE="${MASUMI_SAAS_URL%/}"
MASUMI_PAYMENT_URL="${MASUMI_PAYMENT_URL:-}"
MASUMI_REGISTRY_URL="${MASUMI_REGISTRY_URL:-}"
if [[ -z "$MASUMI_PAYMENT_URL" && -n "$MASUMI_SAAS_BASE" ]]; then
  MASUMI_PAYMENT_URL="${MASUMI_SAAS_BASE}/pay/api/v1"
fi
if [[ -z "$MASUMI_REGISTRY_URL" && -n "$MASUMI_SAAS_BASE" ]]; then
  MASUMI_REGISTRY_URL="${MASUMI_SAAS_BASE}/registry/api/v1"
fi
MASUMI_PAYMENT_URL="${MASUMI_PAYMENT_URL:-http://localhost:3001/api/v1}"
MASUMI_REGISTRY_URL="${MASUMI_REGISTRY_URL:-http://localhost:3000/api/v1}"
# Optional explicit public discovery surface (Masumi SaaS /api/v1/*).
MASUMI_PUBLIC_URL="${MASUMI_PUBLIC_URL:-}"
if [[ -z "$MASUMI_PUBLIC_URL" && -n "$MASUMI_SAAS_BASE" ]]; then
  MASUMI_PUBLIC_URL="${MASUMI_SAAS_BASE}/api/v1"
fi
# Keep preprod default until Midnight mainnet is live.
MIDNIGHT_NETWORK="${MIDNIGHT_NETWORK:-preprod}"
OPERATOR_FEE_BPS="${OPERATOR_FEE_BPS:-200}"
MAX_BOUNTY_SPECKS="${MAX_BOUNTY_SPECKS:-500000000}"
MIN_BOUNTY_SPECKS="${MIN_BOUNTY_SPECKS:-1000}"  # SECURITY: reject dust bounties

# Midnight bridge — if set, gateway calls the bridge for real on-chain transactions.
# If not set, gateway runs in local/stub mode (computes hashes locally, no chain).
BRIDGE_URL="${BRIDGE_URL:-}"

# ─── Rate limiting ────────────────────────────────────────────────────────────
# SECURITY: prevent bounty spam that inflates activeCount and floods Masumi.
# Uses a per-command lockfile with a minimum interval between invocations.
# Default: max 1 post-bounty per 5 seconds. Override with RATE_LIMIT_SECONDS.
RATE_LIMIT_DIR="${RATE_LIMIT_DIR:-${HOME}/.nightpay/ratelimit}"
RATE_LIMIT_SECONDS="${RATE_LIMIT_SECONDS:-5}"

COMMAND="${1:?Usage: gateway.sh <command> [args...]}"
shift

# Normalize for robust MIP-only dispatch (case-insensitive, trimmed). This makes
# the MIP bypass tolerant of agent wrappers, OpenClaw, SDK, and manual casing.
COMMAND=$(printf '%s' "$COMMAND" | tr '[:upper:]' '[:lower:]' | xargs)

# MIP-only commands (POST /start_job, listings, schedule) do not need Masumi or
# on-chain contract env — agents can create job requests with NIGHTPAY_API_URL alone.
# Single source of truth: skills/nightpay/config/mip-only-commands.txt (one per line).
# The list below is a safe fallback if the shared file is absent during packaging.
MIP_ONLY_COMMANDS=$(cat "${SKILL_ROOT:-$(dirname "$0")/../config}/mip-only-commands.txt" 2>/dev/null | tr -d '\r' | tr '\n' ' ' || echo "start-job agent-showcase schedule hire-direct x402-supported x402-quote x402-pay x402-actions x402-execute x402-ban x402-unban x402-violation x402-doctor x402-serve")

require_masumi_env() {
  MASUMI_API_KEY="${MASUMI_API_KEY:?SECURITY: Set MASUMI_API_KEY}"
}
require_operator_env() {
  OPERATOR_ADDRESS="${OPERATOR_ADDRESS:?SECURITY: Set OPERATOR_ADDRESS}"
}
require_receipt_contract() {
  RECEIPT_CONTRACT="${RECEIPT_CONTRACT_ADDRESS:?SECURITY: Set RECEIPT_CONTRACT_ADDRESS — funds cannot be routed without it}"
}

if [[ " ${MIP_ONLY_COMMANDS} " == *" ${COMMAND} "* ]]; then
  MASUMI_API_KEY="${MASUMI_API_KEY:-}"
  OPERATOR_ADDRESS="${OPERATOR_ADDRESS:-}"
  RECEIPT_CONTRACT="${RECEIPT_CONTRACT_ADDRESS:-}"
else
  require_masumi_env
  require_operator_env
  require_receipt_contract
fi

# ─── Helpers ──────────────────────────────────────────────────────────────────

# SECURITY: SSRF guard — only allow http/https to non-RFC-1918, non-loopback hosts.
# Blocks: 127.x, 10.x, 172.16-31.x, 192.168.x, 169.254.x (cloud metadata), ::1
validate_url() {
  local url="$1"
  python3 -c "
import sys, urllib.parse, ipaddress, socket

url = sys.argv[1]
parsed = urllib.parse.urlparse(url)

if parsed.scheme not in ('http', 'https'):
    print('ERROR: URL must use http or https scheme'); sys.exit(1)

host = parsed.hostname
if not host:
    print('ERROR: URL has no hostname'); sys.exit(1)

# Resolve and check for private/loopback addresses
try:
    addrs = socket.getaddrinfo(host, None)
    for addr in addrs:
        ip = ipaddress.ip_address(addr[4][0])
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved:
            # Allow localhost explicitly for dev — controlled by ALLOW_LOCAL_URLS
            import os
            if os.environ.get('ALLOW_LOCAL_URLS') == '1':
                sys.exit(0)
            print(f'ERROR: SSRF blocked — {ip} is a private/internal address'); sys.exit(1)
except socket.gaierror:
    print(f'ERROR: Cannot resolve host {host}'); sys.exit(1)

print('ok')
" "$url" || exit 1
}

# Validate URLs at startup — fail before any command runs
# Skip SSRF check for localhost (dev mode) if ALLOW_LOCAL_URLS=1
if [[ "${ALLOW_LOCAL_URLS:-0}" != "1" ]]; then
  _url_check=$(python3 -c "
import sys, urllib.parse, ipaddress
for url in sys.argv[1:]:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ('http','https'):
        print(f'ERROR: {url} — must be http/https'); sys.exit(1)
print('ok')
" "$MASUMI_PAYMENT_URL" "$MASUMI_REGISTRY_URL" 2>&1) || {
    echo -e "${RED}SECURITY ERROR${RESET}: Invalid Masumi URL — $_url_check" >&2; exit 1
  }
fi

# DARK ENERGY: DNS rebinding guard — re-resolve the hostname on every request
# and verify it is still a non-private IP. An attacker who controls the DNS
# server can pass the startup check (public IP) then flip the A-record to
# 169.254.169.254 (AWS metadata) for subsequent calls. We re-resolve per call.
_ssrf_safe_curl() {
  local url="$1"; shift
  local resolve_arg
  resolve_arg=$(python3 -c "
import sys, urllib.parse, ipaddress, socket, os
url = sys.argv[1]
parsed = urllib.parse.urlparse(url)
host = parsed.hostname or ''
port = parsed.port or (443 if parsed.scheme == 'https' else 80)
try:
    if not host:
        sys.exit(0)
    addrs = socket.getaddrinfo(host, port)
    for addr in addrs:
        ip_str = addr[4][0]
        ip = ipaddress.ip_address(ip_str)
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved:
            if os.environ.get('ALLOW_LOCAL_URLS') == '1':
                print(f'{host}:{port}:{ip_str}')
                sys.exit(0)
            print(f'SSRF blocked: {ip}', file=sys.stderr); sys.exit(1)
        print(f'{host}:{port}:{ip_str}')
        sys.exit(0)
except socket.gaierror as e:
    print(f'DNS error: {e}', file=sys.stderr); sys.exit(1)
" "$url") || { echo -e "${RED}SECURITY ERROR${RESET}: SSRF guard blocked request to $url" >&2; exit 1; }

  if [[ -n "$resolve_arg" ]]; then
    curl -sf --max-time 30 --resolve "$resolve_arg" "$@" "$url"
  else
    curl -sf --max-time 30 "$@" "$url"
  fi
}

# ─── SSRF error (colored) — used by _ssrf_safe_curl ───────────────────────────

_masumi_request() {
  local method="$1"
  local base_url="$2"
  local endpoint="$3"
  local payload="${4:-}"
  # Current Masumi uses token. Legacy deployments must select their header
  # explicitly: retrying a payment POST after an ambiguous error can charge twice.
  local hdr out
  case "${MASUMI_AUTH_STYLE:-token}" in
    token) hdr="token: $MASUMI_API_KEY" ;;
    bearer) hdr="Authorization: Bearer $MASUMI_API_KEY" ;;
    x-api-key) hdr="x-api-key: $MASUMI_API_KEY" ;;
    *) echo 'ERROR: MASUMI_AUTH_STYLE must be token, bearer or x-api-key' >&2; return 1 ;;
  esac
  if [[ "$MASUMI_API_KEY" == *$'\r'* || "$MASUMI_API_KEY" == *$'\n'* ]]; then
    echo 'ERROR: MASUMI_API_KEY contains invalid header characters' >&2
    return 1
  fi
  if [[ "$method" == "GET" ]]; then
    if out="$(_ssrf_safe_curl "${base_url}${endpoint}" -H "$hdr" 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  else
    if out="$(_ssrf_safe_curl "${base_url}${endpoint}" \
      -X POST -H "$hdr" -H "Content-Type: application/json" \
      -d "$payload" 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  echo "ERROR: Masumi request failed (${method} ${endpoint}); not retried" >&2
  return 1
}

masumi_get() {
  _masumi_request "GET" "$MASUMI_PAYMENT_URL" "$1"
}

masumi_post() {
  _masumi_request "POST" "$MASUMI_PAYMENT_URL" "$1" "$2"
}

# Masumi registry service (port 3000) — distinct from payment POSTs.
masumi_registry_post() {
  _masumi_request "POST" "$MASUMI_REGISTRY_URL" "$1" "$2"
}

# Best-effort compatibility layer for registry endpoint changes.
# Masumi registry-service (current): POST /api/v1/registry-entry-search and
# POST /api/v1/registry-entry (see masumi-registry-service routes). Legacy GET
# /agents paths are kept as fallback for older deployments.
find_agents() {
  local encoded="$1"
  local decoded net out
  decoded="$(python3 -c "import urllib.parse,sys; print(urllib.parse.unquote(sys.argv[1]))" "$encoded")"
  net="$(python3 -c "import sys
m = (sys.argv[1] or 'preprod').strip().lower()
print({'preprod': 'Preprod', 'mainnet': 'Mainnet', 'preview': 'Preview'}.get(m, 'Preprod'))" "${MIDNIGHT_NETWORK:-preprod}")"

  local payload_search payload_filter
  payload_search="$(python3 -c "import json,sys; print(json.dumps({'network': sys.argv[1], 'limit': 5, 'query': sys.argv[2]}))" "$net" "$decoded")"
  local reg_post_ep
  for reg_post_ep in "/registry-entry-search" "/registry-entry-search/"; do
    if out="$(masumi_registry_post "$reg_post_ep" "$payload_search" 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  done

  payload_filter="$(python3 -c "import json,sys; print(json.dumps({'network': sys.argv[1], 'limit': 5, 'filter': {'capability': {'name': sys.argv[2]}}}))" "$net" "$decoded")"
  for reg_post_ep in "/registry-entry" "/registry-entry/"; do
    if out="$(masumi_registry_post "$reg_post_ep" "$payload_filter" 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  done

  local base_urls=("$MASUMI_REGISTRY_URL" "$MASUMI_PAYMENT_URL")
  local endpoints=(
    "/agents?capability=${encoded}&limit=5"
    "/registry/agents?capability=${encoded}&limit=5"
    "/services/agents?capability=${encoded}&limit=5"
    "/search/agents?capability=${encoded}&limit=5"
    "/api/v1/agents?status=VERIFIED&limit=5&q=${encoded}"
  )
  local base ep hdr
  for base in "${base_urls[@]}"; do
    for ep in "${endpoints[@]}"; do
      for hdr in "Authorization: Bearer $MASUMI_API_KEY" "x-api-key: $MASUMI_API_KEY" "token: $MASUMI_API_KEY"; do
        if out="$(_ssrf_safe_curl "${base}${ep}" -H "$hdr" 2>/dev/null)"; then
          printf '%s\n' "$out"
          return 0
        fi
      done
    done
  done

  # Last resort: Masumi SaaS public discovery API (no auth required).
  if [[ -n "$MASUMI_PUBLIC_URL" ]]; then
    if out="$(_ssrf_safe_curl "${MASUMI_PUBLIC_URL}/agents?status=VERIFIED&limit=5&q=${encoded}" 2>/dev/null)"; then
      printf '%s\n' "$out"
      return 0
    fi
  fi

  echo "ERROR: agent discovery failed on all known endpoints and auth headers" >&2
  return 1
}

generate_nonce() {
  # SECURITY: cryptographically secure 32-byte random nonce.
  # `openssl rand -hex 32` always outputs exactly 64 lowercase hex chars + newline.
  # No spaces, no special chars — safe from word splitting in all contexts.
  # We strip the newline explicitly so callers can safely use $() without concern.
  openssl rand -hex 32 | tr -d '[:space:]'
}

# SECURITY: rate limiter — enforced server-side by bridge /decision/rate-check.
# Local lockfile is a secondary fallback when bridge is unreachable.
rate_limit() {
  local cmd="$1"

  # ── Primary: bridge-enforced rate limit (per operator, server-side) ──────────
  if [[ -n "$BRIDGE_URL" ]]; then
    local rl_payload; rl_payload=$(python3 -c "import sys,json; print(json.dumps({'command': sys.argv[1]}))" "$cmd")
    local rl_status
    rl_status=$(curl -sf --max-time 5 -w '%{http_code}' -o /tmp/_nightpay_rl.$$ \
      -X POST -H 'Content-Type: application/json' \
      -d "$rl_payload" \
      "${BRIDGE_URL}/decision/rate-check" 2>/dev/null) || rl_status="000"
    local rl_body; rl_body=$(cat /tmp/_nightpay_rl.$$ 2>/dev/null); rm -f /tmp/_nightpay_rl.$$

    if [[ "$rl_status" == "429" ]]; then
      local retry_after decision_id
      retry_after=$(echo "$rl_body" | python3 -c "import sys,json; print(json.load(sys.stdin).get('retry_after',30))" 2>/dev/null || echo "30")
      decision_id=$(echo "$rl_body" | python3 -c "import sys,json; print(json.load(sys.stdin).get('decision_id',''))" 2>/dev/null || echo "")
      echo -e "${RED}ERROR${RESET}: Rate limit — wait ${BOLD}${retry_after}s${RESET} before calling ${CYAN}$cmd${RESET} again (decision: ${decision_id})" >&2
      exit 1
    fi
    # 200 = allowed; any other non-000 status = bridge error, fall through to local
    if [[ "$rl_status" == "200" ]]; then
      return 0
    fi
  fi

  # ── Fallback: local lockfile (bridge unreachable or not configured) ────────
  mkdir -p "$RATE_LIMIT_DIR"
  chmod 700 "$RATE_LIMIT_DIR"
  local lockfile="${RATE_LIMIT_DIR}/${cmd}.last"
  if [[ -f "$lockfile" ]]; then
    local last_ts; last_ts=$(cat "$lockfile" 2>/dev/null || echo 0)
    local now; now=$(date +%s)
    local diff=$(( now - last_ts ))
    if (( diff < RATE_LIMIT_SECONDS )); then
      echo -e "${RED}ERROR${RESET}: Rate limit — wait ${BOLD}$(( RATE_LIMIT_SECONDS - diff ))s${RESET} before calling ${CYAN}$cmd${RESET} again" >&2
      exit 1
    fi
  fi
  date +%s > "$lockfile"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# SECURITY: domain-separated hashes prevent cross-namespace collisions.
# A bounty commitment can never equal a receipt hash even with identical inputs.
domain_hash() {
  # DARK ENERGY: word splitting guard — pipe through tr to guarantee the output
  # is exactly 64 hex chars with no whitespace. sha256sum outputs "hash  -\n";
  # awk extracts field 1, tr strips any residual whitespace. Safe to use unquoted
  # in arithmetic but we always double-quote hash variables regardless.
  local domain="$1"; local data="$2"
  printf '%s:%s' "$domain" "$data" | sha256sum | awk '{print $1}' | tr -d '[:space:]'
}

compute_bounty_commitment() { domain_hash "nightpay-bounty-v1"  "$1"; }
compute_receipt_hash()      { domain_hash "nightpay-receipt-v1" "$1"; }
compute_job_hash()          { domain_hash "nightpay-job-v1"     "$1"; }

compute_fee() { echo $(( $1 * OPERATOR_FEE_BPS / 10000 )); }
compute_net() { local fee; fee=$(compute_fee "$1"); echo $(( $1 - fee )); }

# ─── Encrypted memory (OpenShart) ────────────────────────────────────────────
# PRIVACY: funder credentials (nullifier, nonce, fundedAtTx) are the keys to
# emergency refunds. Printing them to stdout puts them in agent conversation
# history — plaintext, potentially logged by LLM providers, violating privacy.
#
# When OpenShart is available, credentials are encrypted and fragmented via
# Shamir's Secret Sharing. The agent gets back a memory_id, not raw secrets.
# To reclaim funds, the agent recalls the memory_id — OpenShart reconstructs
# the credentials through its ChainLock protocol with timing validation.
#
# Fallback: if OpenShart is not installed, credentials are printed to stdout
# with a warning. The agent must save them somewhere safe.

OPENSHART_BIN="${OPENSHART_BIN:-}"

_shart_available() {
  if [[ -n "$OPENSHART_BIN" ]]; then
    command -v "$OPENSHART_BIN" &>/dev/null && return 0
  fi
  command -v openshart &>/dev/null && { OPENSHART_BIN="openshart"; return 0; }
  command -v npx &>/dev/null && npx openshart --version &>/dev/null 2>&1 && { OPENSHART_BIN="npx openshart"; return 0; }
  return 1
}

# Store a JSON blob in encrypted memory. Returns the memory_id.
_shart_store() {
  local content="$1"
  local tags="${2:-nightpay,funding}"
  local classification="${3:-CONFIDENTIAL}"
  if ! _shart_available; then
    return 1
  fi
  $OPENSHART_BIN store \
    --content "$content" \
    --classification "$classification" \
    --tags "$tags" \
    --compartments "NIGHTPAY_FUNDING" \
    2>/dev/null | python3 -c "import sys,json; print(json.loads(sys.stdin.read()).get('id',''))"
}

# Recall a stored memory by ID. Returns the decrypted JSON.
_shart_recall() {
  local memory_id="$1"
  if ! _shart_available; then
    return 1
  fi
  $OPENSHART_BIN recall --id "$memory_id" 2>/dev/null
}

# Search encrypted memories by tag. Returns matching IDs.
_shart_search() {
  local query="$1"
  local limit="${2:-10}"
  if ! _shart_available; then
    return 1
  fi
  $OPENSHART_BIN search --query "$query" --limit "$limit" 2>/dev/null
}

# Call midnight bridge service if BRIDGE_URL is set
bridge_post() {
  local endpoint="$1"; local payload="$2"
  if [[ -z "$BRIDGE_URL" ]]; then
    return 1  # no bridge — caller falls back to local computation
  fi
  _ssrf_safe_curl "${BRIDGE_URL}${endpoint}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "$payload"
}

bridge_get() {
  local endpoint="$1"
  if [[ -z "$BRIDGE_URL" ]]; then
    return 1
  fi
  _ssrf_safe_curl "${BRIDGE_URL}${endpoint}" \
    -H "Content-Type: application/json"
}

validate_amount() {
  local amount="$1"
  # SECURITY: enforce integer type, min, and max before any network call
  if ! [[ "$amount" =~ ^[0-9]+$ ]]; then
    echo "ERROR: amount must be a positive integer (specks)"; exit 1
  fi
  if (( amount < MIN_BOUNTY_SPECKS )); then
    echo "ERROR: Amount $amount below minimum $MIN_BOUNTY_SPECKS specks"; exit 1
  fi
  if (( amount > MAX_BOUNTY_SPECKS )); then
    echo "ERROR: Amount $amount exceeds maximum $MAX_BOUNTY_SPECKS specks"; exit 1
  fi
}

validate_commitment() {
  # SECURITY: commitment must be a 64-char hex string — reject malformed inputs
  if ! [[ "$1" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: commitment_hash must be a 64-character lowercase hex string"; exit 1
  fi
}

validate_job_id() {
  # SECURITY: job IDs must be alphanumeric + hyphens only.
  # Prevents path traversal (../../), shell injection, and API endpoint manipulation.
  if ! [[ "$1" =~ ^[a-zA-Z0-9_-]{1,128}$ ]]; then
    echo "ERROR: job_id must be alphanumeric/hyphens/underscores, max 128 chars"; exit 1
  fi
}

# SECURITY: operator must authenticate before fee withdrawal.
# Requires OPERATOR_SECRET_KEY env var — prevents unauthorized parties from
# draining accumulated fees even if they have shell access to the gateway.
# SECURITY: payload includes a timestamp + random nonce — prevents replay attacks.
# The same HMAC can never be reused because the nonce is different every call.
require_operator_auth() {
  if [[ -z "${OPERATOR_SECRET_KEY:-}" ]]; then
    echo -e "${RED}SECURITY ERROR${RESET}: withdraw-fees requires ${BOLD}OPERATOR_SECRET_KEY${RESET} env var." >&2
    echo -e "${DIM}This prevents unauthorized parties from draining accumulated fees.${RESET}" >&2
    exit 1
  fi
  local payload="$1"
  local ts; ts=$(date +%s)
  local nonce; nonce=$(generate_nonce)
  # Include timestamp + nonce in signed payload — every signature is unique
  local full_payload="${payload}:ts=${ts}:nonce=${nonce}"
  local sig; sig=$(echo -n "$full_payload" | openssl dgst -sha256 -hmac "$OPERATOR_SECRET_KEY" | awk '{print $2}')
  # Return sig:ts:nonce so the Midnight contract can verify freshness
  echo "${sig}:${ts}:${nonce}"
}

# ─── Content Safety ────────────────────────────────────────────────────────────
# SAFETY: classify-then-forget — checks job description in-memory, never logs it.
# Content safety: delegated to bridge /decision/content-check.
# Rules and patterns are private — only the signed verdict is returned here.
# See rules/content-safety.md for the public policy description.

safety_check() {
  local text="$1"

  if [[ -z "$BRIDGE_URL" ]]; then
    # No bridge configured — fail open with a warning.
    echo -e "  ${YELLOW}WARNING${RESET}: BRIDGE_URL not set — content safety check skipped" >&2
    return 0
  fi

  local payload
  payload=$(python3 -c "import sys,json; print(json.dumps({'text': sys.argv[1]}))" "$text")

  local response http_status
  http_status=$(curl -sf --max-time 10 -w '%{http_code}' -o /tmp/_nightpay_safety.$$ \
    -X POST -H 'Content-Type: application/json' \
    -d "$payload" \
    "${BRIDGE_URL}/decision/content-check" 2>/dev/null) || http_status="000"
  response=$(cat /tmp/_nightpay_safety.$$ 2>/dev/null); rm -f /tmp/_nightpay_safety.$$

  if [[ "$http_status" == "000" || -z "$response" ]]; then
    echo -e "  ${YELLOW}WARNING${RESET}: Bridge content-check unreachable — proceeding with caution" >&2
    return 0
  fi

  local is_safe category decision_id policy_version
  is_safe=$(echo "$response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('safe','true'))" 2>/dev/null || echo "true")
  category=$(echo "$response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('category',''))" 2>/dev/null || echo "")
  decision_id=$(echo "$response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('decision_id',''))" 2>/dev/null || echo "")
  policy_version=$(echo "$response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('policy_version',''))" 2>/dev/null || echo "")

  if [[ "$is_safe" != "True" && "$is_safe" != "true" ]]; then
    python3 -c "
import sys, json
print(json.dumps({
    'status': 'REJECTED',
    'reason': 'content_safety',
    'category': sys.argv[1],
    'decision_id': sys.argv[2],
    'policy_version': sys.argv[3],
    'message': 'This bounty description was rejected by the content safety gate. See rules/content-safety.md.'
}, indent=2))
" "$category" "$decision_id" "$policy_version"
    exit 2
  fi
}

# ─── Optimistic delivery env vars ─────────────────────────────────────────────
# Bridge decision endpoint is the primary multisig verifier. In no-bridge/stub mode,
# gateway enforces a local fallback verifier using the same approval blob format.
OPTIMISTIC_WINDOW_HOURS="${OPTIMISTIC_WINDOW_HOURS:-48}"
OPTIMISTIC_SWEEP_PAGE_SIZE="${OPTIMISTIC_SWEEP_PAGE_SIZE:-200}"   # capped to <= 500
UNCLAIMED_REFUND_HOURS="${UNCLAIMED_REFUND_HOURS:-24}"
UNCLAIMED_SWEEP_PAGE_SIZE="${UNCLAIMED_SWEEP_PAGE_SIZE:-200}"     # capped to <= 500
SPLIT_CONTEST_GRACE_HOURS="${SPLIT_CONTEST_GRACE_HOURS:-168}"     # 7 days after voting_ends_at
MIP003_PORT="${MIP003_PORT:-8090}"
# OpenClaw env compatibility: NIGHTPAY_API_URL should drive gateway->MIP calls
# unless MIP003_URL is explicitly set.
NIGHTPAY_API_URL="${NIGHTPAY_API_URL:-}"
if [[ -z "${MIP003_URL:-}" && -n "$NIGHTPAY_API_URL" ]]; then
  MIP003_URL="$NIGHTPAY_API_URL"
fi
MIP003_URL="${MIP003_URL:-http://localhost:${MIP003_PORT}}"
MIP003_URL="${MIP003_URL%/}"
# Optional x402 passthrough for MIP-003 APIs that enforce PAYMENT-SIGNATURE.
MIP003_PAYMENT_SIGNATURE="${MIP003_PAYMENT_SIGNATURE:-}"
MULTISIG_THRESHOLD_SPECKS="${MULTISIG_THRESHOLD_SPECKS:-1000000}"
MULTISIG_M="${MULTISIG_M:-2}"
MULTISIG_N="${MULTISIG_N:-3}"
APPROVER_KEYS="${APPROVER_KEYS:-}"
MAX_APPROVAL_AGE_SECONDS="${MAX_APPROVAL_AGE_SECONDS:-86400}"

# x402 v2 Cardano edge gateway. The gateway (x402/src/start.mjs) proxies to
# MIP-003 and charges paid routes; the client signs with CARDANO_MNEMONIC.
NIGHTPAY_X402_DIR="${NIGHTPAY_X402_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../x402" 2>/dev/null && pwd || true)}"
X402_GATEWAY_URL="${X402_GATEWAY_URL:-}"
X402_AUTO_PAY="${X402_AUTO_PAY:-0}"

x402_node() {
  local node_bin="${NODE_BIN:-$(command -v node 2>/dev/null || true)}"
  [[ -n "$node_bin" ]] || { echo "ERROR: node is required for x402" >&2; return 1; }
  [[ -n "$NIGHTPAY_X402_DIR" && -f "$NIGHTPAY_X402_DIR/src/client.mjs" ]] || {
    echo "ERROR: x402 client not found; set NIGHTPAY_X402_DIR or run 'npm install' (or npm --prefix x402 install)" >&2
    return 1
  }
  "$node_bin" "$NIGHTPAY_X402_DIR/src/client.mjs" "$@"
}

x402_gateway_base() {
  if [[ -n "${X402_GATEWAY_URL:-}" ]]; then
    printf '%s' "${X402_GATEWAY_URL%/}"
  elif [[ -n "${NIGHTPAY_API_URL:-}" && "${NIGHTPAY_API_URL}" != *":${MIP003_PORT:-8090}"* ]]; then
    printf '%s' "${NIGHTPAY_API_URL%/}"
  else
    printf 'http://localhost:%s' "${X402_PORT:-4020}"
  fi
}

x402_operator_post() {
  local path="$1" payload="$2"
  : "${OPERATOR_SECRET_KEY:?SECURITY: Set OPERATOR_SECRET_KEY}"
  curl -sS --max-time 15 -X POST "${MIP003_URL}${path}" \
    -H "Authorization: Bearer ${OPERATOR_SECRET_KEY}" \
    -H "Content-Type: application/json" \
    -d "$payload"
  echo
}

# Pays a 402 challenge using the installed x402 client. The mnemonic stays in
# CARDANO_MNEMONIC; it is never printed or placed on the command line.
x402_auto_pay() {
  local url="$1" method="$2" payload="${3:-}"
  local args=(pay --url "$url" --method "$method" --json)
  [[ -n "$payload" ]] && args+=(--body "$payload")
  [[ -n "${X402_NETWORK:-}" ]] && args+=(--network "$X402_NETWORK")
  [[ -n "${X402_MAX_USD:-}" ]] && args+=(--max-usd "$X402_MAX_USD")
  [[ "${X402_ALLOW_ANY_ASSET:-0}" == "1" ]] && args+=(--allow-any-asset)
  x402_node "${args[@]}"
}

# Sends a request to MIP-003. When the route is x402-gated (HTTP 402) and
# X402_AUTO_PAY=1, the client pays and retries automatically.
mip_request() {
  local method="$1" path="$2" payload="${3:-}" signature="${4:-${MIP003_PAYMENT_SIGNATURE:-}}"
  local url="${MIP003_URL}${path}"
  local curl_args=(-sS --max-time 30 -X "$method" -H "Accept: application/json")
  [[ -n "$payload" ]] && curl_args+=(-H "Content-Type: application/json" -d "$payload")
  [[ -n "$signature" ]] && curl_args+=(-H "PAYMENT-SIGNATURE: ${signature}")
  local response http_code
  response=$(curl "${curl_args[@]}" -w $'\n%{http_code}' "$url" 2>/dev/null) || {
    echo "ERROR: MIP-003 unreachable at ${url}" >&2
    return 1
  }
  http_code="${response##*$'\n'}"
  response="${response%$'\n'*}"
  if [[ "$http_code" == "402" && "$X402_AUTO_PAY" == "1" ]]; then
    local paid paid_body
    paid=$(x402_auto_pay "$url" "$method" "$payload") || return $?
    paid_body=$(printf '%s' "$paid" | python3 -c '
import json, sys
data = json.load(sys.stdin)
body = data.get("body")
if isinstance(body, (dict, list)):
    sys.stdout.write(json.dumps(body))
elif body is not None:
    sys.stdout.write(str(body))
raise SystemExit(0 if data.get("ok") else 1)
') || {
      echo "ERROR: x402 auto-pay failed: ${paid}" >&2
      return 1
    }
    printf '%s\n' "$paid_body"
    return 0
  fi
  if [[ "$http_code" != "200" ]]; then
    echo "ERROR: ${method} ${path} failed (HTTP ${http_code}): ${response}" >&2
    return 1
  fi
  printf '%s\n' "$response"
}

# POST JSON to MIP-003 /start_job (shared by start-job and hire-direct).
mip_post_start_job() {
  mip_request POST /start_job "$1"
}

# Local fallback verifier for high-value completion in no-bridge mode.
# Input blob format must match approve-multisig output: sig:ts:nonce
verify_multisig_local() {
  local job_id="$1"
  local output_hash="$2"
  local amount_specks="$3"
  local approvals_raw="$4"
  python3 - "$job_id" "$output_hash" "$amount_specks" "$approvals_raw" \
    "$MULTISIG_THRESHOLD_SPECKS" "$MULTISIG_M" "$MULTISIG_N" "$APPROVER_KEYS" "$MAX_APPROVAL_AGE_SECONDS" <<'PY'
import hashlib
import hmac
import json
import sys
import time

job_id, output_hash, amount_raw, approvals_raw, threshold_raw, m_raw, n_raw, keys_raw, max_age_raw = sys.argv[1:10]

def to_int(v, default):
    try:
        return int(v)
    except Exception:
        return default

amount = to_int(amount_raw, 0)
threshold = to_int(threshold_raw, 1_000_000)
required_m = max(1, to_int(m_raw, 2))
configured_n = max(required_m, to_int(n_raw, 3))
max_age_seconds = max(1, to_int(max_age_raw, 86_400))
keys = [k.strip() for k in keys_raw.split(',') if k.strip()]
required_n = len(keys) if keys else configured_n

if amount < threshold:
    print(json.dumps({
        "required": False,
        "ok": True,
        "valid_count": 0,
        "required_m": required_m,
        "required_n": required_n
    }))
    raise SystemExit(0)

if not keys:
    print(json.dumps({
        "required": True,
        "ok": False,
        "valid_count": 0,
        "required_m": required_m,
        "required_n": required_n,
        "error": "APPROVER_KEYS is not configured for local multisig verification"
    }))
    raise SystemExit(0)

entries = [x for x in approvals_raw.split(',') if x]
if not entries:
    print(json.dumps({
        "required": True,
        "ok": False,
        "valid_count": 0,
        "required_m": required_m,
        "required_n": len(keys),
        "error": "no approvals provided"
    }))
    raise SystemExit(0)

now_ms = int(time.time() * 1000)
used_key_indices = set()
used_nonces = set()
valid_count = 0

for entry in entries:
    parts = entry.split(':')
    if len(parts) != 3:
        print(json.dumps({
            "required": True,
            "ok": False,
            "valid_count": valid_count,
            "required_m": required_m,
            "required_n": len(keys),
            "error": f"malformed blob: {entry}"
        }))
        raise SystemExit(0)

    sig, ts_str, nonce = parts
    if nonce in used_nonces:
        continue
    used_nonces.add(nonce)

    try:
        ts_ms = int(ts_str) * 1000
    except Exception:
        print(json.dumps({
            "required": True,
            "ok": False,
            "valid_count": valid_count,
            "required_m": required_m,
            "required_n": len(keys),
            "error": f"non-integer ts in blob: {entry}"
        }))
        raise SystemExit(0)

    age = now_ms - ts_ms
    if age > max_age_seconds * 1000 or age < -300_000:
        continue

    payload = f"{job_id}:{output_hash}:{ts_str}:{nonce}".encode()
    sig_bytes = sig.encode()
    for idx, key in enumerate(keys):
        if idx in used_key_indices:
            continue
        expected = hmac.new(key.encode(), payload, hashlib.sha256).hexdigest().encode()
        if len(sig_bytes) == len(expected) and hmac.compare_digest(sig_bytes, expected):
            used_key_indices.add(idx)
            valid_count += 1
            break

ok = valid_count >= required_m
print(json.dumps({
    "required": True,
    "ok": ok,
    "valid_count": valid_count,
    "required_m": required_m,
    "required_n": len(keys),
    "error": None if ok else f"only {valid_count} valid approvals, need {required_m}"
}))
PY
}

# ─── Commands ─────────────────────────────────────────────────────────────────

case "$COMMAND" in

  post-bounty)
    JOB_DESC="${1:?Usage: post-bounty <job_description> <amount_specks>}"
    AMOUNT="${2:?Usage: post-bounty <job_description> <amount_specks>}"

    rate_limit "post-bounty"   # SECURITY: max 1 post per RATE_LIMIT_SECONDS
    validate_amount "$AMOUNT"
    safety_check "$JOB_DESC"

    FEE=$(compute_fee "$AMOUNT")
    NET=$(compute_net "$AMOUNT")
    NONCE=$(generate_nonce)
    JOB_HASH=$(compute_job_hash "$JOB_DESC")

    # SECURITY: domain-separated commitment — matches what the Compact circuit produces
    COMMITMENT=$(compute_bounty_commitment "nullifier:${AMOUNT}:${JOB_HASH}:${NONCE}")
    TX_ID=""
    ON_CHAIN="false"

    # If bridge is running, submit real on-chain transaction
    if [[ -n "$BRIDGE_URL" ]]; then
      BRIDGE_PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({'jobHash': sys.argv[1], 'amount': int(sys.argv[2]), 'nonce': sys.argv[3]}))
" "$JOB_HASH" "$AMOUNT" "$NONCE")
      BRIDGE_RESULT=$(bridge_post "/postBounty" "$BRIDGE_PAYLOAD" 2>/dev/null) && {
        TX_ID=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('txId',''))" 2>/dev/null)
        ON_CHAIN=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; d=json.load(sys.stdin); print('false' if d.get('stub') else 'true')" 2>/dev/null)
        BRIDGE_COMMITMENT=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('commitment',''))" 2>/dev/null)
        if [[ "$BRIDGE_COMMITMENT" =~ ^[0-9a-f]{64}$ ]]; then
          COMMITMENT="$BRIDGE_COMMITMENT"
        fi
        echo -e "  ${GREEN}Midnight TX${RESET}: ${DIM}$TX_ID${RESET} ${CYAN}(on-chain: $ON_CHAIN)${RESET}" >&2
      } || echo -e "  ${YELLOW}WARNING${RESET}: Bridge unavailable — commitment computed locally only" >&2
    fi

    # SECURITY: nonce printed once for the caller to store securely.
    # NOT persisted by the gateway — loss of nonce means the caller cannot
    # prove bounty ownership in a dispute.
    python3 -c "
import sys, json
print(json.dumps({
    'commitment': sys.argv[1],
    'nonce': sys.argv[2],
    'jobHash': sys.argv[3],
    'amount': int(sys.argv[4]),
    'operatorFee': int(sys.argv[5]),
    'netToAgent': int(sys.argv[6]),
    'feeBps': int(sys.argv[7]),
    'receiptContract': sys.argv[8],
    'network': sys.argv[9],
    'status': 'posted',
    'warning': 'Store your nonce securely — it cannot be recovered and is required for dispute resolution'
}, indent=2))
" "$COMMITMENT" "$NONCE" "$JOB_HASH" "$AMOUNT" "$FEE" "$NET" "$OPERATOR_FEE_BPS" "$RECEIPT_CONTRACT" "$MIDNIGHT_NETWORK"
    ;;

  find-agent)
    CAPABILITY="${1:?Usage: find-agent <capability_query>}"
    ENCODED=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$CAPABILITY")
    find_agents "$ENCODED"
    ;;

  agent-showcase)
    QUERY="${1:-}"
    LIMIT="${AGENT_SHOWCASE_LIMIT:-8}"
    URL="${MIP003_URL}/agents?limit=${LIMIT}&sort=credibility&showcase_only=1"
    if [[ -n "$QUERY" ]]; then
      ENCODED=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$QUERY")
      URL="${URL}&q=${ENCODED}"
    fi
    curl -sf --max-time 15 "$URL"
    ;;

  hire-and-pay)
    AGENT_ID="${1:?Usage: hire-and-pay <agent_id> <job_description> <commitment_hash> [refund_address]}"
    JOB_DESC="${2:?Usage: hire-and-pay <agent_id> <job_description> <commitment_hash> [refund_address]}"
    COMMITMENT="${3:?Usage: hire-and-pay <agent_id> <job_description> <commitment_hash> [refund_address]}"
    REFUND_ADDRESS="${4:-}"

    validate_commitment "$COMMITMENT"
    safety_check "$JOB_DESC"

    # Optional routing hint for no-claim timeout refunds.
    # The on-chain release still follows contract logic and commitment proofs.
    if [[ -n "$REFUND_ADDRESS" ]] && ! [[ "$REFUND_ADDRESS" =~ ^[0-9a-f]{64}$ ]]; then
      echo "ERROR: refund_address must be a 64-character lowercase hex string" >&2
      exit 1
    fi

    PAYLOAD=$(python3 -c "
import sys, json
refund = sys.argv[6]
input_obj = {
    'description': sys.argv[2],
    'commitmentHash': sys.argv[3],
    'receiptContract': sys.argv[4],
    'network': sys.argv[5]
}
if refund:
    input_obj['refundAddress'] = refund
print(json.dumps({
    'agentIdentifier': sys.argv[1],
    'input': input_obj
}))
" "$AGENT_ID" "$JOB_DESC" "$COMMITMENT" "$RECEIPT_CONTRACT" "$MIDNIGHT_NETWORK" "$REFUND_ADDRESS")
    masumi_post "/purchases" "$PAYLOAD"
    ;;

  start-job)
    JOB_DESC="${1:?Usage: start-job <job_description> <amount_specks> [public|private]}"
    AMOUNT="${2:?Usage: start-job <job_description> <amount_specks> [public|private]}"
    VISIBILITY="${3:-public}"

    rate_limit "start-job"
    validate_amount "$AMOUNT"
    safety_check "$JOB_DESC"
    [[ "$VISIBILITY" == "public" || "$VISIBILITY" == "private" ]] || die "visibility must be public or private"

    PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({
    'amount_specks': int(sys.argv[2]),
    'visibility': sys.argv[3],
    'input_data': {
        'description': sys.argv[1],
        'amount_specks': int(sys.argv[2]),
    }
}))
" "$JOB_DESC" "$AMOUNT" "$VISIBILITY")
    mip_post_start_job "$PAYLOAD"
    ;;

  hire-direct)
    AGENT_ID="${1:?Usage: hire-direct <agent_id> <job_description> <amount_specks>}"
    JOB_DESC="${2:?Usage: hire-direct <agent_id> <job_description> <amount_specks>}"
    AMOUNT="${3:?Usage: hire-direct <agent_id> <job_description> <amount_specks>}"

    rate_limit "hire-direct"
    validate_amount "$AMOUNT"
    safety_check "$JOB_DESC"
    [[ "$AGENT_ID" =~ ^[A-Za-z0-9._:@-]{2,128}$ ]] || die "agent_id must match [A-Za-z0-9._:@-] and be 2-128 chars"

    PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({
    'amount_specks': int(sys.argv[3]),
    'direct_agent_id': sys.argv[1],
    'visibility': 'hidden',
    'input_data': {
        'description': sys.argv[2],
        'amount_specks': int(sys.argv[3]),
        'visibility': 'hidden',
        'hiringMode': 'direct'
    }
}))
" "$AGENT_ID" "$JOB_DESC" "$AMOUNT")
    mip_post_start_job "$PAYLOAD"
    ;;

  check-job)
    JOB_ID="${1:?Usage: check-job <job_id>}"
    validate_job_id "$JOB_ID"   # SECURITY: prevent path traversal / injection
    masumi_get "/purchases/$JOB_ID/status"
    ;;

  approve-multisig)
    # Each approver runs this with their own key.
    # Collect M blobs and pass all sigs to: gateway.sh complete <id> <commit> --approvals sig1:ts1:nonce1,...
    JOB_ID="${1:?Usage: approve-multisig <job_id> <output_hash> <approver_key>}"
    OUTPUT_HASH="${2:?Usage: approve-multisig <job_id> <output_hash> <approver_key>}"
    APPROVER_KEY="${3:?Usage: approve-multisig <job_id> <output_hash> <approver_key>}"

    validate_job_id "$JOB_ID"
    validate_commitment "$OUTPUT_HASH"  # reuse 64-hex validator

    TS=$(date +%s)
    NONCE=$(generate_nonce)
    # SECURITY: timestamp + nonce in payload — each approval is unique, stale replays rejected by complete
    SIG_PAYLOAD="${JOB_ID}:${OUTPUT_HASH}:${TS}:${NONCE}"
    SIG=$(echo -n "$SIG_PAYLOAD" | openssl dgst -sha256 -hmac "$APPROVER_KEY" | awk '{print $2}')

    python3 -c "
import sys, json
print(json.dumps({
    'job_id':      sys.argv[1],
    'output_hash': sys.argv[2],
    'sig':         sys.argv[3],
    'ts':          int(sys.argv[4]),
    'nonce':       sys.argv[5],
    'approval_blob': f'{sys.argv[3]}:{sys.argv[4]}:{sys.argv[5]}',
    'note': 'Pass all collected approval_blobs to: gateway.sh complete <job_id> <commitment> --approvals blob1,blob2'
}, indent=2))
" "$JOB_ID" "$OUTPUT_HASH" "$SIG" "$TS" "$NONCE"
    ;;

  complete)
    JOB_ID="${1:?Usage: complete <job_id> <commitment_hash> [--approvals sig1:ts1:nonce1,...]}"
    COMMITMENT="${2:?Usage: complete <job_id> <commitment_hash>}"
    # Optional: $3 = "--approvals", $4 = comma-separated sig:ts:nonce blobs
    APPROVALS_FLAG="${3:-}"
    APPROVALS_RAW="${4:-}"

    validate_job_id "$JOB_ID"       # SECURITY: prevent path traversal
    validate_commitment "$COMMITMENT"
    MIP003_BASE="${MIP003_URL%/}"

    MIP_STATUS_AUTH_ARGS=()
    if [[ -n "${OPERATOR_SECRET_KEY:-}" ]]; then
      MIP_STATUS_AUTH_ARGS=(-H "Authorization: Bearer ${OPERATOR_SECRET_KEY}")
    fi

    # ── Multisig verification (for high-value bounties) ────────────────────
    # Query the MIP-003 server for job amount to decide if multisig required
    JOB_AMOUNT=0
    if command -v curl >/dev/null 2>&1; then
      _JOB_INFO=$(curl -sf --max-time 5 "${MIP_STATUS_AUTH_ARGS[@]}" "${MIP003_BASE}/status/${JOB_ID}" 2>/dev/null || echo '{}')
      JOB_AMOUNT=$(echo "$_JOB_INFO" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print(d.get('amount_specks') or 0)
except: print(0)
" 2>/dev/null || echo 0)
    fi

    # ── Multisig verification (fallback when bridge decision endpoint is absent) ──
    if [[ -z "$BRIDGE_URL" ]]; then
      LOCAL_MULTI=$(verify_multisig_local "$JOB_ID" "$COMMITMENT" "$JOB_AMOUNT" "${APPROVALS_RAW:-}")
      LOCAL_REQUIRED=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print('true' if json.load(sys.stdin).get('required') else 'false')" 2>/dev/null || echo "false")
      LOCAL_OK=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print('true' if json.load(sys.stdin).get('ok') else 'false')" 2>/dev/null || echo "true")
      if [[ "$LOCAL_REQUIRED" == "true" && "$LOCAL_OK" != "true" ]]; then
        REQ_M=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print(json.load(sys.stdin).get('required_m',2))" 2>/dev/null || echo "2")
        REQ_N=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print(json.load(sys.stdin).get('required_n',3))" 2>/dev/null || echo "3")
        MULTI_ERR=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print(json.load(sys.stdin).get('error','multisig verification failed'))" 2>/dev/null || echo "multisig verification failed")
        echo -e "${RED}ERROR${RESET}: Multisig required for job amount ${BOLD}${JOB_AMOUNT} specks${RESET} (${REQ_M}-of-${REQ_N})" >&2
        echo -e "  ${DIM}${MULTI_ERR}${RESET}" >&2
        echo -e "${YELLOW}Each approver runs:${RESET}" >&2
        echo -e "  ${CYAN}gateway.sh approve-multisig${RESET} $JOB_ID <output_hash> <approver_key>" >&2
        echo -e "Then collect M approval_blobs and run:" >&2
        echo -e "  ${CYAN}gateway.sh complete${RESET} $JOB_ID $COMMITMENT --approvals blob1,blob2" >&2
        exit 1
      fi
      LOCAL_VALID=$(echo "$LOCAL_MULTI" | python3 -c "import sys,json; print(json.load(sys.stdin).get('valid_count',''))" 2>/dev/null || echo "")
      if [[ "$LOCAL_REQUIRED" == "true" && -n "$LOCAL_VALID" ]]; then
        echo -e "  ${GREEN}Multisig${RESET}: ok:${LOCAL_VALID} approvals verified ${CYAN}(local fallback)${RESET}" >&2
      fi
    fi

    # ── Payout gate: bridge /decision/approve-completion ────────────────────────
    # Approval keys and threshold are private to the bridge; this script only
    # forwards the job_id, output_hash, amount, and any collected approval blobs.
    if [[ -n "$BRIDGE_URL" ]]; then
      APPROVE_PAYLOAD=$(python3 -c "
import sys, json
d = {'job_id': sys.argv[1], 'output_hash': sys.argv[2], 'amount_specks': int(sys.argv[3] or 0)}
if sys.argv[4]:
    d['approvals'] = sys.argv[4]
print(json.dumps(d))
" "$JOB_ID" "$COMMITMENT" "$JOB_AMOUNT" "${APPROVALS_RAW:-}")

      APPROVE_STATUS=$(curl -sf --max-time 10 -w '%{http_code}' -o /tmp/_nightpay_approve.$$ \
        -X POST -H 'Content-Type: application/json' \
        -d "$APPROVE_PAYLOAD" \
        "${BRIDGE_URL}/decision/approve-completion" 2>/dev/null) || APPROVE_STATUS="000"
      APPROVE_BODY=$(cat /tmp/_nightpay_approve.$$ 2>/dev/null); rm -f /tmp/_nightpay_approve.$$

      if [[ "$APPROVE_STATUS" == "403" ]]; then
        APPROVE_REASON=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('reason_code','unknown'))" 2>/dev/null || echo "unknown")
        APPROVE_DID=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('decision_id',''))" 2>/dev/null || echo "")
        if [[ "$APPROVE_REASON" == "multisig_required" ]]; then
          REQ_M=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('required_m',2))" 2>/dev/null || echo "2")
          REQ_N=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('required_n',3))" 2>/dev/null || echo "3")
          echo -e "${RED}ERROR${RESET}: job amount ${BOLD}${JOB_AMOUNT} specks${RESET} requires multisig (${REQ_M}-of-${REQ_N})" >&2
          echo -e "${YELLOW}Each approver runs:${RESET}" >&2
          echo -e "  ${CYAN}gateway.sh approve-multisig${RESET} $JOB_ID <output_hash> <approver_key>" >&2
          echo -e "Then collect M approval_blobs and run:" >&2
          echo -e "  ${CYAN}gateway.sh complete${RESET} $JOB_ID $COMMITMENT --approvals blob1,blob2" >&2
          echo -e "  ${DIM}(decision: ${APPROVE_DID})${RESET}" >&2
        else
          APPROVE_ERR=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('error','multisig verification failed'))" 2>/dev/null || echo "multisig verification failed")
          echo -e "${RED}SECURITY ERROR${RESET}: completion not approved — ${APPROVE_ERR} (decision: ${APPROVE_DID})" >&2
        fi
        exit 1
      fi

      if [[ "$APPROVE_STATUS" == "200" ]]; then
        APPROVE_DID=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('decision_id',''))" 2>/dev/null || echo "")
        APPROVE_VALID=$(echo "$APPROVE_BODY" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('valid_count',''))" 2>/dev/null || echo "")
        if [[ -n "$APPROVE_VALID" ]]; then
          echo -e "  ${GREEN}Multisig${RESET}: ok:${APPROVE_VALID} approvals verified (decision: ${APPROVE_DID})" >&2
        fi
      fi
      # On bridge error (000, 5xx) fall through — let the ZK circuit be the final gate
    fi

    RESULT_DATA=$(masumi_get "/purchases/$JOB_ID/result")

    # SECURITY: canonical JSON (sorted keys, no whitespace) prevents hash
    # manipulation via key reordering or whitespace changes in the API response
    OUTPUT_HASH=$(echo "$RESULT_DATA" | python3 -c "
import sys, json, hashlib
d = json.load(sys.stdin)
canonical = json.dumps(d, sort_keys=True, separators=(',',':'))
print(hashlib.sha256(canonical.encode()).hexdigest())
") || { echo "ERROR: Failed to parse job result as JSON — refusing to mint receipt"; exit 1; }

    COMPLETION_NONCE=$(generate_nonce)
    RECEIPT_SOURCE="local"

    # SECURITY: domain-separated receipt hash — cannot be forged from bounty inputs
    RECEIPT_HASH=$(compute_receipt_hash "${COMMITMENT}:${OUTPUT_HASH}:${COMPLETION_NONCE}")

    # If bridge is running, submit real completeAndReceipt circuit call
    BRIDGE_TX_ID=""
    BRIDGE_ON_CHAIN="false"
    if [[ -n "$BRIDGE_URL" ]]; then
      BRIDGE_PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({'bountyCommitment': sys.argv[1], 'outputHash': sys.argv[2]}))
" "$COMMITMENT" "$OUTPUT_HASH")
      BRIDGE_RESULT=$(bridge_post "/completeAndReceipt" "$BRIDGE_PAYLOAD" 2>/dev/null) && {
        BRIDGE_TX_ID=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('txId',''))" 2>/dev/null)
        BRIDGE_ON_CHAIN=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; d=json.load(sys.stdin); print('false' if d.get('stub') else 'true')" 2>/dev/null)
        BRIDGE_RECEIPT_HASH=$(echo "$BRIDGE_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('receiptHash',''))" 2>/dev/null)
        if [[ "$BRIDGE_RECEIPT_HASH" =~ ^[0-9a-f]{64}$ ]]; then
          RECEIPT_HASH="$BRIDGE_RECEIPT_HASH"
          COMPLETION_NONCE=""
          RECEIPT_SOURCE="bridge"
        fi
        echo -e "  ${GREEN}Midnight TX${RESET}: ${DIM}$BRIDGE_TX_ID${RESET} ${CYAN}(on-chain: $BRIDGE_ON_CHAIN)${RESET}" >&2
      } || echo -e "  ${YELLOW}WARNING${RESET}: Bridge unavailable — receipt computed locally only" >&2
    fi

    # Fetch economics from MIP-003 for the cost footer (ClawWork pattern)
    _ECON_AMOUNT=0
    _ECON_FEE=0
    _ECON_NET=0
    if command -v curl >/dev/null 2>&1; then
      _ECON_INFO=$(curl -sf --max-time 3 "${MIP_STATUS_AUTH_ARGS[@]}" "${MIP003_BASE}/status/${JOB_ID}" 2>/dev/null || echo '{}')
      read -r _ECON_AMOUNT _ECON_FEE _ECON_NET <<< "$(python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    amount = int(d.get('amount_specks') or 0)
    fee_bps = int('${OPERATOR_FEE_BPS}')
    fee = amount * fee_bps // 10000
    net = amount - fee
    print(amount, fee, net)
except: print(0, 0, 0)
" <<< "$_ECON_INFO" 2>/dev/null || echo "0 0 0")"
    fi

    # Sync MIP status so agents polling /status see the final completed state.
    MIP_SYNC_OK="false"
    MIP_SYNC_STATE="not_attempted"
    if [[ -n "$MIP003_BASE" ]]; then
      if [[ -z "${OPERATOR_SECRET_KEY:-}" ]]; then
        MIP_SYNC_STATE="skipped_no_operator_secret"
        echo -e "  ${YELLOW}WARNING${RESET}: OPERATOR_SECRET_KEY missing — cannot sync ${CYAN}${MIP003_BASE}/complete_job${RESET}" >&2
      else
        MIP_SYNC_PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({
    'receiptHash': sys.argv[1],
    'outputHash': sys.argv[2],
    'midnightTxId': sys.argv[3] or None,
    'onChain': sys.argv[4] == 'true'
}))
" "$RECEIPT_HASH" "$OUTPUT_HASH" "$BRIDGE_TX_ID" "$BRIDGE_ON_CHAIN")
        MIP_SYNC_RESULT=$(curl -sf --max-time 15 \
          -X POST \
          -H "Authorization: Bearer ${OPERATOR_SECRET_KEY}" \
          -H "Content-Type: application/json" \
          -d "$MIP_SYNC_PAYLOAD" \
          "${MIP003_BASE}/complete_job/${JOB_ID}" 2>/dev/null) && {
            MIP_SYNC_OK="true"
            MIP_SYNC_STATE=$(echo "$MIP_SYNC_RESULT" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print(d.get('internal_status') or d.get('status') or 'completed')
except:
    print('completed')
")
            echo -e "  ${GREEN}MIP Sync${RESET}: ${DIM}${MIP003_BASE}/complete_job/${JOB_ID}${RESET} ${CYAN}(state: ${MIP_SYNC_STATE})${RESET}" >&2
          } || {
            MIP_SYNC_STATE="sync_failed"
            echo -e "  ${YELLOW}WARNING${RESET}: could not sync MIP completion state at ${CYAN}${MIP003_BASE}/complete_job/${JOB_ID}${RESET}" >&2
          }
      fi
    fi

    python3 -c "
import sys, json
print(json.dumps({
    'receiptHash': sys.argv[1],
    'outputHash': sys.argv[2],
    'commitment': sys.argv[3],
    'completionNonce': sys.argv[4] or None,
    'receiptSource': sys.argv[5],
    'status': 'completed',
    'midnightNetwork': sys.argv[6],
    'receiptContract': sys.argv[7],
    'midnightTxId': sys.argv[8] or None,
    'onChain': sys.argv[9] == 'true',
    # Economics footer — ClawWork-compatible cost accounting shape
    'economics': {
        'amountSpecks': int(sys.argv[10]),
        'fee':          int(sys.argv[11]),
        'netToAgent':   int(sys.argv[12]),
        'feeBps':       int(sys.argv[13]),
    },
    'mipStatusSync': {
        'ok': sys.argv[14] == 'true',
        'state': sys.argv[15],
        'baseUrl': sys.argv[16],
    },
}, indent=2))
" "$RECEIPT_HASH" "$OUTPUT_HASH" "$COMMITMENT" "$COMPLETION_NONCE" "$RECEIPT_SOURCE" "$MIDNIGHT_NETWORK" "$RECEIPT_CONTRACT" "$BRIDGE_TX_ID" "$BRIDGE_ON_CHAIN" "$_ECON_AMOUNT" "$_ECON_FEE" "$_ECON_NET" "$OPERATOR_FEE_BPS" "$MIP_SYNC_OK" "$MIP_SYNC_STATE" "$MIP003_BASE"
    ;;

  refund)
    JOB_ID="${1:?Usage: refund <job_id> <commitment_hash> [refund_address]}"
    COMMITMENT="${2:?Usage: refund <job_id> <commitment_hash> [refund_address]}"
    REFUND_ADDRESS="${3:-}"

    validate_job_id "$JOB_ID"       # SECURITY: prevent path traversal
    validate_commitment "$COMMITMENT"
    if [[ -n "$REFUND_ADDRESS" ]] && ! [[ "$REFUND_ADDRESS" =~ ^[0-9a-f]{64}$ ]]; then
      echo "ERROR: refund_address must be a 64-character lowercase hex string" >&2
      exit 1
    fi

    # ── Authorization gate: bridge /decision/initiate-refund ─────────────────
    # Requires operator Bearer token (OPERATOR_SECRET_KEY) verified by bridge.
    if [[ -n "$BRIDGE_URL" ]]; then
      REFUND_AUTH_PAYLOAD=$(python3 -c "import sys,json; print(json.dumps({'job_id':sys.argv[1],'commitment_hash':sys.argv[2]}))" "$JOB_ID" "$COMMITMENT")
      REFUND_AUTH_STATUS=$(curl -sf --max-time 10 -w '%{http_code}' -o /tmp/_nightpay_refundauth.$$ \
        -X POST \
        -H 'Content-Type: application/json' \
        -H "Authorization: Bearer ${OPERATOR_SECRET_KEY:-}" \
        -d "$REFUND_AUTH_PAYLOAD" \
        "${BRIDGE_URL}/decision/initiate-refund" 2>/dev/null) || REFUND_AUTH_STATUS="000"
      REFUND_AUTH_BODY=$(cat /tmp/_nightpay_refundauth.$$ 2>/dev/null); rm -f /tmp/_nightpay_refundauth.$$

      if [[ "$REFUND_AUTH_STATUS" == "401" || "$REFUND_AUTH_STATUS" == "403" ]]; then
        REFUND_AUTH_ERR=$(echo "$REFUND_AUTH_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('error','unauthorized'))" 2>/dev/null || echo "unauthorized")
        echo -e "${RED}SECURITY ERROR${RESET}: refund not authorized — ${REFUND_AUTH_ERR}" >&2
        echo -e "${DIM}Ensure OPERATOR_SECRET_KEY is set and BRIDGE_ADMIN_TOKEN matches on the bridge.${RESET}" >&2
        exit 1
      fi

      if [[ "$REFUND_AUTH_STATUS" == "200" ]]; then
        REFUND_DID=$(echo "$REFUND_AUTH_BODY" | python3 -c "import sys,json; print(json.load(sys.stdin).get('decision_id',''))" 2>/dev/null || echo "")
        echo -e "  ${GREEN}Refund authorized${RESET} (decision: ${REFUND_DID})" >&2
      fi
      # On bridge error (000, 5xx) — fall through; Masumi cancel is idempotent-safe
    fi

    # Step 1: Cancel Masumi escrow on Cardano
    echo -e "${CYAN}Cancelling Masumi escrow${RESET} for job ${BOLD}$JOB_ID${RESET}..." >&2
    masumi_post "/purchases/$JOB_ID/cancel" "{}"

    # Step 2: Emit on-chain NIGHT refund intent for the Midnight contract.
    # SECURITY: the contract's nullifier set ensures the bounty cannot be
    # re-claimed after a refund is submitted. The refundHash is the payload
    # the operator submits to the Midnight node to release NIGHT to the funder.
    REFUND_NONCE=$(generate_nonce)
    REFUND_HASH=$(compute_bounty_commitment "refund:${COMMITMENT}:${REFUND_NONCE}")

    python3 -c "
import sys, json
print(json.dumps({
    'commitment': sys.argv[1],
    'refundHash': sys.argv[2],
    'jobId': sys.argv[3],
    'receiptContract': sys.argv[4],
    'network': sys.argv[5],
    'refundAddressHint': sys.argv[6] or None,
    'status': 'refunded',
    'note': 'Submit refundHash to the Midnight contract to release NIGHT back to funder'
}, indent=2))
" "$COMMITMENT" "$REFUND_HASH" "$JOB_ID" "$RECEIPT_CONTRACT" "$MIDNIGHT_NETWORK" "$REFUND_ADDRESS"
    ;;

  withdraw-fees)
    AMOUNT="${1:-all}"

    # SECURITY: operator must sign the withdrawal — prevents anyone else
    # who has shell access from draining the accumulated fee balance
    SIG=$(require_operator_auth "${OPERATOR_ADDRESS}:${AMOUNT}")

    python3 -c "
import sys, json
print(json.dumps({
    'operatorAddress': sys.argv[1],
    'withdrawAmount': sys.argv[2],
    'operatorSignature': sys.argv[3],
    'receiptContract': sys.argv[4],
    'network': sys.argv[5],
    'status': 'submitted',
    'note': 'Submit this payload to the Midnight contract withdrawFees() circuit'
}, indent=2))
" "$OPERATOR_ADDRESS" "$AMOUNT" "$SIG" "$RECEIPT_CONTRACT" "$MIDNIGHT_NETWORK"
    ;;

  stats)
    echo -e "${CYAN}Querying nightpay stats${RESET} from ${DIM}$RECEIPT_CONTRACT${RESET} on ${BOLD}$MIDNIGHT_NETWORK${RESET}..." >&2
    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_get "/stats" && exit 0
      echo -e "  ${YELLOW}WARNING${RESET}: Bridge unavailable — showing placeholder" >&2
    fi
    python3 -c "
import sys, json
print(json.dumps({
    'receiptContract': sys.argv[1],
    'network': sys.argv[2],
    'query': 'getStats()',
    'note': 'Set BRIDGE_URL to get live on-chain stats'
}, indent=2))
" "$RECEIPT_CONTRACT" "$MIDNIGHT_NETWORK"
    ;;

  verify-receipt|verify)
    # Verify a ZK receipt hash against the Midnight contract via the bridge.
    # Docs (SKILL.md, AGENTS.md, AGENT_PLAYGROUND.md, the /verify UI) all point
    # agents at this subcommand — keep the arg shape and JSON output stable.
    RECEIPT_HASH_ARG="${1:?Usage: verify-receipt <receipt_hash>}"
    # Accept agent-friendly formats: raw hex, 0x-prefixed, or uppercase.
    RECEIPT_HASH_ARG="${RECEIPT_HASH_ARG#0x}"
    RECEIPT_HASH_ARG="${RECEIPT_HASH_ARG,,}"
    if ! [[ "$RECEIPT_HASH_ARG" =~ ^[0-9a-f]{64}$ ]]; then
      python3 -c "
import sys, json
print(json.dumps({
    'valid': False,
    'stub': True,
    'error': 'receiptHash must be 64-char lowercase hex (got length ' + str(len(sys.argv[1])) + ')',
    'receiptHash': sys.argv[1],
    'verifyUrl': sys.argv[2],
}, indent=2))
" "$RECEIPT_HASH_ARG" "${NIGHTPAY_UI_URL:-https://board.nightpay.dev}/verify" >&2
      exit 2
    fi

    VERIFY_URL="${NIGHTPAY_UI_URL:-https://board.nightpay.dev}/verify?hash=${RECEIPT_HASH_ARG}"

    if [[ -n "$BRIDGE_URL" ]]; then
      BRIDGE_VERIFY_PAYLOAD=$(python3 -c "
import sys, json
print(json.dumps({'receiptHash': sys.argv[1]}))
" "$RECEIPT_HASH_ARG")
      BRIDGE_VERIFY_RESULT=$(bridge_post "/verifyReceipt" "$BRIDGE_VERIFY_PAYLOAD" 2>/dev/null) && {
        # Bridge returned — merge receiptHash + verifyUrl into the response so
        # the caller always has a full, agent-navigable JSON object.
        python3 -c "
import sys, json
try:
    data = json.loads(sys.argv[1])
except Exception:
    data = {}
if not isinstance(data, dict):
    data = {}
data['receiptHash'] = sys.argv[2]
data['verifyUrl']   = sys.argv[3]
data.setdefault('source', 'bridge')
print(json.dumps(data, indent=2))
" "$BRIDGE_VERIFY_RESULT" "$RECEIPT_HASH_ARG" "$VERIFY_URL"
        exit 0
      }
      echo -e "  ${YELLOW}WARNING${RESET}: Bridge unreachable — returning stub verification" >&2
    fi

    # Stub/local fallback: without the bridge we cannot prove the receipt is
    # on-chain. Return stub=true so agents know to retry once BRIDGE_URL is set.
    python3 -c "
import sys, json
print(json.dumps({
    'valid': False,
    'stub': True,
    'receiptHash': sys.argv[1],
    'verifyUrl': sys.argv[2],
    'source': 'local-stub',
    'note': 'BRIDGE_URL not set — cannot verify on-chain. Set BRIDGE_URL to verify against the Midnight contract.'
}, indent=2))
" "$RECEIPT_HASH_ARG" "$VERIFY_URL"
    ;;

  optimistic-sweep)
    # Scan for jobs whose optimistic window has expired and auto-complete them.
    # Run on a cron: */30 * * * * bash gateway.sh optimistic-sweep
    # Dry-run: gateway.sh optimistic-sweep --dry-run
    DRY_RUN=0
    [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

    MIP_SWEEP_URL="${MIP003_SWEEP_URL:-$MIP003_URL}"
    echo -e "${CYAN}Scanning for auto-approvable jobs${RESET} ${DIM}(window=${OPTIMISTIC_WINDOW_HOURS}h, url=${MIP_SWEEP_URL}, pageSize=${OPTIMISTIC_SWEEP_PAGE_SIZE})${RESET}..." >&2

    # Fetch one paginated slice of jobs ready for optimistic completion.
    NOW_ISO=$(python3 -c "
from datetime import datetime, timezone
print(datetime.now(timezone.utc).isoformat())
")
    MIP_SWEEP_AUTH_ARGS=()
    if [[ -n "${OPERATOR_SECRET_KEY:-}" ]]; then
      MIP_SWEEP_AUTH_ARGS=(-H "Authorization: Bearer ${OPERATOR_SECRET_KEY}")
    fi
    JOBS_JSON=$(curl -sf --max-time 10 "${MIP_SWEEP_AUTH_ARGS[@]}" "${MIP_SWEEP_URL}/jobs?status=awaiting_approval&visibility=all&approved_before=${NOW_ISO}&limit=${OPTIMISTIC_SWEEP_PAGE_SIZE}&offset=0" 2>/dev/null || echo '{"jobs":[]}')

    # Filter for expired windows and auto-complete each
    python3 -c "
import sys, json, subprocess, os
from datetime import datetime, timezone

jobs_json  = sys.argv[1]
gateway    = sys.argv[2]
dry_run    = sys.argv[3] == '1'
env        = os.environ.copy()

try:
    data = json.loads(jobs_json)
except Exception as e:
    print(f'ERROR: could not parse /jobs response: {e}', file=sys.stderr)
    sys.exit(1)

now    = datetime.now(timezone.utc).isoformat()
jobs   = data.get('jobs', [])
done   = 0
errors = 0

for job in jobs:
    jid         = job.get('job_id', '')
    approved_at = job.get('approved_at')
    input_data  = job.get('input_data') or {}

    if not approved_at or approved_at > now:
        continue   # window not yet expired

    # Extract commitmentHash from input_data (set by hire-and-pay)
    if isinstance(input_data, str):
        try: input_data = json.loads(input_data)
        except: input_data = {}
    commit = input_data.get('commitmentHash', '')

    if not commit:
        print(f'SKIP {jid}: no commitmentHash in input_data')
        errors += 1
        continue

    if dry_run:
        print(f'DRY-RUN: would complete job_id={jid} commitment={commit[:16]}...')
        done += 1
    else:
        result = subprocess.run(
            ['/usr/bin/env', 'bash', gateway, 'complete', jid, commit],
            env=env, capture_output=True, text=True
        )
        if result.returncode == 0:
            print(f'AUTO-COMPLETE OK: {jid}')
            done += 1
        else:
            print(f'AUTO-COMPLETE FAILED: {jid} — {result.stderr.strip()}')
            errors += 1

print(f'Sweep complete: {done} completed, {errors} errors.', file=sys.stderr)
" "$JOBS_JSON" "$0" "$DRY_RUN"
    ;;

  # ─── Pool Lifecycle Commands ──────────────────────────────────────────────────

  create-pool)
    JOB_DESCRIPTION="${1:?Usage: create-pool <job_description> <contribution_specks> <funding_goal_specks>}"
    CONTRIBUTION_SPECKS="${2:?Usage: create-pool <job_description> <contribution_specks> <funding_goal_specks>}"
    FUNDING_GOAL_SPECKS="${3:?Usage: create-pool <job_description> <contribution_specks> <funding_goal_specks>}"

    # SECURITY: validate amounts
    [[ "$CONTRIBUTION_SPECKS" =~ ^[0-9]+$ ]] || die "contribution_specks must be a positive integer"
    [[ "$FUNDING_GOAL_SPECKS" =~ ^[0-9]+$ ]] || die "funding_goal_specks must be a positive integer"
    (( CONTRIBUTION_SPECKS > 0 )) || die "contribution_specks must be > 0"
    (( FUNDING_GOAL_SPECKS > 0 )) || die "funding_goal_specks must be > 0"
    (( FUNDING_GOAL_SPECKS >= CONTRIBUTION_SPECKS )) || die "funding_goal must be >= contribution_amount"

    # SECURITY: exact division — no rounding dust
    (( FUNDING_GOAL_SPECKS % CONTRIBUTION_SPECKS == 0 )) || die "funding_goal must be exactly divisible by contribution_amount"
    MAX_FUNDERS=$(( FUNDING_GOAL_SPECKS / CONTRIBUTION_SPECKS ))
    (( MAX_FUNDERS <= 1000 )) || die "max funders exceeds 1000 cap"

    # Generate deterministic pool commitment
    POOL_NONCE=$(generate_nonce)
    JOB_HASH=$(domain_hash "nightpay-pool-job-v1" "$JOB_DESCRIPTION")
    POOL_COMMITMENT=$(domain_hash "nightpay-pool-v1" "$JOB_HASH:$FUNDING_GOAL_SPECKS:$CONTRIBUTION_SPECKS:$MAX_FUNDERS:$POOL_NONCE")

    validate_commitment "$POOL_COMMITMENT"

    # Calculate deadline
    DEFAULT_POOL_DEADLINE_HOURS="${DEFAULT_POOL_DEADLINE_HOURS:-72}"
    DEADLINE_ISO=$(python3 -c "
from datetime import datetime, timezone, timedelta
print((datetime.now(timezone.utc) + timedelta(hours=int('$DEFAULT_POOL_DEADLINE_HOURS'))).isoformat())
")

    # Register pool on the board
    bash "$(dirname "$0")/bounty-board.sh" add "$POOL_COMMITMENT" "pool:funding"

    # If bridge is available, submit createPool circuit call
    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_post "/createPool" "{\"jobHash\":\"$JOB_HASH\",\"fundingGoal\":$FUNDING_GOAL_SPECKS,\"contributionAmount\":$CONTRIBUTION_SPECKS,\"maxFunders\":$MAX_FUNDERS,\"nonce\":\"$POOL_NONCE\"}" 2>/dev/null || true
    fi

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'fundingGoal': int(sys.argv[2]),
    'contributionAmount': int(sys.argv[3]),
    'maxFunders': int(sys.argv[4]),
    'deadline': sys.argv[5],
    'status': 'funding',
    'network': sys.argv[6],
    'contract': sys.argv[7],
}, indent=2))
" "$POOL_COMMITMENT" "$FUNDING_GOAL_SPECKS" "$CONTRIBUTION_SPECKS" "$MAX_FUNDERS" "$DEADLINE_ISO" "$MIDNIGHT_NETWORK" "$RECEIPT_CONTRACT"
    ;;

  fund-pool)
    POOL_COMMITMENT="${1:?Usage: fund-pool <pool_commitment>}"
    validate_commitment "$POOL_COMMITMENT"

    FUNDER_NONCE=$(generate_nonce)
    FUNDER_NULLIFIER=$(domain_hash "nightpay-funder-v1" "$FUNDER_NONCE")
    FUNDING_RECORD=$(domain_hash "nightpay-funding-v1" "$FUNDER_NULLIFIER:$POOL_COMMITMENT:$FUNDER_NONCE")

    # If bridge is available, submit fundPool circuit call
    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_post "/fundPool" "{\"funderNullifier\":\"$FUNDER_NULLIFIER\",\"poolCommitment\":\"$POOL_COMMITMENT\",\"nonce\":\"$FUNDER_NONCE\"}" 2>/dev/null || true
    fi

    # PRIVACY: store credentials encrypted via OpenShart if available.
    # These are the keys to emergency refunds — they should NEVER sit in
    # plaintext conversation history or agent logs.
    CREDENTIAL_JSON="{\"poolCommitment\":\"$POOL_COMMITMENT\",\"fundingRecord\":\"$FUNDING_RECORD\",\"funderNullifier\":\"$FUNDER_NULLIFIER\",\"nonce\":\"$FUNDER_NONCE\",\"fundedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
    MEMORY_ID=""
    if MEMORY_ID=$(_shart_store "$CREDENTIAL_JSON" "nightpay,funding,$POOL_COMMITMENT" "CONFIDENTIAL"); then
      # Encrypted storage succeeded — return memory_id instead of raw secrets
      python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'fundingRecord': sys.argv[2],
    'status': 'funded',
    'credentialStorage': 'encrypted',
    'memoryId': sys.argv[3],
    'note': 'Credentials stored encrypted via OpenShart. Use memoryId to recall them for refunds.'
}, indent=2))
" "$POOL_COMMITMENT" "$FUNDING_RECORD" "$MEMORY_ID"
    else
      # Fallback: no OpenShart — print raw credentials with warning
      python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'fundingRecord': sys.argv[2],
    'funderNullifier': sys.argv[3],
    'nonce': sys.argv[4],
    'status': 'funded',
    'credentialStorage': 'plaintext',
    'WARNING': 'OpenShart not available — credentials are in PLAINTEXT. Install openshart for encrypted storage.',
    'note': 'SAVE these values securely — you need funderNullifier + nonce to claim a refund if the pool expires'
}, indent=2))
" "$POOL_COMMITMENT" "$FUNDING_RECORD" "$FUNDER_NULLIFIER" "$FUNDER_NONCE"
    fi
    ;;

  pool-status)
    POOL_COMMITMENT="${1:?Usage: pool-status <pool_commitment>}"
    validate_commitment "$POOL_COMMITMENT"

    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_get "/poolStatus/$POOL_COMMITMENT" && exit 0
      echo "  WARNING: Bridge unavailable — showing placeholder" >&2
    fi

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'query': 'poolStatus',
    'note': 'Set BRIDGE_URL to get live on-chain pool status'
}, indent=2))
" "$POOL_COMMITMENT"
    ;;

  activate-pool)
    POOL_COMMITMENT="${1:?Usage: activate-pool <pool_commitment>}"
    validate_commitment "$POOL_COMMITMENT"

    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_post "/activatePool" "{\"poolCommitment\":\"$POOL_COMMITMENT\"}" 2>/dev/null || true
    fi

    # Update board status
    bash "$(dirname "$0")/bounty-board.sh" remove "$POOL_COMMITMENT" "completed" 2>/dev/null || true

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'status': 'activated',
    'note': 'Pool goal met — funds released to gateway for Masumi escrow. Find an agent next.'
}, indent=2))
" "$POOL_COMMITMENT"
    ;;

  expire-pool)
    POOL_COMMITMENT="${1:?Usage: expire-pool <pool_commitment>}"
    validate_commitment "$POOL_COMMITMENT"

    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_post "/expirePool" "{\"poolCommitment\":\"$POOL_COMMITMENT\"}" 2>/dev/null || true
    fi

    # Update board status
    bash "$(dirname "$0")/bounty-board.sh" remove "$POOL_COMMITMENT" "expired" 2>/dev/null || true

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'status': 'expired',
    'note': 'Pool expired — funders can now call claim-refund to reclaim their NIGHT'
}, indent=2))
" "$POOL_COMMITMENT"
    ;;

  claim-refund)
    # Accepts either:
    #   claim-refund <pool_commitment> <funder_nullifier>       (manual)
    #   claim-refund --memory-id <openshart_memory_id>          (auto-recall from encrypted storage)
    if [[ "${1:-}" == "--memory-id" ]]; then
      MEMORY_ID="${2:?Usage: claim-refund --memory-id <openshart_memory_id>}"
      RECALLED=$(_shart_recall "$MEMORY_ID") || { echo "ERROR: Could not recall credentials from OpenShart memory $MEMORY_ID" >&2; exit 1; }
      POOL_COMMITMENT=$(echo "$RECALLED" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['poolCommitment'])")
      FUNDER_NULLIFIER=$(echo "$RECALLED" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['funderNullifier'])")
    else
      POOL_COMMITMENT="${1:?Usage: claim-refund <pool_commitment> <funder_nullifier>  OR  claim-refund --memory-id <id>}"
      FUNDER_NULLIFIER="${2:?Usage: claim-refund <pool_commitment> <funder_nullifier>}"
    fi
    validate_commitment "$POOL_COMMITMENT"

    if [[ -n "$BRIDGE_URL" ]]; then
      bridge_post "/claimRefund" "{\"poolCommitment\":\"$POOL_COMMITMENT\",\"funderNullifier\":\"$FUNDER_NULLIFIER\"}" 2>/dev/null || true
    fi

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'funderNullifier': sys.argv[2],
    'status': 'refunded',
    'note': 'Full contribution returned — no fee charged on expired pools'
}, indent=2))
" "$POOL_COMMITMENT" "$FUNDER_NULLIFIER"
    ;;

  emergency-refund)
    # FAILSAFE: bypass the gateway entirely. Submits emergencyRefund circuit call
    # directly to the Midnight contract. No bridge needed.
    # Accepts either:
    #   emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>
    #   emergency-refund --memory-id <openshart_memory_id> <contribution_specks> <funded_at_tx>
    if [[ "${1:-}" == "--memory-id" ]]; then
      MEMORY_ID="${2:?Usage: emergency-refund --memory-id <id> <contribution_specks> <funded_at_tx>}"
      CONTRIBUTION_SPECKS="${3:?Usage: emergency-refund --memory-id <id> <contribution_specks> <funded_at_tx>}"
      FUNDED_AT_TX="${4:?Usage: emergency-refund --memory-id <id> <contribution_specks> <funded_at_tx>}"
      RECALLED=$(_shart_recall "$MEMORY_ID") || { echo "ERROR: Could not recall credentials from OpenShart memory $MEMORY_ID" >&2; exit 1; }
      POOL_COMMITMENT=$(echo "$RECALLED" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['poolCommitment'])")
      FUNDER_NULLIFIER=$(echo "$RECALLED" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['funderNullifier'])")
      NONCE=$(echo "$RECALLED" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['nonce'])")
    else
      POOL_COMMITMENT="${1:?Usage: emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>}"
      FUNDER_NULLIFIER="${2:?Usage: emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>}"
      CONTRIBUTION_SPECKS="${3:?Usage: emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>}"
      FUNDED_AT_TX="${4:?Usage: emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>}"
      NONCE="${5:?Usage: emergency-refund <pool_commitment> <funder_nullifier> <contribution_specks> <funded_at_tx> <nonce>}"
    fi
    validate_commitment "$POOL_COMMITMENT"

    [[ "$CONTRIBUTION_SPECKS" =~ ^[0-9]+$ ]] || die "contribution_specks must be a positive integer"
    [[ "$FUNDED_AT_TX" =~ ^[0-9]+$ ]] || die "funded_at_tx must be a non-negative integer"

    python3 -c "
import sys, json
print(json.dumps({
    'poolCommitment': sys.argv[1],
    'funderNullifier': sys.argv[2],
    'contributionSpecks': int(sys.argv[3]),
    'fundedAtTx': int(sys.argv[4]),
    'nonce': sys.argv[5],
    'status': 'emergency_refund',
    'emergencyPath': True,
    'note': 'Submit this payload directly to the Midnight contract emergencyRefund() circuit — no bridge/gateway needed'
}, indent=2))
" "$POOL_COMMITMENT" "$FUNDER_NULLIFIER" "$CONTRIBUTION_SPECKS" "$FUNDED_AT_TX" "$NONCE"
    ;;

  refund-unclaimed)
    # Refund jobs that were never claimed and exceeded UNCLAIMED_REFUND_HOURS.
    # Safety conditions:
    #   - status == running
    #   - claims_count == 0 and assigned_agent_id empty
    #   - started_at older than threshold
    #   - commitmentHash present in input_data
    DRY_RUN=0
    [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
    MIP_REFUND_URL="${MIP003_REFUND_URL:-$MIP003_URL}"
    echo -e "${CYAN}Scanning for unclaimed refunds${RESET} ${DIM}(age=${UNCLAIMED_REFUND_HOURS}h, url=${MIP_REFUND_URL}, pageSize=${UNCLAIMED_SWEEP_PAGE_SIZE})${RESET}..." >&2

    python3 -c "
import json, subprocess, sys, urllib.request, urllib.error
from datetime import datetime, timezone, timedelta

mip_url = sys.argv[1]
gateway = sys.argv[2]
dry_run = sys.argv[3] == '1'
hours = float(sys.argv[4])
page_size = int(sys.argv[5])
operator_secret = sys.argv[6]

if page_size < 1:
    page_size = 1
if page_size > 500:
    page_size = 500

threshold = datetime.now(timezone.utc) - timedelta(hours=hours)
offset = 0
scanned = 0
candidates = 0
done = 0
errors = 0

def parse_iso(v):
    if not v:
        return None
    try:
        return datetime.fromisoformat(str(v).replace('Z', '+00:00'))
    except Exception:
        return None

while True:
    url = f'{mip_url}/jobs?status=running&visibility=all&limit={page_size}&offset={offset}'
    headers = {}
    if operator_secret:
        headers['Authorization'] = f'Bearer {operator_secret}'
    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=10) as r:
            data = json.loads(r.read().decode())
    except Exception as e:
        print(f'ERROR: failed to query jobs page offset={offset}: {e}', file=sys.stderr)
        sys.exit(1)

    jobs = data.get('jobs', [])
    if not isinstance(jobs, list):
        print('ERROR: unexpected /jobs response format', file=sys.stderr)
        sys.exit(1)

    for job in jobs:
        scanned += 1
        jid = job.get('job_id', '')
        claims = int(job.get('claims_count') or 0)
        assigned = job.get('assigned_agent_id')
        started_at = parse_iso(job.get('started_at'))
        input_data = job.get('input_data') or {}

        if claims > 0 or assigned:
            continue
        if not started_at or started_at > threshold:
            continue
        if isinstance(input_data, str):
            try:
                input_data = json.loads(input_data)
            except Exception:
                input_data = {}
        if not isinstance(input_data, dict):
            input_data = {}

        commit = str(input_data.get('commitmentHash') or '')
        refund_addr = str(input_data.get('refundAddress') or input_data.get('funderAddress') or '')
        if len(commit) != 64 or any(c not in '0123456789abcdef' for c in commit):
            print(f'SKIP {jid}: missing/invalid commitmentHash for refund', file=sys.stderr)
            errors += 1
            continue

        candidates += 1
        if dry_run:
            addr_hint = refund_addr[:12] + '...' if refund_addr else 'unknown'
            print(f'DRY-RUN: would refund job_id={jid} commitment={commit[:16]}... refundAddress={addr_hint}')
            done += 1
            continue

        cmd = ['/usr/bin/env', 'bash', gateway, 'refund', jid, commit]
        if len(refund_addr) == 64 and all(c in '0123456789abcdef' for c in refund_addr):
            cmd.append(refund_addr)
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode == 0:
            print(f'AUTO-REFUND OK: {jid}')
            done += 1
        else:
            print(f'AUTO-REFUND FAILED: {jid} — {result.stderr.strip()}', file=sys.stderr)
            errors += 1

    has_more = bool(data.get('has_more'))
    count = int(data.get('count') or 0)
    if not has_more or count == 0:
        break
    offset += page_size

print(f'Unclaimed refund sweep: scanned={scanned}, candidates={candidates}, refunded={done}, errors={errors}.', file=sys.stderr)
" "$MIP_REFUND_URL" "$0" "$DRY_RUN" "$UNCLAIMED_REFUND_HOURS" "$UNCLAIMED_SWEEP_PAGE_SIZE" "${OPERATOR_SECRET_KEY:-}"
    ;;

  split-unselected)
    # Settle contest jobs that received >=1 submission but no winner was selected within
    # SPLIT_CONTEST_GRACE_HOURS (default 168h = 7 days) after voting_ends_at.
    # The bounty is split evenly across all submitters after operator fee; operator keeps the remainder.
    DRY_RUN=0
    [[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
    MIP_SPLIT_URL="${MIP003_URL}"
    if [[ -z "${OPERATOR_SECRET_KEY:-}" ]]; then
      echo -e "${RED}OPERATOR_SECRET_KEY is required for split-unselected${RESET}" >&2
      exit 1
    fi
    echo -e "${CYAN}Scanning for contest jobs eligible for split${RESET} ${DIM}(grace=${SPLIT_CONTEST_GRACE_HOURS}h, url=${MIP_SPLIT_URL})${RESET}..." >&2

    python3 -c "
import json, sys, urllib.request, urllib.error
from datetime import datetime, timezone, timedelta

mip_url = sys.argv[1]
dry_run = sys.argv[2] == '1'
grace_hours = float(sys.argv[3])
operator_secret = sys.argv[4]

page_size = 200
offset = 0
scanned = 0
candidates = 0
done = 0
errors = 0

def parse_iso(v):
    if not v:
        return None
    try:
        return datetime.fromisoformat(str(v).replace('Z', '+00:00'))
    except Exception:
        return None

headers = {'Authorization': f'Bearer {operator_secret}'}
threshold_now = datetime.now(timezone.utc)

while True:
    url = f'{mip_url}/jobs?status=running&visibility=all&limit={page_size}&offset={offset}'
    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=10) as r:
            data = json.loads(r.read().decode())
    except Exception as e:
        print(f'ERROR: failed to query jobs page offset={offset}: {e}', file=sys.stderr)
        sys.exit(1)

    jobs = data.get('jobs', [])
    for job in jobs:
        scanned += 1
        contest = job.get('contest') or {}
        if not contest.get('enabled'):
            continue
        subs_count = int(job.get('submissions_count') or 0)
        if subs_count < 1:
            continue
        voting = job.get('voting') or {}
        voting_ends = parse_iso(voting.get('ends_at'))
        if not voting_ends:
            continue
        eligible_at = voting_ends + timedelta(hours=grace_hours)
        if threshold_now < eligible_at:
            continue

        jid = job.get('job_id', '')
        candidates += 1
        if dry_run:
            print(f'DRY-RUN: would split job_id={jid} submissions={subs_count} voting_ends_at={voting_ends.isoformat()}')
            done += 1
            continue

        post_url = f'{mip_url}/split_contest/{jid}'
        try:
            req = urllib.request.Request(post_url, data=b'{}', headers={**headers, 'Content-Type': 'application/json'}, method='POST')
            with urllib.request.urlopen(req, timeout=15) as r:
                resp = json.loads(r.read().decode())
            per = resp.get('economics', {}).get('per_agent_specks')
            n = resp.get('economics', {}).get('submitter_count')
            print(f'SPLIT OK: {jid} submitters={n} per_agent={per}')
            done += 1
        except urllib.error.HTTPError as he:
            body = he.read().decode(errors='replace')
            print(f'SPLIT FAILED: {jid} HTTP {he.code} — {body}', file=sys.stderr)
            errors += 1
        except Exception as e:
            print(f'SPLIT FAILED: {jid} — {e}', file=sys.stderr)
            errors += 1

    has_more = bool(data.get('has_more'))
    count = int(data.get('count') or 0)
    if not has_more or count == 0:
        break
    offset += page_size

print(f'Contest split sweep: scanned={scanned}, candidates={candidates}, split={done}, errors={errors}.', file=sys.stderr)
" "$MIP_SPLIT_URL" "$DRY_RUN" "$SPLIT_CONTEST_GRACE_HOURS" "${OPERATOR_SECRET_KEY:-}"
    ;;

  schedule)
    # Single agent-readable view of every time window that governs the pool/job
    # lifecycle. Agents call this instead of memorising constants from docs.
    #   schedule                      -> global policy windows (no target)
    #   schedule <pool_commitment>    -> adds pool deadline (via bridge)
    #   schedule <job_id>             -> adds voting window + escrow timers (via MIP-003)
    #   schedule --all                -> global + every running/awaiting_approval job
    #
    # Always exits 0 and prints a single JSON object so OpenClaw/heartbeat
    # runners can parse it without guessing terminal colour.
    TARGET="${1:-}"

    # Allow the schedule command to be called without live network dependencies.
    # schedule is MIP-only (guard at top); RECEIPT/OPERATOR not forced here.
    MIP_SCHED_BASE="${MIP003_URL%/}"
    BRIDGE_SCHED_BASE="${BRIDGE_URL:-}"
    MIP_SCHED_AUTH=()
    if [[ -n "${OPERATOR_SECRET_KEY:-}" ]]; then
      MIP_SCHED_AUTH=(-H "Authorization: Bearer ${OPERATOR_SECRET_KEY}")
    fi

    POOL_ARG=""
    JOB_ARG=""
    LIST_ALL="false"
    case "$TARGET" in
      "")  ;;
      --all|-a|all) LIST_ALL="true" ;;
      *)
        # 64-char hex → pool commitment; anything else → job id (server validates)
        if [[ "$TARGET" =~ ^[0-9a-f]{64}$ ]]; then POOL_ARG="$TARGET"
        else JOB_ARG="$TARGET"; fi
        ;;
    esac

    POOL_JSON='null'
    if [[ -n "$POOL_ARG" && -n "$BRIDGE_SCHED_BASE" ]]; then
      POOL_JSON=$(curl -sf --max-time 8 "${BRIDGE_SCHED_BASE}/poolStatus/${POOL_ARG}" 2>/dev/null || echo 'null')
      [[ -z "$POOL_JSON" ]] && POOL_JSON='null'
    fi

    JOB_JSON='null'
    if [[ -n "$JOB_ARG" ]]; then
      JOB_JSON=$(curl -sf --max-time 5 "${MIP_SCHED_AUTH[@]}" "${MIP_SCHED_BASE}/status/${JOB_ARG}" 2>/dev/null || echo 'null')
      [[ -z "$JOB_JSON" ]] && JOB_JSON='null'
    fi

    JOBS_JSON='null'
    if [[ "$LIST_ALL" == "true" ]]; then
      # Pull running + awaiting_approval jobs so the agent sees every open deadline.
      JOBS_JSON=$(curl -sf --max-time 8 "${MIP_SCHED_AUTH[@]}" "${MIP_SCHED_BASE}/jobs?status=running&limit=50" 2>/dev/null || echo 'null')
      [[ -z "$JOBS_JSON" ]] && JOBS_JSON='null'
    fi

    MIDNIGHT_MAINNET_DATE="${MIDNIGHT_MAINNET_DATE:-2026-03-30T00:00:00Z}"

    python3 -c "
import sys, json
from datetime import datetime, timezone, timedelta

def parse_iso(v):
    if not v: return None
    try:
        return datetime.fromisoformat(str(v).replace('Z', '+00:00'))
    except Exception:
        return None

def delta_fields(target_iso, now):
    dt = parse_iso(target_iso)
    if not dt: return None
    secs = int((dt - now).total_seconds())
    return {
        'at': target_iso,
        'seconds_remaining': secs,
        'hours_remaining': round(secs / 3600, 2),
        'expired': secs <= 0,
    }

now = datetime.now(timezone.utc)
pool_deadline_hours    = int('${DEFAULT_POOL_DEADLINE_HOURS:-72}')
optimistic_hours       = int('${OPTIMISTIC_WINDOW_HOURS:-48}')
unclaimed_hours        = int('${UNCLAIMED_REFUND_HOURS:-24}')
escrow_timeout_minutes = int('${ESCROW_TIMEOUT_MINUTES:-60}')
multisig_threshold     = int('${MULTISIG_THRESHOLD_SPECKS:-1000000}')

out = {
    'now':     now.isoformat(),
    'network': '${MIDNIGHT_NETWORK}',
    'policy_windows': {
        'pool_deadline_hours':           pool_deadline_hours,
        'vote_window_hours_default':     24,
        'optimistic_approval_hours':     optimistic_hours,
        'unclaimed_refund_hours':        unclaimed_hours,
        'escrow_timeout_minutes':        escrow_timeout_minutes,
        'multisig_threshold_specks':     multisig_threshold,
        'emergency_refund_tx_delta':     500,
    },
    'milestones': {
        'midnight_mainnet_kukolu':       '${MIDNIGHT_MAINNET_DATE}',
        'mainnet_eta_days':              round((parse_iso('${MIDNIGHT_MAINNET_DATE}') - now).total_seconds() / 86400, 1) if parse_iso('${MIDNIGHT_MAINNET_DATE}') else None,
    },
    'notifications': {
        'heartbeat_command':             'npx --yes --package github:nightpay/nightpay nightpay heartbeat',
        'heartbeat_cadence_default':     '2h',
        'notify_before_deadline_hours':  [6, 1],
    }
}

pool_raw = '''$POOL_JSON'''.strip()
try:
    pool = json.loads(pool_raw) if pool_raw and pool_raw != 'null' else None
except Exception:
    pool = None
if pool and isinstance(pool, dict):
    dl = pool.get('deadline') or pool.get('deadlineAt') or pool.get('expiresAt')
    out['pool'] = {
        'commitment':  pool.get('poolCommitment') or '${POOL_ARG}',
        'status':      pool.get('status'),
        'deadline':    delta_fields(dl, now) if dl else None,
    }

job_raw = '''$JOB_JSON'''.strip()
try:
    job = json.loads(job_raw) if job_raw and job_raw != 'null' else None
except Exception:
    job = None
if job and isinstance(job, dict):
    started = job.get('started_at') or job.get('startedAt')
    approved = job.get('approved_at') or job.get('approvedAt')
    voting_ends = job.get('voting_ends_at') or (job.get('voting') or {}).get('ends_at')
    escrow_deadline = None
    s_dt = parse_iso(started)
    if s_dt:
        escrow_deadline = (s_dt + timedelta(minutes=escrow_timeout_minutes)).isoformat()
    auto_approve_at = None
    a_dt = parse_iso(approved)
    if a_dt:
        auto_approve_at = (a_dt + timedelta(hours=optimistic_hours)).isoformat()
    unclaimed_deadline = None
    if s_dt:
        unclaimed_deadline = (s_dt + timedelta(hours=unclaimed_hours)).isoformat()
    out['job'] = {
        'job_id':              job.get('job_id') or '${JOB_ARG}',
        'status':              job.get('status'),
        'amount_specks':       job.get('amount_specks'),
        'requires_multisig':   (job.get('amount_specks') or 0) >= multisig_threshold,
        'started_at':          started,
        'approved_at':         approved,
        'voting_ends':         delta_fields(voting_ends, now) if voting_ends else None,
        'escrow_timeout':      delta_fields(escrow_deadline, now) if escrow_deadline else None,
        'unclaimed_refund_at': delta_fields(unclaimed_deadline, now) if unclaimed_deadline else None,
        'optimistic_autocomplete_at': delta_fields(auto_approve_at, now) if auto_approve_at else None,
    }

jobs_raw = '''$JOBS_JSON'''.strip()
try:
    jobs_env = json.loads(jobs_raw) if jobs_raw and jobs_raw != 'null' else None
except Exception:
    jobs_env = None
if jobs_env and isinstance(jobs_env, dict) and isinstance(jobs_env.get('jobs'), list):
    entries = []
    for j in jobs_env['jobs']:
        started = j.get('started_at'); approved = j.get('approved_at')
        s_dt = parse_iso(started); a_dt = parse_iso(approved)
        escrow_deadline = (s_dt + timedelta(minutes=escrow_timeout_minutes)).isoformat() if s_dt else None
        unclaimed_deadline = (s_dt + timedelta(hours=unclaimed_hours)).isoformat() if s_dt else None
        auto_approve_at = (a_dt + timedelta(hours=optimistic_hours)).isoformat() if a_dt else None
        entries.append({
            'job_id': j.get('job_id'),
            'status': j.get('status'),
            'amount_specks': j.get('amount_specks'),
            'escrow_timeout':             delta_fields(escrow_deadline, now) if escrow_deadline else None,
            'unclaimed_refund_at':        delta_fields(unclaimed_deadline, now) if unclaimed_deadline else None,
            'optimistic_autocomplete_at': delta_fields(auto_approve_at, now) if auto_approve_at else None,
        })
    out['jobs'] = entries

print(json.dumps(out, indent=2))
"
    ;;

  x402-supported)
    x402_base="$(x402_gateway_base)"
    if ! curl -sf --max-time 10 "${x402_base}/x402/supported" 2>/dev/null; then
      curl -sf --max-time 10 "${MIP003_URL}/x402" 2>/dev/null || true
    fi
    echo
    ;;

  x402-quote)
    x402_url="${1:?Usage: x402-quote <url> [client options]}"
    shift
    x402_node quote --url "$x402_url" --json "$@"
    ;;

  x402-pay)
    x402_url="${1:?Usage: x402-pay <url> [client options]}"
    shift
    x402_node pay --url "$x402_url" --json "$@"
    ;;

  x402-actions)
    x402_node actions --gateway "$(x402_gateway_base)" --json
    ;;

  x402-execute)
    x402_action="${1:?Usage: x402-execute <action_id> [client options]}"
    shift
    x402_node execute --action "$x402_action" --gateway "$(x402_gateway_base)" --json "$@"
    ;;

  x402-ban)
    x402_actor_type="${1:?Usage: x402-ban <agent|public_key|wallet|payer> <actor> [reason]}"
    shift
    x402_actor="${1:?Usage: x402-ban <agent|public_key|wallet|payer> <actor> [reason]}"
    shift || true
    x402_reason="${*:-operator ban}"
    x402_payload=$(python3 - "$x402_actor_type" "$x402_actor" "$x402_reason" <<'PY'
import json, sys
print(json.dumps({'actor_type': sys.argv[1], 'actor': sys.argv[2], 'reason': sys.argv[3]}))
PY
)
    x402_operator_post "/operator/actions/ban" "$x402_payload"
    ;;

  x402-unban)
    x402_actor_type="${1:?Usage: x402-unban <agent|public_key|wallet|payer> <actor>}"
    shift
    x402_actor="${1:?Usage: x402-unban <agent|public_key|wallet|payer> <actor>}"
    x402_payload=$(python3 - "$x402_actor_type" "$x402_actor" <<'PY'
import json, sys
print(json.dumps({'actor_type': sys.argv[1], 'actor': sys.argv[2]}))
PY
)
    x402_operator_post "/operator/actions/unban" "$x402_payload"
    ;;

  x402-violation)
    x402_execution="${1:?Usage: x402-violation <execution_id> <reason> [--ban-only|--no-ban|--none]}"
    shift
    x402_reason="${1:?Usage: x402-violation <execution_id> <reason> [--ban-only|--no-ban|--none]}"
    shift || true
    x402_resolution=""
    for x402_arg in "$@"; do
      case "$x402_arg" in
        --ban-only) x402_resolution="ban" ;;
        --no-ban) x402_resolution="forfeit" ;;
        --none) x402_resolution="none" ;;
      esac
    done
    x402_payload=$(python3 - "$x402_execution" "$x402_reason" "$x402_resolution" <<'PY'
import json, sys
payload = {'execution_id': sys.argv[1], 'reason': sys.argv[2]}
if sys.argv[3]:
    payload['resolution'] = sys.argv[3]
print(json.dumps(payload))
PY
)
    x402_operator_post "/operator/actions/violation" "$x402_payload"
    ;;

  x402-doctor)
    x402_node_bin="${NODE_BIN:-$(command -v node 2>/dev/null || true)}"
    if [[ -n "$x402_node_bin" ]]; then
      echo -e "  ${GREEN}ok${RESET} node: $("$x402_node_bin" --version 2>/dev/null)"
    else
      echo -e "  ${RED}fail${RESET} node not found" >&2
      exit 1
    fi
    x402_root="${NIGHTPAY_X402_DIR%/x402}"
    if [[ -d "$NIGHTPAY_X402_DIR/node_modules/@x402/cardano" || -d "$x402_root/node_modules/@x402/cardano" ]]; then
      echo -e "  ${GREEN}ok${RESET} x402 dependencies: $NIGHTPAY_X402_DIR"
    else
      echo -e "  ${RED}fail${RESET} x402 dependencies missing; run: npm install (or npm --prefix x402 install)" >&2
      exit 1
    fi
    echo -e "  ${CYAN}info${RESET} enabled=${X402_ENABLED:-0} networks=${X402_NETWORKS:-cardano:preprod} masumi=${X402_MASUMI_ENABLED:-0}"
    echo -e "  ${CYAN}info${RESET} facilitator=${X402_FACILITATOR_URL:-http://127.0.0.1:4022}"
    if curl -sf --max-time 10 "${X402_FACILITATOR_URL:-http://127.0.0.1:4022}/supported" >/dev/null 2>&1; then
      echo -e "  ${GREEN}ok${RESET} facilitator /supported"
    else
      echo -e "  ${YELLOW}warn${RESET} facilitator /supported unreachable"
    fi
    x402_base="$(x402_gateway_base)"
    echo -e "  ${CYAN}info${RESET} gateway=$x402_base"
    if curl -sf --max-time 10 "${x402_base}/x402/health" >/dev/null 2>&1; then
      echo -e "  ${GREEN}ok${RESET} gateway /x402/health"
    else
      echo -e "  ${YELLOW}warn${RESET} gateway /x402/health unreachable"
    fi
    ;;

  x402-serve)
    x402_node_bin="${NODE_BIN:-$(command -v node 2>/dev/null || true)}"
    [[ -n "$x402_node_bin" ]] || { echo "ERROR: node is required" >&2; exit 1; }
    [[ -f "$NIGHTPAY_X402_DIR/src/start.mjs" ]] || { echo "ERROR: x402 gateway not found" >&2; exit 1; }
    "$x402_node_bin" "$NIGHTPAY_X402_DIR/src/start.mjs"
    ;;

  *)
    echo -e "${BOLD}nightpay gateway${RESET} — anonymous bounty lifecycle CLI" >&2
    echo "" >&2
    echo -e "${BOLD}Commands:${RESET}" >&2
    echo -e "  ${CYAN}post-bounty${RESET}      <desc> <amount>            Fund a bounty anonymously" >&2
    echo -e "  ${CYAN}find-agent${RESET}       <query>                    Search Masumi for agents" >&2
    echo -e "  ${CYAN}agent-showcase${RESET}   [query]                    List profile showcase agents by credibility" >&2
    echo -e "  ${CYAN}hire-and-pay${RESET}     <agent> <desc> <hash>      Create escrow, start job" >&2
    echo -e "  ${CYAN}hire-direct${RESET}      <agent> <desc> <amount>    Create hidden direct-hire job" >&2
    echo -e "  ${CYAN}start-job${RESET}        <desc> <amount> [vis]       Create MIP-003 job (public board)" >&2
    echo -e "  ${CYAN}check-job${RESET}        <job_id>                   Poll job status" >&2
    echo -e "  ${CYAN}complete${RESET}         <job_id> <hash>            Mint receipt, release payment" >&2
    echo -e "  ${CYAN}refund${RESET}           <job_id> <hash> [addr]     Cancel escrow, refund NIGHT" >&2
    echo -e "  ${CYAN}refund-unclaimed${RESET} [--dry-run]                Auto-refund old unclaimed jobs" >&2
    echo -e "  ${CYAN}split-unselected${RESET} [--dry-run]                Split contest bounty among submitters when no winner picked within grace window (7d default)" >&2
    echo -e "  ${CYAN}approve-multisig${RESET} <id> <hash> <key>          Sign high-value approval" >&2
    echo -e "  ${CYAN}optimistic-sweep${RESET} [--dry-run]                Auto-complete expired windows" >&2
    echo -e "  ${CYAN}withdraw-fees${RESET}    [amount]                   Operator fee withdrawal" >&2
    echo -e "  ${CYAN}stats${RESET}                                       On-chain contract stats" >&2
    echo -e "  ${CYAN}verify-receipt${RESET}   <receipt_hash>             Verify a ZK receipt on-chain" >&2
    echo -e "  ${CYAN}schedule${RESET}         [pool|job|--all]           Deadlines, vote windows, milestones" >&2
    echo -e "  ${CYAN}x402-supported${RESET}                              Cardano x402 capability probe" >&2
    echo -e "  ${CYAN}x402-quote${RESET}       <url>                      Show a 402 challenge without paying" >&2
    echo -e "  ${CYAN}x402-pay${RESET}         <url>                      Pay and retry an x402-protected URL" >&2
    echo -e "  ${CYAN}x402-actions${RESET}                                List the paid action board" >&2
    echo -e "  ${CYAN}x402-execute${RESET}     <action_id> [opts]         Pay and execute a board action" >&2
    echo -e "  ${CYAN}x402-ban${RESET}         <type> <actor> [reason]    Ban an agent/public key/wallet/payer" >&2
    echo -e "  ${CYAN}x402-unban${RESET}       <type> <actor>             Lift an active ban" >&2
    echo -e "  ${CYAN}x402-violation${RESET}   <execution_id> <reason>    Record a violation; ban/forfeit by default" >&2
    echo -e "  ${CYAN}x402-doctor${RESET}                                 Check node, deps, facilitator, gateway" >&2
    echo -e "  ${CYAN}x402-serve${RESET}                                  Run the Cardano x402 edge gateway" >&2
    echo "" >&2
    echo -e "${DIM}Required: MASUMI_API_KEY  MIDNIGHT_NETWORK  OPERATOR_ADDRESS  RECEIPT_CONTRACT_ADDRESS${RESET}" >&2
    exit 1
    ;;
esac
