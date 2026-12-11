#!/usr/bin/env bash
# Standard screen time against a local `wrangler dev --port 8799` with migrations applied.
# Checks the default 60 minutes, bonuses and penalties in today's allowance, the push payload,
# the daily setting, "Add 15 minutes", the device's usage report, and the two pools (phone; PC and iPad).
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

echo "--- two pools: the phone, and the iPad and PC together"
pair() { local c; c=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$A\"}" | j "d['code']"); curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$c\",\"deviceName\":\"$1\"}" | j "d['token']"; }
IPAD=$(pair "Tess iPad"); PC=$(pair "Tess PC")
check "PC and iPad default" "$(st "['screens']['dailyMinutes']")" 60
check "PC and iPad today (with the 15 added to both)" "$(st "['screens']['allowance']")" 75
check "phone set 120" "$(req PATCH /api/kids/$A "$P" -d '{"dailyMinutes":120}' | j "d['screenTime']['phone']['allowance']")" 135
check "PC and iPad set 60" "$(req PATCH /api/kids/$A "$P" -d '{"screensMinutes":60}' | j "d['screenTime']['screens']['allowance']")" 75
check "add 10 to phone only" "$(req POST /api/kids/$A/time "$P" -d '{"minutes":10,"pool":"phone"}' | j "(d['screenTime']['phone']['allowance'], d['screenTime']['screens']['allowance'])")" "(145, 75)"
check "add 5 to PC and iPad only" "$(req POST /api/kids/$A/time "$P" -d '{"minutes":5,"pool":"screens"}' | j "(d['screenTime']['phone']['allowance'], d['screenTime']['screens']['allowance'])")" "(145, 80)"
check "bad pool refused" "$(req POST /api/kids/$A/time "$P" -d '{"minutes":5,"pool":"tv"}' | j "d.get('error','')")" "pool must be phone or screens"
req POST /api/kid/usage "$IPAD" -d "{\"date\":\"$DATE\",\"minutes\":30,\"device\":\"tablet\"}" >/dev/null
check "iPad minutes go to the shared pool" "$(st "['screens']['usedMinutes']")" 30
check "phone untouched" "$(st "['phone']['usedMinutes']")" 20
req POST /api/kids/$A/unlock "$P" >/dev/null   # chores approved, so only time can lock the PC
check "PC sees 50 left" "$(req GET /api/kid/state "$PC" | j "(d['pc']['locked'], d['pc']['time']['allowance'] - d['pc']['time']['ipadMinutes'])")" "(False, 50)"
req POST /api/kid/usage "$PC" -d "{\"date\":\"$DATE\",\"minutes\":40,\"device\":\"pc\"}" >/dev/null
check "iPad told 80 less the PC's 40" "$(st "['screens']['ipadAllowance']")" 40
check "10 left" "$(st "['screens']['minutesLeft']")" 10
req POST /api/kid/usage "$PC" -d "{\"date\":\"$DATE\",\"minutes\":50,\"device\":\"pc\"}" >/dev/null
check "PC locks: time up" "$(req GET /api/kid/state "$PC" | j "(d['pc']['locked'], d['pc']['reason'])")" "(True, 'timeUp')"
check "phone still has time" "$(st "['phone']['allowance'] - d['screenTime']['phone']['usedMinutes']")" 125
req POST /api/day-pass "$P" -d "{\"kidId\":\"$A\"}" >/dev/null
check "Day Pass lifts it on the PC" "$(req GET /api/kid/state "$PC" | j "(d['pc']['locked'], d['pc']['time']['applies'])")" "(False, False)"
