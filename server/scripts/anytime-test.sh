#!/usr/bin/env bash
# Anytime chores against a local `wrangler dev --port 8799` with migrations applied.
# Checks: a parent adds optional chores with their own minutes; they never block a daily submit;
# a kid's "I did it" waits for a parent; approving adds the minutes to both pools; once a day;
# send back lets the kid ask again; changing and removing a chore; bad input.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
code() { local m=$1 p=$2 t=$3; shift 3; curl -sS -o /dev/null -w '%{http_code}' -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got $2, want $3"; exit 1; fi; }

CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
K=$(req POST /api/kids "$P" -d '{"name":"Ada"}' | j "d['kid']['id']")
req PATCH /api/kids/$K "$P" -d '{"dailyMinutes":120,"screensMinutes":60}' >/dev/null
req POST /api/kids/$K/chores "$P" -d '{"title":"Make bed"}' >/dev/null
KC=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$K\"}" | j "d['code']")
KT=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KC\",\"deviceName\":\"Ada phone\"}" | j "d['token']")

echo "--- parent adds anytime chores"
V=$(req POST /api/kids/$K/anytime "$P" -d '{"title":"Vacuum the car","minutes":20}')
V=$(req POST /api/kids/$K/anytime "$P" -d '{"title":"Fold laundry"}')
check "chores and minutes (default 15)" "$(echo "$V" | j "[(c['title'], c['minutes'], c['today']) for c in d['anytime']['chores']]")" "[('Vacuum the car', 20, None), ('Fold laundry', 15, None)]"
check "same name twice" "$(code POST /api/kids/$K/anytime "$P" -d '{"title":"vacuum the car"}')" "409"
check "minutes out of range" "$(code POST /api/kids/$K/anytime "$P" -d '{"title":"Mow","minutes":90}')" "400"
check "kid can't add one" "$(code POST /api/kids/$K/anytime "$KT" -d '{"title":"Nap"}')" "404"

S=$(req GET /api/kid/state "$KT")
VAC=$(echo "$S" | j "d['anytime']['chores'][0]['id']"); FOLD=$(echo "$S" | j "d['anytime']['chores'][1]['id']")
BED=$(echo "$S" | j "d['chores'][0]['id']")

echo "--- they never block the daily submit"
check "submit with only the required chore" "$(req POST /api/kid/submit "$KT" -d "{\"items\":[{\"choreId\":\"$BED\"}]}" | j "d['ok']")" "True"
check "the request lists only the required chore" "$(req GET /api/kid/state "$KT" | j "[i['title'] for i in d['submission']['items']]")" "['Make bed']"

echo "--- kid does one; it waits for a parent"
S=$(req POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$VAC\"}")
check "status" "$(echo "$S" | j "d['anytime']['chores'][0]['today']['status']")" "pending"
check "no time yet" "$(echo "$S" | j "(d['screenTime']['phone']['allowance'], d['screenTime']['screens']['allowance'])")" "(120, 60)"
check "asking twice" "$(code POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$VAC\"}")" "409"
check "unknown chore" "$(code POST /api/kid/anytime "$KT" -d '{"choreId":"nope"}')" "404"
RID=$(req GET /api/family "$P" | j "[r['id'] for k in d['kids'] for r in k['anytime']['requests'] if r['status']=='pending'][0]")

echo "--- parent approves: minutes go into both pools"
V=$(req POST /api/anytime-done/$RID/decide "$P" -d '{"decision":"approve"}')
check "earned" "$(echo "$V" | j "(d['anytime']['earnedMinutes'], d['screenTime']['earnedMinutes'])")" "(20, 20)"
check "pools" "$(echo "$V" | j "(d['screenTime']['phone']['allowance'], d['screenTime']['screens']['allowance'])")" "(140, 80)"
check "decided twice" "$(code POST /api/anytime-done/$RID/decide "$P" -d '{"decision":"approve"}')" "409"
check "once a day" "$(code POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$VAC\"}")" "409"

echo "--- send back lets the kid ask again"
req POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$FOLD\"}" >/dev/null
R2=$(req GET /api/family "$P" | j "[r['id'] for k in d['kids'] for r in k['anytime']['requests'] if r['status']=='pending'][0]")
V=$(req POST /api/anytime-done/$R2/decide "$P" -d '{"decision":"send_back","note":"Socks are still in the basket"}')
check "sent back, nothing earned" "$(echo "$V" | j "(d['anytime']['chores'][1]['today']['status'], d['anytime']['chores'][1]['today']['note'], d['anytime']['earnedMinutes'])")" "('sent_back', 'Socks are still in the basket', 20)"
check "ask again" "$(req POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$FOLD\"}" | j "d['anytime']['chores'][1]['today']['status']")" "pending"
R3=$(req GET /api/family "$P" | j "[r['id'] for k in d['kids'] for r in k['anytime']['requests'] if r['status']=='pending'][0]")
check "bad decision" "$(code POST /api/anytime-done/$R3/decide "$P" -d '{"decision":"maybe"}')" "400"

echo "--- change and remove"
V=$(req PATCH /api/anytime/$FOLD "$P" -d '{"title":"Fold and put away laundry","minutes":30}')
check "changed" "$(echo "$V" | j "[(c['title'], c['minutes']) for c in d['anytime']['chores']]")" "[('Vacuum the car', 20), ('Fold and put away laundry', 30)]"
check "the waiting request keeps its minutes" "$(echo "$V" | j "[r['minutes'] for r in d['anytime']['requests'] if r['status']=='pending']")" "[15]"
check "rename onto another" "$(code PATCH /api/anytime/$FOLD "$P" -d '{"title":"Vacuum the car"}')" "409"
V=$(req DELETE /api/anytime/$VAC "$P")
check "removed" "$(echo "$V" | j "[c['title'] for c in d['anytime']['chores']]")" "['Fold and put away laundry']"
check "today's earned time stays" "$(echo "$V" | j "d['anytime']['earnedMinutes']")" "20"
check "kid can't do a removed chore" "$(code POST /api/kid/anytime "$KT" -d "{\"choreId\":\"$VAC\"}")" "404"
echo "anytime: all ok"
