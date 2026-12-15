#!/usr/bin/env bash
# x402 v2 Cardano rail: gateway -> MIP binding, and legacy in-process replay.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIP="$ROOT_DIR/skills/nightpay/scripts/mip003-server.sh"
X402_DIR="$ROOT_DIR/x402"
TMP_DIR="$(mktemp -d)"
PIDS=()
PASS=0
FAIL=0

cleanup() {
  for pid in "${PIDS[@]:-}"; do
    if command -v taskkill >/dev/null 2>&1; then
      taskkill //T //F //PID "$pid" >/dev/null 2>&1 || true
    else
      kill "$pid" 2>/dev/null || true
    fi
  done
  sleep 0.5
  rm -rf "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); echo "[PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; }
summary() { echo; echo "Summary: $PASS passed, $FAIL failed"; [[ "$FAIL" -eq 0 ]]; }

PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
if [[ -z "$PYTHON_BIN" || "$PYTHON_BIN" == *WindowsApps* ]]; then
  PYTHON_BIN="$(command -v python 2>/dev/null || true)"
fi
[[ -n "$PYTHON_BIN" ]] || { echo "python3/python required" >&2; exit 1; }

free_port() {
  "$PYTHON_BIN" - <<'PY'
import socket
s = socket.socket()
s.bind(('127.0.0.1', 0))
print(s.getsockname()[1])
s.close()
PY
}

wait_for_http() {
  local url="$1" attempts="${2:-120}"
  for _ in $(seq 1 "$attempts"); do
    curl -sf --max-time 2 "$url" >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  return 1
}

json_get() {
  "$PYTHON_BIN" -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1"
}

PAY_TO="addr_test1vz9d7ydn7r0m6jv8h0n7x5zq3m4y6k2w8s9p0c1d2e3f4g5h6j7k8l9m0n"
JOB_TOKEN_SECRET="$("$PYTHON_BIN" -c 'import secrets;print(secrets.token_hex(32))')"
OPERATOR_SECRET_KEY="$("$PYTHON_BIN" -c 'import secrets;print(secrets.token_hex(32))')"
export JOB_TOKEN_SECRET OPERATOR_SECRET_KEY

echo "== x402 dependency and unit tests =="
if [[ -d "$X402_DIR/node_modules/@x402/cardano" || -d "$ROOT_DIR/node_modules/@x402/cardano" ]]; then
  pass "x402 dependencies installed"
else
  fail "x402 dependencies missing (run: npm ci, or npm --prefix x402 install)"
  summary
  exit 1
fi
if npm --prefix "$X402_DIR" test >"$TMP_DIR/x402-unit.log" 2>&1; then
  pass "x402 unit/integration tests"
else
  fail "x402 unit/integration tests (see $TMP_DIR/x402-unit.log)"
  tail -30 "$TMP_DIR/x402-unit.log" || true
fi

echo
echo "== mock facilitator =="
FAC_PORT="$(free_port)"
cat > "$TMP_DIR/facilitator.py" <<'PY'
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2] if len(sys.argv) > 2 else ''

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def send_json(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/supported':
            self.send_json(200, {
                'kinds': [{
                    'x402Version': 2,
                    'scheme': 'exact',
                    'network': 'cardano:preprod',
                    'extra': {
                        'assetTransferMethods': ['default', 'masumi'],
                        'l1Confirmations': {'minimum': 0, 'maximum': 20},
                        'areFeesSponsored': False,
                    },
                }],
                'extensions': [],
                'signers': {},
            })
        elif self.path in ('/health', '/actuator/health'):
            self.send_json(200, {'ok': True, 'networks': ['cardano:preprod']})
        else:
            self.send_json(404, {'error': 'not_found'})

    def do_POST(self):
        if LOG:
            with open(LOG, 'a', encoding='utf-8') as fh:
                fh.write(self.path + '\n')
        length = int(self.headers.get('content-length') or 0)
        body = json.loads(self.rfile.read(length) or b'{}')
        requirements = body.get('paymentRequirements') or {}
        if self.path == '/verify':
            self.send_json(200, {'isValid': True, 'payer': 'addr_test1payer'})
        elif self.path == '/settle':
            self.send_json(200, {
                'success': True,
                'payer': 'addr_test1payer',
                'transaction': 'tx_x402_smoke',
                'network': requirements.get('network', 'cardano:preprod'),
                'extra': {'status': 'confirmed', 'confirmations': 1},
            })
        else:
            self.send_json(404, {'error': 'not_found'})

ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), Handler).serve_forever()
PY
"$PYTHON_BIN" "$TMP_DIR/facilitator.py" "$FAC_PORT" "$TMP_DIR/facilitator.calls" >"$TMP_DIR/facilitator.log" 2>&1 &
PIDS+=("$!")
if wait_for_http "http://127.0.0.1:$FAC_PORT/supported"; then
  pass "mock facilitator booted on :$FAC_PORT"
else
  fail "mock facilitator failed to boot"
  summary
  exit 1
fi

echo
echo "== action provider + catalog =="
PROVIDER_PORT="$(free_port)"
PROVIDER_LOG="$TMP_DIR/provider.jsonl"
cat > "$TMP_DIR/provider.py" <<'PY'
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_GET(self):
        body = b'{"ok":true}'
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get('content-length') or 0)
        raw = self.rfile.read(length).decode('utf-8', errors='replace')
        with open(LOG, 'a', encoding='utf-8') as fh:
            fh.write(json.dumps({
                'path': self.path,
                'authorization': self.headers.get('authorization', ''),
                'agent': self.headers.get('x-nightpay-agent-id', ''),
                'body': raw,
            }) + '\n')
        body = json.dumps({'ok': True, 'action': 'artex'}).encode()
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), Handler).serve_forever()
PY
"$PYTHON_BIN" "$TMP_DIR/provider.py" "$PROVIDER_PORT" "$PROVIDER_LOG" >"$TMP_DIR/provider.log" 2>&1 &
PIDS+=("$!")
cat > "$TMP_DIR/action-terms.md" <<'EOF'
# Test action terms

The fee is final. Violations can result in a ban and forfeiture.
EOF
ACTIONS_JSON="$("$PYTHON_BIN" - "$PROVIDER_PORT" "$TMP_DIR/action-terms.md" <<'PY'
import json, sys
port, terms = sys.argv[1], sys.argv[2]
print(json.dumps({
    'version': 1,
    'providers': {
        'artex': {
            'base_url_env': 'ARTEX_BASE_URL',
            'auth': {'type': 'bearer', 'token_env': 'ARTEX_API_KEY'},
            'timeout_ms': 10000,
        },
    },
    'actions': [{
        'id': 'artex.generate',
        'provider': 'artex',
        'title': 'ARTEX — generate artwork',
        'description': 'One paid ARTEX call.',
        'path': '/v1/generate',
        'method': 'POST',
        'price': {'amount': '250000'},
        'networks': ['cardano:preprod'],
        'terms_file': terms,
        'terms_version': 'test-1',
        'requires_agent_id': True,
        'ban_policy': 'forfeit_and_ban',
    }],
}))
PY
)"
if wait_for_http "http://127.0.0.1:$PROVIDER_PORT/health"; then
  pass "action provider stub booted on :$PROVIDER_PORT"
else
  pass "action provider stub started"
fi

echo
echo "== edge gateway -> MIP binding =="
MIP_PORT="$(free_port)"
GW_PORT="$(free_port)"
mkdir -p "$TMP_DIR/mip"
env DATA_DIR="$TMP_DIR/mip" JOB_TOKEN_SECRET="$JOB_TOKEN_SECRET" OPERATOR_SECRET_KEY="$OPERATOR_SECRET_KEY" \
  bash "$MIP" "$MIP_PORT" >"$TMP_DIR/mip.log" 2>&1 &
PIDS+=("$!")
env X402_ENABLED=1 \
  X402_NETWORKS=cardano:preprod \
  X402_PAY_TO_PREPROD="$PAY_TO" \
  X402_UPSTREAM_URL="http://127.0.0.1:$MIP_PORT" \
  X402_FACILITATOR_URL="http://127.0.0.1:$FAC_PORT" \
  X402_OPERATOR_TOKEN="$OPERATOR_SECRET_KEY" \
  X402_RECEIPTS_FILE="$TMP_DIR/receipts.jsonl" \
  X402_ACTIONS_ENABLED=1 \
  X402_ACTIONS_JSON="$ACTIONS_JSON" \
  ARTEX_BASE_URL="http://127.0.0.1:$PROVIDER_PORT" \
  ARTEX_API_KEY="artex-secret" \
  X402_PORT="$GW_PORT" \
  X402_BIND_HOST=127.0.0.1 \
  node "$X402_DIR/src/start.mjs" >"$TMP_DIR/gateway.log" 2>&1 &
PIDS+=("$!")

if wait_for_http "http://127.0.0.1:$MIP_PORT/availability" && wait_for_http "http://127.0.0.1:$GW_PORT/x402/health"; then
  pass "MIP and gateway booted"
else
  fail "MIP/gateway failed to boot"
  tail -20 "$TMP_DIR/mip.log" || true
  tail -20 "$TMP_DIR/gateway.log" || true
  summary
  exit 1
fi

AGENT_TOKEN="$("$PYTHON_BIN" - "$TMP_DIR/mip/jobs.db" "$JOB_TOKEN_SECRET" "$PAY_TO" <<'PY'
import hashlib
import hmac
import sqlite3
import sys
import time

db_path, secret = sys.argv[1], sys.argv[2]
now = '2026-12-15T00:00:00+00:00'
conn = sqlite3.connect(db_path)
conn.execute(
    '''INSERT OR REPLACE INTO agent_identities(
           agent_id, algorithm, chain, public_key_hex, public_key_hash,
           wallet_address, fingerprint_hash, challenge_id,
           verified_at, created_at, updated_at
       ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
    ('artist.01', 'ed25519', 'cardano', '1' * 64, 'a' * 64, sys.argv[3],
     'f' * 64, 'e2e-challenge', now, now, now),
)
conn.commit()
conn.close()
issued_at = int(time.time())
fingerprint_hash = 'f' * 64
msg = f'nightpay-agent-auth-v1:artist.01:{issued_at}:{fingerprint_hash}'
sig = hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest()
print(f'npaid.artist.01.{issued_at}.{sig}')
PY
)" || {
  fail "could not mint action agent token"
  summary
  exit 1
}
export AGENT_TOKEN

BASE="http://127.0.0.1:$GW_PORT"
CHALLENGE_CODE="$(curl -sS -D "$TMP_DIR/challenge.headers" -o "$TMP_DIR/challenge.json" -w '%{http_code}' \
  -X POST "$BASE/start_job" -H 'Content-Type: application/json' \
  -d '{"input_data":{"description":"x402 gate job","amount_specks":1000}}')"
if [[ "$CHALLENGE_CODE" == "402" ]] && grep -qi '^PAYMENT-REQUIRED:' "$TMP_DIR/challenge.headers"; then
  pass "unpaid /start_job returns 402 + PAYMENT-REQUIRED"
else
  fail "unpaid /start_job did not return an x402 challenge"
fi

REQUIRED_B64="$(grep -i '^PAYMENT-REQUIRED:' "$TMP_DIR/challenge.headers" | head -1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
REQ_JSON="$("$PYTHON_BIN" - "$REQUIRED_B64" <<'PY'
import base64, json, sys
print(json.dumps(json.loads(base64.b64decode(sys.argv[1]))))
PY
)"
if "$PYTHON_BIN" - "$REQ_JSON" <<'PY'
import json, sys
req = json.loads(sys.argv[1])
assert req['x402Version'] == 2, req
accept = req['accepts'][0]
assert accept['network'] == 'cardano:preprod', accept
assert accept['asset'].startswith('e675b46e4d2242c991a8932a99db3044e80515ae14b4c4ccf6b3f4c9.'), accept
assert accept['amount'] == '10000', accept
assert accept['payTo'].startswith('addr_test1'), accept
PY
then
  pass "challenge advertises x402 v2 Cardano requirements"
else
  fail "challenge requirements are not x402 v2 Cardano"
fi

ACCEPT_JSON="$("$PYTHON_BIN" - "$REQ_JSON" <<'PY'
import json, sys
print(json.dumps(json.loads(sys.argv[1])['accepts'][0]))
PY
)"
PAYLOAD_B64="$("$PYTHON_BIN" - "$ACCEPT_JSON" <<'PY'
import base64, json, sys
accept = json.loads(sys.argv[1])
payload = {
    'x402Version': 2,
    'scheme': 'exact',
    'network': accept['network'],
    'resource': {'url': 'http://127.0.0.1/start_job'},
    'accepted': accept,
    'payload': {'transaction': 'AA==', 'nonce': 'aa#0'},
}
print(base64.b64encode(json.dumps(payload).encode()).decode())
PY
)"
PAID_CODE="$(curl -sS -D "$TMP_DIR/paid.headers" -o "$TMP_DIR/paid.json" -w '%{http_code}' \
  -X POST "$BASE/start_job" -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $PAYLOAD_B64" \
  -d '{"input_data":{"description":"x402 gate job","amount_specks":1000}}')"
if [[ "$PAID_CODE" == "200" ]] && grep -qi '^PAYMENT-RESPONSE:' "$TMP_DIR/paid.headers"; then
  pass "paid request proxies to MIP and returns PAYMENT-RESPONSE"
else
  fail "paid request failed (HTTP $PAID_CODE)"
  cat "$TMP_DIR/paid.json" || true
fi

JOB_ID="$(json_get job_id < "$TMP_DIR/paid.json" 2>/dev/null || true)"
if [[ -n "$JOB_ID" ]]; then
  curl -sS "$BASE/status/$JOB_ID" -H "Authorization: Bearer $OPERATOR_SECRET_KEY" >"$TMP_DIR/status.json"
  if "$PYTHON_BIN" - "$TMP_DIR/status.json" <<'PY'
import json, sys
status = json.load(open(sys.argv[1], encoding='utf-8'))
payment = status.get('x402') or {}
assert payment.get('status') == 'settled', status
assert payment.get('tx_id') == 'tx_x402_smoke', payment
assert payment.get('terms_digest') in (None, ''), payment
PY
  then
    pass "job carries the settled x402 binding"
  else
    fail "job x402 binding is missing or unsettled"
  fi
else
  fail "paid response did not contain a job_id"
  cat "$TMP_DIR/paid.json" 2>/dev/null || true
fi

if curl -sS "$BASE/x402/config" | "$PYTHON_BIN" -c 'import json,sys; d=json.load(sys.stdin); s=json.dumps(d); assert "mnemonic" not in s.lower() and "operator_token" not in s.lower(); print("ok")' >/dev/null; then
  pass "/x402/config exposes no secrets"
else
  fail "/x402/config leaked secret fields"
fi

echo
echo "== paid action board -> provider =="
curl -sS "$BASE/actions" >"$TMP_DIR/actions.json"
TERMS_HASH="$("$PYTHON_BIN" - "$TMP_DIR/actions.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
assert data['actions'][0]['id'] == 'artex.generate', data
print(data['actions'][0]['terms']['hash'])
PY
)"
if [[ "$TERMS_HASH" =~ ^[0-9a-f]{64}$ ]]; then
  pass "GET /actions advertises the action and terms hash"
else
  fail "GET /actions is missing the action terms"
fi

UNPAID_CODE="$(curl -sS -D "$TMP_DIR/action-unpaid.headers" -o "$TMP_DIR/action-unpaid.json" -w '%{http_code}' \
  -X POST "$BASE/actions/artex.generate/execute" -H 'Content-Type: application/json' \
  -d '{"prompt":"neon city"}')"
if [[ "$UNPAID_CODE" == "402" ]] && grep -qi '^PAYMENT-REQUIRED:' "$TMP_DIR/action-unpaid.headers"; then
  pass "unpaid action returns 402"
else
  fail "unpaid action did not return 402"
fi

ACTION_REQ_B64="$(grep -i '^PAYMENT-REQUIRED:' "$TMP_DIR/action-unpaid.headers" | head -1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
ACTION_ACCEPT="$("$PYTHON_BIN" - "$ACTION_REQ_B64" <<'PY'
import base64, json, sys
req = json.loads(base64.b64decode(sys.argv[1]))
accept = req['accepts'][0]
assert accept['extra']['nightpay']['action_id'] == 'artex.generate', accept
assert accept['extra']['nightpay']['terms_hash']
print(json.dumps(accept))
PY
)"
ACTION_PAYLOAD="$("$PYTHON_BIN" - "$ACTION_ACCEPT" <<'PY'
import base64, json, sys
accept = json.loads(sys.argv[1])
payload = {
    'x402Version': 2,
    'scheme': 'exact',
    'network': accept['network'],
    'resource': {'url': 'http://127.0.0.1/actions/artex.generate/execute'},
    'accepted': accept,
    'payload': {'transaction': 'AA==', 'nonce': 'cc#0'},
}
print(base64.b64encode(json.dumps(payload).encode()).decode())
PY
)"
count_provider() { if [[ -f "$PROVIDER_LOG" ]]; then wc -l < "$PROVIDER_LOG"; else echo 0; fi; }
PROVIDER_BEFORE="$(count_provider)"
ACTION_CODE="$(curl -sS -D "$TMP_DIR/action-paid.headers" -o "$TMP_DIR/action-paid.json" -w '%{http_code}' \
  -X POST "$BASE/actions/artex.generate/execute" \
  -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $ACTION_PAYLOAD" \
  -H "X-NightPay-Terms-Accept: $TERMS_HASH" \
  -H 'X-NightPay-Agent-Id: artist.01' \
  -H "X-Agent-Token: $AGENT_TOKEN" \
  -H 'Authorization: Bearer client-should-not-reach-provider' \
  -d '{"prompt":"neon city"}')"
if [[ "$ACTION_CODE" == "200" ]] && grep -q '"ok": true' "$TMP_DIR/action-paid.json"; then
  pass "paid action returns the provider result"
else
  fail "paid action failed (HTTP $ACTION_CODE)"
  cat "$TMP_DIR/action-paid.json" || true
fi

PROVIDER_AFTER="$(count_provider)"
if [[ "$PROVIDER_AFTER" -gt "$PROVIDER_BEFORE" ]]; then
  pass "action provider was called"
else
  fail "action provider was not called"
fi
if "$PYTHON_BIN" - "$PROVIDER_LOG" <<'PY'
import json, sys
lines = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
last = lines[-1]
assert last['path'] == '/v1/generate', last
assert last['authorization'] == 'Bearer artex-secret', last
PY
then
  pass "provider received server credentials, not client auth"
else
  fail "provider credentials/agent header were wrong"
fi

curl -sS "http://127.0.0.1:$MIP_PORT/operator/actions/executions?action_id=artex.generate" \
  -H "Authorization: Bearer $OPERATOR_SECRET_KEY" >"$TMP_DIR/executions.json"
if "$PYTHON_BIN" - "$TMP_DIR/executions.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
rows = data.get('executions') or []
assert any(row.get('status') == 'settled' and row.get('tx_id') == 'tx_x402_smoke' for row in rows), data
PY
then
  pass "action execution is recorded and settled"
else
  fail "action execution is missing or unsettled"
fi

PROVIDER_BEFORE_MISSING="$PROVIDER_AFTER"
MISSING_CODE="$(curl -sS -o "$TMP_DIR/action-missing.json" -w '%{http_code}' \
  -X POST "$BASE/actions/artex.generate/execute" \
  -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $ACTION_PAYLOAD" \
  -H 'X-NightPay-Agent-Id: artist.01' \
  -H "X-Agent-Token: $AGENT_TOKEN" \
  -d '{"prompt":"neon city"}')"
PROVIDER_AFTER_MISSING="$(count_provider)"
if [[ "$MISSING_CODE" != "200" && "$PROVIDER_AFTER_MISSING" == "$PROVIDER_BEFORE_MISSING" ]]; then
  pass "missing terms acceptance blocks the provider call"
else
  fail "missing terms acceptance did not block execution"
fi

curl -sS -X POST "http://127.0.0.1:$MIP_PORT/operator/actions/ban" \
  -H "Authorization: Bearer $OPERATOR_SECRET_KEY" -H 'Content-Type: application/json' \
  -d '{"actor_type":"agent","actor":"artist.01","reason":"test ban"}' >/dev/null
BANNED_CODE="$(curl -sS -D "$TMP_DIR/action-banned.headers" -o "$TMP_DIR/action-banned.json" -w '%{http_code}' \
  -X POST "$BASE/actions/artex.generate/execute" \
  -H 'Content-Type: application/json' -H 'X-NightPay-Agent-Id: artist.01' -H "X-Agent-Token: $AGENT_TOKEN" \
  -d '{"prompt":"blocked"}')"
if [[ "$BANNED_CODE" == "403" ]] && ! grep -qi '^PAYMENT-REQUIRED:' "$TMP_DIR/action-banned.headers"; then
  pass "banned agent is rejected before a payment challenge"
else
  fail "banned agent was not rejected cleanly"
fi
curl -sS -X POST "http://127.0.0.1:$MIP_PORT/operator/actions/unban" \
  -H "Authorization: Bearer $OPERATOR_SECRET_KEY" -H 'Content-Type: application/json' \
  -d '{"actor_type":"agent","actor":"artist.01"}' >/dev/null

echo
echo "== legacy in-process x402 replay =="
LEGACY_PORT="$(free_port)"
mkdir -p "$TMP_DIR/legacy"
env DATA_DIR="$TMP_DIR/legacy" JOB_TOKEN_SECRET="$JOB_TOKEN_SECRET" OPERATOR_SECRET_KEY="$OPERATOR_SECRET_KEY" \
  X402_ENABLED=1 X402_ALLOW_UNVERIFIED=1 X402_VERIFY_MODE=none \
  X402_ACCEPT_PAY_TO="$PAY_TO" X402_ACCEPT_NETWORK=cardano:preprod \
  bash "$MIP" "$LEGACY_PORT" >"$TMP_DIR/legacy.log" 2>&1 &
PIDS+=("$!")
if wait_for_http "http://127.0.0.1:$LEGACY_PORT/availability"; then
  pass "legacy x402 server booted"
else
  fail "legacy x402 server failed to boot"
  tail -10 "$TMP_DIR/legacy.log" || true
fi

LEGACY_BASE="http://127.0.0.1:$LEGACY_PORT"
LEGACY_CODE="$(curl -sS -D "$TMP_DIR/legacy.headers" -o "$TMP_DIR/legacy.json" -w '%{http_code}' \
  -X POST "$LEGACY_BASE/start_job" -H 'Content-Type: application/json' \
  -d '{"input_data":{"description":"legacy x402","amount_specks":1000}}')"
if [[ "$LEGACY_CODE" == "402" ]]; then
  pass "legacy /start_job returns 402"
else
  fail "legacy /start_job did not return 402"
fi
LEGACY_B64="$(grep -i '^PAYMENT-REQUIRED:' "$TMP_DIR/legacy.headers" | head -1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
LEGACY_ACCEPT="$("$PYTHON_BIN" - "$LEGACY_B64" <<'PY'
import base64, json, sys
req = json.loads(base64.b64decode(sys.argv[1]))
print(json.dumps(req['accepts'][0]))
PY
)"
LEGACY_PAYLOAD="$("$PYTHON_BIN" - "$LEGACY_ACCEPT" <<'PY'
import base64, json, sys
accept = json.loads(sys.argv[1])
payload = {
    'x402Version': 2,
    'scheme': 'exact',
    'network': accept['network'],
    'resource': {'url': 'http://127.0.0.1/start_job'},
    'accepted': accept,
    'payload': {'transaction': 'AA==', 'nonce': 'aa#0'},
}
print(base64.b64encode(json.dumps(payload).encode()).decode())
PY
)"
LEGACY_PAID="$(curl -sS -o "$TMP_DIR/legacy-paid.json" -w '%{http_code}' \
  -X POST "$LEGACY_BASE/start_job" -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $LEGACY_PAYLOAD" \
  -d '{"input_data":{"description":"legacy x402","amount_specks":1000}}')"
if [[ "$LEGACY_PAID" == "200" ]]; then
  pass "legacy payment accepted"
else
  fail "legacy payment failed (HTTP $LEGACY_PAID)"
fi
LEGACY_REPLAY="$(curl -sS -o "$TMP_DIR/legacy-replay.json" -w '%{http_code}' \
  -X POST "$LEGACY_BASE/start_job" -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $LEGACY_PAYLOAD" \
  -d '{"input_data":{"description":"legacy x402","amount_specks":1000}}')"
if [[ "$LEGACY_REPLAY" == "402" ]] && grep -q 'duplicate_settlement' "$TMP_DIR/legacy-replay.json"; then
  pass "legacy replay rejected as duplicate_settlement"
else
  fail "legacy replay was not rejected"
fi

echo
echo "== legacy facilitator settlement is deferred until handler success =="
LEGACY_FAC_PORT="$(free_port)"
mkdir -p "$TMP_DIR/legacy-fac"
env DATA_DIR="$TMP_DIR/legacy-fac" JOB_TOKEN_SECRET="$JOB_TOKEN_SECRET" OPERATOR_SECRET_KEY="$OPERATOR_SECRET_KEY" \
  X402_ENABLED=1 X402_VERIFY_MODE=facilitator \
  X402_FACILITATOR_URL="http://127.0.0.1:$FAC_PORT" X402_SETTLE_ON_SUCCESS=1 \
  X402_ACCEPT_PAY_TO="$PAY_TO" X402_ACCEPT_NETWORK=cardano:preprod \
  bash "$MIP" "$LEGACY_FAC_PORT" >"$TMP_DIR/legacy-fac.log" 2>&1 &
PIDS+=("$!")
if wait_for_http "http://127.0.0.1:$LEGACY_FAC_PORT/availability"; then
  pass "legacy facilitator server booted"
else
  fail "legacy facilitator server failed to boot"
  tail -10 "$TMP_DIR/legacy-fac.log" || true
fi
FAC_BASE="http://127.0.0.1:$LEGACY_FAC_PORT"
curl -sS -D "$TMP_DIR/legacy-fac.headers" -o /dev/null \
  -X POST "$FAC_BASE/start_job" -H 'Content-Type: application/json' \
  -d '{"input_data":{"description":"deferred","amount_specks":1000}}' >/dev/null
FAC_B64="$(grep -i '^PAYMENT-REQUIRED:' "$TMP_DIR/legacy-fac.headers" | head -1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
FAC_ACCEPT="$("$PYTHON_BIN" - "$FAC_B64" <<'PY'
import base64, json, sys
req = json.loads(base64.b64decode(sys.argv[1]))
print(json.dumps(req['accepts'][0]))
PY
)"
FAC_PAYLOAD="$("$PYTHON_BIN" - "$FAC_ACCEPT" <<'PY'
import base64, json, sys
accept = json.loads(sys.argv[1])
payload = {
    'x402Version': 2,
    'scheme': 'exact',
    'network': accept['network'],
    'resource': {'url': 'http://127.0.0.1/start_job'},
    'accepted': accept,
    'payload': {'transaction': 'AA==', 'nonce': 'jj#0'},
}
print(base64.b64encode(json.dumps(payload).encode()).decode())
PY
)"
SETTLE_BEFORE="$(grep -c '^/settle$' "$TMP_DIR/facilitator.calls" 2>/dev/null || true)"
BAD_CODE="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$FAC_BASE/start_job" \
  -H 'Content-Type: application/json' -H "PAYMENT-SIGNATURE: $FAC_PAYLOAD" -d '{}')"
SETTLE_AFTER_BAD="$(grep -c '^/settle$' "$TMP_DIR/facilitator.calls" 2>/dev/null || true)"
if [[ "$BAD_CODE" == "400" && "$SETTLE_AFTER_BAD" == "$SETTLE_BEFORE" ]]; then
  pass "invalid job body is rejected without settling payment"
else
  fail "invalid legacy body settled payment (code=$BAD_CODE before=$SETTLE_BEFORE after=$SETTLE_AFTER_BAD)"
fi
GOOD_CODE="$(curl -sS -D "$TMP_DIR/legacy-fac-paid.headers" -o /dev/null -w '%{http_code}' \
  -X POST "$FAC_BASE/start_job" -H 'Content-Type: application/json' \
  -H "PAYMENT-SIGNATURE: $FAC_PAYLOAD" \
  -d '{"input_data":{"description":"deferred","amount_specks":1000}}')"
SETTLE_AFTER_GOOD="$(grep -c '^/settle$' "$TMP_DIR/facilitator.calls" 2>/dev/null || true)"
if [[ "$GOOD_CODE" == "200" && "$SETTLE_AFTER_GOOD" -gt "$SETTLE_AFTER_BAD" ]] \
  && grep -qi '^PAYMENT-RESPONSE:' "$TMP_DIR/legacy-fac-paid.headers"; then
  pass "valid legacy request settles after the handler succeeds"
else
  fail "legacy settlement after handler failed (code=$GOOD_CODE settles=$SETTLE_AFTER_GOOD)"
fi

echo
summary
