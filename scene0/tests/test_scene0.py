"""Read-only acceptance-gate regressions for the actual scene0.py script.

The assertions express intended acceptance behavior: invalid/inconclusive evidence
must produce a nonzero exit. They fail on the current script, which only prints
the observations. The valid-evidence control confirms the harness itself works.
All JSON-RPC responses are deterministic local fixtures; no network is accessed.
"""

import contextlib
import io
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


PROJECT = Path(__file__).resolve().parents[2]
SCRIPT = PROJECT / "scene0" / "scene0.py"
SYSTEM = "0xfffffffffffffffffffffffffffffffffffffffe"
TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
SENDER = "0x" + "1" * 40
RECIPIENT = "0x" + "2" * 40


def run_scene0(kind, extra_args=()):
    def fake_urlopen(request, timeout=None):
        query = json.loads(request.data)
        method = query["method"]
        if method == "eth_chainId":
            result = hex(1 if kind == 'wrong_chain' else 11155111)
        elif method == "eth_blockNumber":
            result = "0x64"
        elif method == "eth_getBlockByNumber":
            block = int(query["params"][0], 16)
            transactions = [] if kind == "no_candidates" else [{
                "hash": "0x" + f"{block:064x}",
                "value": "0x64",
                "input": "0x",
                "from": SENDER,
                "to": RECIPIENT,
            }]
            result = {"transactions": transactions}
        elif method == "eth_getCode":
            result = "0x"
        elif method == "eth_getTransactionReceipt":
            if kind == 'rpc_error':
                raise OSError('https://user:secret@provider.invalid/private-key')
            logs = [] if kind == "missing_system_log" else [{
                "address": SYSTEM,
                "topics": [TOPIC, "0x" + "0" * 24 + SENDER[2:],
                           "0x" + "0" * 24 + RECIPIENT[2:]],
                "data": '0x64' if kind == 'malformed' else "0x" + f"{101 if kind == 'mismatched_amount' else 100:064x}",
            }]
            result = {"status": "0x0" if kind == 'failed' else "0x1", "logs": logs, "transactionHash": query['params'][0],
                      "blockNumber": hex(int(query['params'][0],16))}
        else:
            raise AssertionError(f"Unexpected RPC method: {method}")
        return io.StringIO(json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}))

    output = io.StringIO()
    exit_code = 0
    with patch("urllib.request.urlopen", side_effect=fake_urlopen), \
         patch("sys.argv", [str(SCRIPT), "https://user:secret@fixture.invalid/private-key", *extra_args]), \
         contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
        try:
            runpy.run_path(str(SCRIPT), run_name="__main__")
        except SystemExit as exc:
            exit_code = exc.code if isinstance(exc.code, int) else 1
    return exit_code, output.getvalue()


class Scene0AcceptanceGateTests(unittest.TestCase):
    def test_wrong_chain_reverted_receipt_and_malformed_log_fail(self):
        for kind in ('wrong_chain', 'failed', 'malformed'):
            with self.subTest(kind=kind):
                self.assertNotEqual(run_scene0(kind)[0], 0)

    def test_json_evidence_has_aliases_and_omits_endpoint_credentials(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'evidence.json'
            for kind in ('valid', 'rpc_error'):
                code, output = run_scene0(kind, ['--json-out', str(path)])
                report = json.loads(path.read_text())
                self.assertEqual(report['pass'], code == 0)
                self.assertEqual(report['providers'][0]['label'], 'rpc-1')
                for text in (output, path.read_text()):
                    self.assertNotIn('secret', text)
                    self.assertNotIn('private-key', text)

    def test_valid_receipts_control(self):
        exit_code, output = run_scene0("valid")
        self.assertEqual(output.count("match True"), 3, output)
        self.assertEqual(exit_code, 0, output)

    def test_no_candidates_must_fail_gate(self):
        exit_code, output = run_scene0("no_candidates")
        self.assertEqual(output.strip(), "head 100", "Fixture should find no candidate")
        self.assertNotEqual(exit_code, 0,
                            "No receipt was checked, but script returned success. Output:\n" + output)

    def test_missing_system_logs_must_fail_gate(self):
        exit_code, output = run_scene0("missing_system_log")
        self.assertEqual(output.count("7708-logs 0"), 3, output)
        self.assertNotEqual(exit_code, 0,
                            "All three receipts lack the required system log, but script returned success. Output:\n" + output)

    def test_mismatched_amount_must_fail_gate(self):
        exit_code, output = run_scene0("mismatched_amount")
        self.assertEqual(output.count("match False"), 3, output)
        self.assertNotEqual(exit_code, 0,
                            "All three receipts mismatch the transaction amount, but script returned success. Output:\n" + output)


if __name__ == "__main__":
    unittest.main(verbosity=2)
