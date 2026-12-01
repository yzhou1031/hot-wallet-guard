"""Rebuild deployments/<chainId>.json from the broadcast record (what was actually sent and mined).

Forge re-executes the script locally on --resume, which predicts fresh addresses. So the deployment
file must come from broadcast/Deploy.s.sol/<chainId>/run-latest.json, not from the script's own output.
Usage: python script/record.py <chainId> <predicted.json>   (role addresses are taken from predicted.json)
"""
import json, sys

chain, predicted_path = sys.argv[1], sys.argv[2]
run = json.load(open(f"broadcast/Deploy.s.sol/{chain}/run-latest.json"))
out = json.load(open(predicted_path))

names = {
    "WatchtowerRegistry": "registry", "PayoutModule": "payoutModule", "ActionTimelock": "timelock",
    "OwnerTxGuard": "ownerGuard", "PayoutModuleGuard": "moduleGuard", "DemoToken": "token",
    "Subscription": "subscription",
}
receipts = {r["transactionHash"]: r for r in run["receipts"]}
# keccak256("ProxyCreation(address,address)") in Safe v1.5.0 SafeProxyFactory
PROXY_CREATION = "0x4f51faf6c4561ff95f067657e43439f0f856d97c04d9ec9070a6199ad418e235"

safe = None
for t in run["transactions"]:
    if t["transactionType"] == "CREATE" and t.get("contractName") in names:
        out[names[t["contractName"]]] = t["contractAddress"]
    r = receipts.get(t["hash"])
    if r and safe is None:
        for log in r.get("logs", []):
            if log["address"].lower() == out["safeFactory"].lower() and log["topics"][0] == PROXY_CREATION:
                safe = "0x" + log["topics"][1][-40:]
                out["startBlock"] = int(r["blockNumber"], 16)
if safe is None:
    sys.exit("Safe ProxyCreation log not found in broadcast receipts")
out["safe"] = safe

pending = [t["hash"] for t in run["transactions"] if t["hash"] not in receipts]
out["pendingTransactions"] = pending
json.dump(out, open(f"deployments/{chain}.json", "w"), indent=2)
print(f"deployments/{chain}.json rebuilt from broadcast; safe={safe}; pending txs={len(pending)}")
