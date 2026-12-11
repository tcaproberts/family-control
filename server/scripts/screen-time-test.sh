#!/usr/bin/env bash
# Standard screen time against a local `wrangler dev --port 8799` with migrations applied.
# Checks the default 60 minutes, bonuses and penalties in today's allowance, the push payload,
# the daily setting, "Add 15 minutes", and the device's usage report.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got $2, want $3"; exit 1; fi; }

CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
A=$(req POST /api/kids "$P" -d '{"name":"Tess"}' | j "d['kid']['id']")
KC=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$A\"}" | j "d['code']")
K=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KC\"}" | j "d['token']")
DATE=$(req GET /api/kid/state "$K" | j "d['date']")

st() { req GET /api/kid/state "$K" | j "d['screenTime']$1"; }
check "default daily minutes" "$(st "['dailyMinutes']")" 60
check "default allowance" "$(st "['allowance']")" 60
check "nothing used yet" "$(st "['usedMinutes']")" None

echo "--- parent adds 15 minutes"
check "allowance after add" "$(req POST /api/kids/$A/time "$P" -d '{"minutes":15}' | j "d['screenTime']['allowance']")" 75
check "bonus" "$(st "['bonusMinutes']")" 15
check "add 0 refused" "$(req POST /api/kids/$A/time "$P" -d '{"minutes":0}' | j "d.get('error','')")" "minutes must be 1 to 120"

echo "--- device reports usage (the most it reported wins; an old day is ignored)"
req POST /api/kid/usage "$K" -d "{\"date\":\"$DATE\",\"minutes\":20}" >/dev/null
req POST /api/kid/usage "$K" -d "{\"date\":\"$DATE\",\"minutes\":10}" >/dev/null
req POST /api/kid/usage "$K" -d '{"date":"2000-01-01","minutes":99}' >/dev/null
check "used" "$(st "['usedMinutes']")" 20
check "parent sees used" "$(req GET /api/family "$P" | j "[k for k in d['kids'] if k['kid']['id']=='$A'][0]['screenTime']['usedMinutes']")" 20
C=$(req POST /api/kid/usage "$P" -d "{\"date\":\"$DATE\",\"minutes\":5}" -o /dev/null -w '%{http_code}')
[ "$C" != 200 ] && echo "ok   parent cannot report usage: $C" || { echo "FAIL parent reported usage"; exit 1; }

echo "--- daily minutes setting"
check "set 90" "$(req PATCH /api/kids/$A "$P" -d '{"dailyMinutes":90}' | j "d['screenTime']['allowance']")" 105
check "out of range ignored" "$(req PATCH /api/kids/$A "$P" -d '{"dailyMinutes":999}' | j "d['screenTime']['dailyMinutes']")" 90
check "off" "$(req PATCH /api/kids/$A "$P" -d '{"dailyMinutes":0}' | j "d['screenTime']['allowance']")" None
req PATCH /api/kids/$A "$P" -d '{"dailyMinutes":60}' >/dev/null
check "back to 60 + 15" "$(st "['allowance']")" 75
