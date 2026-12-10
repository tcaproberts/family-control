#!/usr/bin/env bash
# The PC summary (`pc` in /api/kid/state) against a local `wrangler dev --port 8799` with migrations applied.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
hm() { TZ=America/New_York date -d "$1" +%H:%M; }
pc() { req GET /api/kid/state "$K" | j "(d['pc']['locked'], d['pc']['reason'], d['pc']['message'])"; }
expect() { local got; got=$(pc); echo "$1: $got"; [[ "$got" == *"$2"* ]] || { echo "  FAIL: wanted $2"; exit 1; }; }

CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
A=$(req POST /api/kids "$P" -d '{"name":"Pc Kid"}' | j "d['kid']['id']")
# Bedtime well away from now, so it doesn't interfere.
req PATCH /api/kids/$A "$P" -d "{\"bedtimeStart\":\"$(hm '+3 hours')\",\"bedtimeEnd\":\"$(hm '+5 hours')\"}" >/dev/null
req POST /api/kids/$A/chores "$P" -d '{"title":"Feed the dog"}' >/dev/null
KC=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$A\"}" | j "d['code']")
K=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KC\",\"deviceName\":\"Test PC\"}" | j "d['token']")

expect "daily chores due" "(True, 'choresDue'"
req POST /api/kids/$A/unlock "$P" >/dev/null
expect "approved" "(False, None"
req POST /api/pause "$P" -d "{\"kidId\":\"$A\",\"minutes\":30}" >/dev/null
expect "paused" "(True, 'paused'"
req POST /api/resume "$P" -d "{\"kidId\":\"$A\"}" >/dev/null
req POST /api/pause "$P" -d "{\"kidId\":\"$A\",\"minutes\":30,\"inMinutes\":10}" >/dev/null
expect "lock in 10 (countdown, still open)" "(False, None"
req GET /api/kid/state "$K" | j "[u['reason'] for u in d['pc']['upcoming']][:2]"
req POST /api/resume "$P" -d "{\"kidId\":\"$A\"}" >/dev/null
# Bedtime now: started 30 minutes ago, ends in 1 hour.
req PATCH /api/kids/$A "$P" -d "{\"bedtimeStart\":\"$(hm '-30 min')\",\"bedtimeEnd\":\"$(hm '+60 min')\"}" >/dev/null
expect "bedtime" "(True, 'bedtime'"
req POST /api/day-pass "$P" -d "{\"kidId\":\"$A\",\"skipBedtime\":true}" >/dev/null
expect "day pass skips bedtime" "(False, None"
req POST /api/day-pass "$P" -d "{\"kidId\":\"$A\",\"skipBedtime\":false}" >/dev/null
expect "day pass keeps bedtime" "(True, 'bedtime'"
req POST /api/day-pass "$P" -d "{\"kidId\":\"$A\",\"cancel\":true}" >/dev/null
req PATCH /api/kids/$A "$P" -d "{\"bedtimeStart\":\"$(hm '+3 hours')\",\"bedtimeEnd\":\"$(hm '+5 hours')\"}" >/dev/null
# Routine gate open now (gates don't cross midnight, so just after midnight start at 00:00).
GS=$(hm '-20 min'); [[ "$GS" > "$(hm now)" ]] && GS=00:00
DT=$(req GET /api/family "$P" | j "d['routines']['dayType']")
req PUT /api/kids/$A/routines "$P" -d "{\"routines\":[{\"slot\":\"after_school\",\"dayType\":\"$DT\",\"start\":\"$GS\",\"deadline\":\"$(hm '+40 min')\"}]}" >/dev/null
req POST /api/kids/$A/chores "$P" -d '{"title":"Homework","slot":"after_school","approval":"parent"}' >/dev/null
expect "routine gate" "(True, 'routine'"
req GET /api/kid/state "$K" | j "len(d['pc']['schedule']), sorted(set(s['reason'] for s in d['pc']['schedule']))"
echo "all PC checks passed"
