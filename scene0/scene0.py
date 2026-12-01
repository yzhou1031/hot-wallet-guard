import json, sys, urllib.request
RPCS = sys.argv[1:]
SYS = "0xfffffffffffffffffffffffffffffffffffffffe"
TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
def rpc(url, m, p):
    req = urllib.request.Request(url, json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(), {"Content-Type":"application/json","User-Agent":"scene0-check"})
    r = json.load(urllib.request.urlopen(req, timeout=30))
    if "error" in r: raise Exception(r["error"])
    return r["result"]
u = RPCS[0]
head = int(rpc(u, "eth_blockNumber", []), 16)
found = []
for n in range(head-2, head-40, -1):
    b = rpc(u, "eth_getBlockByNumber", [hex(n), True])
    for tx in b["transactions"]:
        if int(tx["value"],16) > 0 and tx["input"] in ("0x","") and tx.get("to"):
            code = rpc(u, "eth_getCode", [tx["to"], "latest"])
            if code == "0x":
                found.append((n, tx)); break
    if len(found) >= 3: break
print("head", head)
for n, tx in found:
    print("\nblock", n, "tx", tx["hash"])
    print("  from", tx["from"], "to", tx["to"], "value wei", int(tx["value"],16))
    for url in RPCS:
        try: rc = rpc(url, "eth_getTransactionReceipt", [tx["hash"]])
        except Exception as e: print(f"  [{url}] ERROR {str(e)[:80]}"); continue
        logs = rc["logs"]
        sys_logs = [l for l in logs if l["address"].lower()==SYS and l["topics"][0]==TOPIC]
        print(f"  [{url.split('//')[1][:40]}] status {rc['status']} logs {len(logs)} 7708-logs {len(sys_logs)}")
        for l in sys_logs:
            f = "0x"+l["topics"][1][-40:]; t = "0x"+l["topics"][2][-40:]; v = int(l["data"],16)
            ok = f.lower()==tx["from"].lower() and t.lower()==tx["to"].lower() and v==int(tx["value"],16)
            print(f"    from {f} to {t} value {v} -> match {ok}")
