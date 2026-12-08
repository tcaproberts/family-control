#!/usr/bin/env bash
# Print a one-time code to pair a parent's phone. Run on the laptop:  ./scripts/pair-parent.sh Chris
# Reads the setup token from ~/.config/family-control/setup-token (never printed).
set -euo pipefail
NAME=${1:-Parent}
TOKEN_FILE=~/.config/family-control/setup-token
[ -r "$TOKEN_FILE" ] || { echo "Missing $TOKEN_FILE"; exit 1; }
curl -sS -X POST https://family.sugarwatch.net/api/setup/parent-code \
  -H "authorization: Bearer $(cat "$TOKEN_FILE")" -H 'content-type: application/json' \
  -d "{\"name\":\"$NAME\"}" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("code") or d)'
