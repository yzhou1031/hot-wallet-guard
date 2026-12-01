"""Read-only Sepolia EIP-7708 acceptance gate. RPC credentials are never reported."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sys
import urllib.request

SYS = "0xfffffffffffffffffffffffffffffffffffffffe"
TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"


def rpc(url, method, params):
    request = urllib.request.Request(url, json.dumps({"jsonrpc": "2.0", "id": 1,
        "method": method, "params": params}).encode(),
        {"Content-Type": "application/json", "User-Agent": "scene0-check"})
    with urllib.request.urlopen(request, timeout=30) as response:
        result = json.load(response)
    if "error" in result:
        raise ValueError("RPC_ERROR")
    return result["result"]


def check_receipt(receipt, block, tx):
    if not receipt or int(receipt.get("status", "0x0"), 16) != 1:
        return False, "RECEIPT_FAILED", []
    if (receipt.get("transactionHash", "").lower() != tx["hash"].lower()
            or int(receipt.get("blockNumber", "0x0"), 16) != block):
        return False, "RECEIPT_MISMATCH", []
    logs = receipt.get("logs", [])
    system = [log for log in logs if log.get("address", "").lower() == SYS
              and log.get("topics", [None])[0] == TOPIC]
    if len(logs) != 1 or len(system) != 1:
        return False, "LOG_COUNT", system
    log = system[0]
    topics = log["topics"]
    if (len(topics) != 3 or any(len(t) != 66 for t in topics)
            or any(t[2:26] != "0" * 24 for t in topics[1:])
            or len(log.get("data", "")) != 66 or log.get("removed", False)):
        return False, "LOG_FORMAT", system
    matches = (topics[1][-40:].lower() == tx["from"][2:].lower()
               and topics[2][-40:].lower() == tx["to"][2:].lower()
               and int(log["data"], 16) == int(tx["value"], 16))
    return matches, "OK" if matches else "TRANSFER_MISMATCH", system


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rpcs", nargs="+")
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--lookback", type=int, default=40)
    parser.add_argument("--json-out", type=Path)
    args = parser.parse_args(argv)
    if args.samples < 1 or args.lookback < args.samples:
        parser.error("require samples >= 1 and lookback >= samples")
    report = {"schema": 1, "created_utc": datetime.now(timezone.utc).isoformat(),
              "chain_id": 11155111, "samples_required": args.samples, "lookback": args.lookback,
              "confirmation_depth": 2, "head": None, "providers": [], "checks": [], "pass": False}
    try:
        for index, url in enumerate(args.rpcs, 1):
            chain = int(rpc(url, "eth_chainId", []), 16)
            report["providers"].append({"label": f"rpc-{index}", "chain_id": chain})
            if chain != 11155111:
                raise ValueError("WRONG_CHAIN")
        head = int(rpc(args.rpcs[0], "eth_blockNumber", []), 16)
        report["head"] = head
        print("head", head)
        found = []
        seen = set()
        for number in range(head - 2, max(-1, head - args.lookback), -1):
            block = rpc(args.rpcs[0], "eth_getBlockByNumber", [hex(number), True])
            for tx in block["transactions"]:
                if (tx["hash"] not in seen and int(tx["value"], 16) > 0
                        and tx["input"] in ("0x", "") and tx.get("to")
                        and rpc(args.rpcs[0], "eth_getCode", [tx["to"], hex(number)]) == "0x"):
                    found.append((number, tx))
                    seen.add(tx["hash"])
                    break
            if len(found) >= args.samples:
                break
        valid = len(found) == args.samples
        report["samples_found"] = len(found)
        for number, tx in found:
            print("\nblock", number, "tx", tx["hash"])
            print("  from", tx["from"], "to", tx["to"], "value wei", int(tx["value"], 16))
            for index, url in enumerate(args.rpcs, 1):
                check = {"rpc": f"rpc-{index}", "block": number, "tx": tx["hash"],
                         "from": tx["from"], "to": tx["to"], "value_wei": int(tx["value"], 16)}
                try:
                    receipt = rpc(url, "eth_getTransactionReceipt", [tx["hash"]])
                    ok, reason, logs = check_receipt(receipt, number, tx)
                    check.update({"pass": ok, "reason": reason, "status": receipt.get("status") if receipt else None,
                                  "log_count": len(receipt.get("logs", [])) if receipt else 0,
                                  "system_logs": [{k: log[k] for k in ('address', 'topics', 'data')}
                                                  for log in logs if re.fullmatch(r'0x[0-9a-fA-F]{64}', log.get('data', ''))
                                                  and all(re.fullmatch(r'0x[0-9a-fA-F]{64}', t) for t in log.get('topics', []))]})
                    print(f"  [rpc-{index}] status {check['status']} logs {check['log_count']} 7708-logs {len(logs)}")
                    if logs:
                        print(f"    match {ok}")
                except Exception:
                    check.update({"pass": False, "reason": "RPC_OR_FORMAT_ERROR"})
                    print(f"  [rpc-{index}] ERROR RPC_OR_FORMAT_ERROR")
                report["checks"].append(check)
                valid = valid and check["pass"]
        report["pass"] = valid
        if not valid:
            print("FAIL: insufficient or invalid transfer evidence", file=sys.stderr)
    except Exception:
        report["error"] = "CHAIN_OR_DISCOVERY_ERROR"
        print("FAIL: CHAIN_OR_DISCOVERY_ERROR", file=sys.stderr)
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0 if report["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
