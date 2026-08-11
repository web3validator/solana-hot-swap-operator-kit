#!/usr/bin/env bash
set -euo pipefail

identity="${1:-${TARGET_IDENTITY:-}}"
rpc="${SOLANA_RPC_URL:-https://api.mainnet-beta.solana.com}"

: "${identity:?missing target identity}"

python3 - "$rpc" "$identity" <<'PY'
import json
import sys
import urllib.request

rpc, identity = sys.argv[1:]
payload = json.dumps({"jsonrpc":"2.0","id":1,"method":"getVoteAccounts"}).encode()
request = urllib.request.Request(rpc, data=payload, headers={"Content-Type":"application/json"})
with urllib.request.urlopen(request, timeout=20) as response:
    body = json.load(response)
if "error" in body:
    raise SystemExit(f"BLOCKER: getVoteAccounts failed: {body['error']}")
matches = [
    item
    for bucket in ("current", "delinquent")
    for item in body["result"].get(bucket, [])
    if item.get("nodePubkey") == identity
]
if matches:
    item = matches[0]
    raise SystemExit(
        "BLOCKER: target identity is still registered as voting: "
        f"node={identity} lastVote={item.get('lastVote')} rootSlot={item.get('rootSlot')}"
    )
print(f"target_identity_not_voting={identity}")
PY
