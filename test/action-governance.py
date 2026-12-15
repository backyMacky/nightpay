"""HTTP tests for the MIP action governance ledger (no network funds)."""
import hashlib
import json
import sqlite3
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
OPERATOR = "operator-action-test-secret"
PAYER = "addr_test1vz9d7ydn7r0m6jv8h0n7x5zq3m4y6k2w8s9p0c1d2e3f4g5h6j7k8l9m0n"
ASSET = "e675b46e4d2242c991a8932a99db3044e80515ae14b4c4ccf6b3f4c9.0014df10745553444d"


class ActionGovernanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        db_path = str(Path(cls.tmp.name) / "jobs.db")
        source = (ROOT / "skills/nightpay/scripts/mip003-server.sh").read_text(encoding="utf-8")
        code = source.split("<<'PYCODE'\n", 1)[1].split("\nPYCODE", 1)[0].split(
            "httpd = ThreadedHTTPServer", 1
        )[0]
        old_argv = sys.argv
        sys.argv = [
            "mip-server", "0", db_path, "job-action-test-secret", OPERATOR,
            "24", "1000000", "250", "86400", "compat",
            str(ROOT / "skills/nightpay/ontology"),
        ]
        cls.module = {"__file__": str(ROOT / "skills/nightpay/scripts/mip003-server.sh")}
        try:
            exec(compile(code, "mip003-server-embedded.py", "exec"), cls.module)
        finally:
            sys.argv = old_argv
        cls.server = cls.module["ThreadedHTTPServer"](("127.0.0.1", 0), cls.module["MIP003Handler"])
        cls.url = f"http://127.0.0.1:{cls.server.server_port}"
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

        now = "2026-12-15T00:00:00+00:00"
        identity_db = sqlite3.connect(db_path)
        identity_db.execute(
            '''INSERT INTO agent_identities(
                   agent_id, algorithm, chain, public_key_hex, public_key_hash,
                   wallet_address, fingerprint_hash, challenge_id,
                   verified_at, created_at, updated_at
               ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
            ("artist.01", "ed25519", "cardano", "1" * 64, "a" * 64, PAYER,
             "f" * 64, "test-challenge", now, now, now),
        )
        identity_db.commit()
        identity_db.close()
        cls.token = cls.module["make_verified_agent_token"]("artist.01", "f" * 64)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.module["conn"].close()
        try:
            cls.tmp.cleanup()
        except PermissionError:
            pass

    def request(self, method, path, body=None, auth=True):
        headers = {"Content-Type": "application/json"}
        if auth:
            headers["Authorization"] = f"Bearer {OPERATOR}"
        req = Request(
            self.url + path,
            data=json.dumps(body).encode() if body is not None else None,
            headers=headers,
            method=method,
        )
        try:
            with urlopen(req, timeout=10) as response:
                return response.status, json.load(response)
        except HTTPError as exc:
            raw = exc.read().decode("utf-8")
            exc.close()
            return exc.code, json.loads(raw) if raw else {}

    def reserve(self, execution_id, signature, nonce, agent_id="artist.01", payer=PAYER,
                auth=True, agent_token=None, tx_hash=None, ban_policy="forfeit_and_ban"):
        return self.request("POST", "/operator/actions/reserve", {
            "execution_id": execution_id,
            "action_id": "artex.generate",
            "signature_digest": signature,
            "tx_hash": tx_hash or hashlib.sha256((execution_id + signature).encode()).hexdigest(),
            "nonce": nonce,
            "agent_id": agent_id,
            "agent_token": self.token if agent_token is None else agent_token,
            "payer": payer,
            "ban_policy": ban_policy,
            "network": "cardano:preprod",
            "asset": ASSET,
            "amount": "250000",
            "terms_hash": "a" * 64,
        }, auth=auth)

    def test_01_reserve_replay_and_nonce_conflict(self):
        status, data = self.reserve(
            "11111111-1111-4111-8111-111111111111", "b" * 64, "aa#0"
        )
        self.assertEqual(status, 200)
        self.assertEqual(data["status"], "authorized")

        status, _ = self.reserve(
            "22222222-2222-4222-8222-222222222222", "b" * 64, "aa#0"
        )
        self.assertEqual(status, 409)

        status, _ = self.reserve(
            "33333333-3333-4333-8333-333333333333", "c" * 64, "aa#0"
        )
        self.assertEqual(status, 409)

    def test_02_execution_settles_and_records(self):
        execution_id = "44444444-4444-4444-8444-444444444444"
        status, _ = self.reserve(execution_id, "d" * 64, "bb#0")
        self.assertEqual(status, 200)

        status, data = self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "executed",
            "upstream_status": 200,
            "request_hash": "e" * 64,
            "response_hash": "f" * 64,
        })
        self.assertEqual(status, 200)
        self.assertEqual(data["status"], "executed")

        status, data = self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "settled",
            "tx_id": "tx_action_test_1",
        })
        self.assertEqual(status, 200)
        self.assertEqual(data["status"], "settled")
        self.assertEqual(data["tx_id"], "tx_action_test_1")

        status, _ = self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "authorized",
        })
        self.assertEqual(status, 409)

        status, data = self.request("GET", "/operator/actions/executions?action_id=artex.generate")
        self.assertEqual(status, 200)
        self.assertTrue(any(row["execution_id"] == execution_id for row in data["executions"]))

    def test_03_violation_bans_agent_and_payer_then_unban(self):
        execution_id = "55555555-5555-4555-8555-555555555555"
        status, _ = self.reserve(execution_id, "1" * 64, "cc#0")
        self.assertEqual(status, 200)
        self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "executed",
            "upstream_status": 200,
        })
        self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "settled",
            "tx_id": "tx_action_test_2",
        })

        status, data = self.request("POST", "/operator/actions/violation", {
            "execution_id": execution_id,
            "reason": "prohibited content",
            "evidence_hash": "2" * 64,
            "resolution": "ban_and_forfeit",
        })
        self.assertEqual(status, 200)
        self.assertTrue(data["forfeited"])
        self.assertEqual(data["amount_retained"], "250000")
        self.assertIn("agent", data["banned"])
        self.assertIn("payer", data["banned"])

        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "agent_id": "artist.01",
            "agent_token": self.token,
            "payer": PAYER,
        })
        self.assertEqual(status, 403)
        self.assertFalse(data["allowed"])

        status, _ = self.request("POST", "/operator/actions/unban", {
            "actor_type": "agent", "actor": "artist.01",
        })
        self.assertEqual(status, 200)

        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "agent_id": "artist.01",
            "agent_token": self.token,
        })
        self.assertEqual(status, 200)
        self.assertTrue(data["allowed"])

        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "payer": PAYER,
        })
        self.assertEqual(status, 403)

        status, _ = self.request("POST", "/operator/actions/unban", {
            "actor_type": "payer", "actor": PAYER,
        })
        self.assertEqual(status, 200)
        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "payer": PAYER,
        })
        self.assertEqual(status, 200)
        self.assertTrue(data["allowed"])

    def test_04_manual_ban_and_operator_auth(self):
        status, data = self.request("POST", "/operator/actions/ban", {
            "actor_type": "wallet",
            "actor": "addr_test1wallet",
            "reason": "manual review",
        })
        self.assertEqual(status, 200)
        self.assertTrue(data["active"])

        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "payer": "addr_test1wallet",
        })
        self.assertEqual(status, 403)

        status, data = self.request("GET", "/operator/actions/bans")
        self.assertEqual(status, 200)
        self.assertGreaterEqual(data["count"], 1)

        status, _ = self.reserve(
            "66666666-6666-4666-8666-666666666666", "3" * 64, "dd#0", auth=False
        )
        self.assertEqual(status, 401)
        for path in (
            "/operator/actions/preflight",
            "/operator/actions/execution",
            "/operator/actions/violation",
            "/operator/actions/ban",
            "/operator/actions/unban",
            "/operator/x402/reserve",
            "/operator/x402/finalize",
            "/operator/x402/release",
        ):
            status, _ = self.request("POST", path, {}, auth=False)
            self.assertEqual(status, 401, path)

    def test_05_raw_agent_id_requires_verified_token(self):
        status, data = self.request("POST", "/operator/actions/preflight", {
            "action_id": "artex.generate",
            "agent_id": "artist.01",
        })
        self.assertEqual(status, 401)
        status, _ = self.reserve(
            "88888888-8888-4888-8888-888888888888", "5" * 64, "ff#0", agent_token=""
        )
        self.assertEqual(status, 401)

    def test_06_duplicate_transaction_hash_is_rejected(self):
        tx_hash = "9" * 64
        status, _ = self.reserve(
            "99999999-9999-4999-8999-999999999999", "6" * 64, "gg#0", tx_hash=tx_hash
        )
        self.assertEqual(status, 200)
        status, _ = self.reserve(
            "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "7" * 64, "hh#0", tx_hash=tx_hash
        )
        self.assertEqual(status, 409)

    def test_07_ban_policy_controls_default_violation_resolution(self):
        execution_id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        status, _ = self.reserve(
            execution_id, "8" * 64, "ii#0", ban_policy="ban_only"
        )
        self.assertEqual(status, 200)
        self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "executed",
            "upstream_status": 200,
        })
        self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "settled",
            "tx_id": "tx_policy_test",
        })
        status, data = self.request("POST", "/operator/actions/violation", {
            "execution_id": execution_id,
            "reason": "policy test",
        })
        self.assertEqual(status, 200)
        self.assertFalse(data["forfeited"])
        self.assertEqual(data["amount_retained"], "0")
        self.assertIn("agent", data["banned"])
        self.request("POST", "/operator/actions/unban", {
            "actor_type": "agent", "actor": "artist.01",
        })
        self.request("POST", "/operator/actions/unban", {
            "actor_type": "payer", "actor": PAYER,
        })

    def test_08_failed_reservation_can_be_reused(self):
        execution_id = "77777777-7777-4777-8777-777777777777"
        status, _ = self.reserve(execution_id, "4" * 64, "ee#0")
        self.assertEqual(status, 200)
        status, _ = self.request("POST", "/operator/actions/execution", {
            "execution_id": execution_id,
            "status": "failed",
            "upstream_status": 400,
            "reason": "provider_status_400",
        })
        self.assertEqual(status, 200)
        status, data = self.reserve(execution_id, "4" * 64, "ee#0")
        self.assertEqual(status, 200)
        self.assertTrue(data.get("reused"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
