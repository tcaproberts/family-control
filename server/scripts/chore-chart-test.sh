#!/usr/bin/env bash
# Chore chart against a local `wrangler dev --port 8799` with migrations applied.
# Checks adding, changing, and removing chores for several kids at once, skipped duplicates, shared
# rotations, daily-list chores, bedtime reminders, kept rows (a chore nobody has), and bad input.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got $2, want $3"; exit 1; fi; }

CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
A=$(req POST /api/kids "$P" -d '{"name":"Ada"}' | j "d['kid']['id']")
C=$(req POST /api/kids "$P" -d '{"name":"Cal"}' | j "d['kid']['id']")
req POST /api/kids/$A/chores "$P" -d '{"title":"Old daily chore"}' >/dev/null
SH=$(req POST /api/shared-chores "$P" -d "{\"title\":\"Dishes\",\"slot\":\"evening\",\"kidIds\":[\"$A\"]}" | j "d['routines']['shared'][0]['id']")

rc() { j "sorted((k['kid']['name'], c['slot'], c['title'], c['approval'], c['carry'], len(c['dayTypes'])) for k in d['kids'] for c in k['routineChores'])"; }

echo "--- add for two kids at once, one twice (the second is skipped)"
F=$(req POST /api/chore-chart "$P" -d "{\"add\":[
 {\"kidId\":\"$A\",\"title\":\"Make your bed\",\"slot\":\"morning\"},
 {\"kidId\":\"$C\",\"title\":\"Make your bed\",\"slot\":\"morning\",\"approval\":\"photo\",\"carry\":false,\"dayTypes\":[\"school\"]},
 {\"kidId\":\"$C\",\"title\":\"make your bed \",\"slot\":\"morning\"}],
 \"rows\":[{\"title\":\"Make your bed\",\"slot\":\"morning\"},{\"title\":\"Feed the pet\",\"slot\":\"evening\"},{\"title\":\"feed the pet\",\"slot\":\"evening\"},{\"title\":\"x\",\"slot\":\"noon\"}]}")
check "routine chores" "$(echo "$F" | rc)" "[('Ada', 'morning', 'Make your bed', 'self', True, 3), ('Cal', 'morning', 'Make your bed', 'photo', False, 1)]"
check "rows kept (duplicates and bad slots dropped)" "$(echo "$F" | j "[(r['slot'], r['title']) for r in d['settings']['choreRows']]")" "[('morning', 'Make your bed'), ('evening', 'Feed the pet')]"
check "daily list untouched" "$(echo "$F" | j "[c['title'] for k in d['kids'] if k['kid']['name']=='Ada' for c in k['chores']]")" "['Old daily chore']"

echo "--- adding again is a no-op"
check "still two" "$(req POST /api/chore-chart "$P" -d "{\"add\":[{\"kidId\":\"$A\",\"title\":\"Make your bed\",\"slot\":\"morning\"}]}" | j "sum(len(k['routineChores']) for k in d['kids'])")" 2

echo "--- remove Ada's (and her daily chore), move Dishes to both kids; rows left as they were"
AB=$(req GET /api/family "$P" | j "[c['id'] for k in d['kids'] if k['kid']['name']=='Ada' for c in k['routineChores']][0]")
DAILY=$(req GET /api/family "$P" | j "[c['id'] for k in d['kids'] if k['kid']['name']=='Ada' for c in k['chores']][0]")
F=$(req POST /api/chore-chart "$P" -d "{\"remove\":[\"$AB\",\"$DAILY\",\"nope\"],\"shared\":[{\"id\":\"$SH\",\"kidIds\":[\"$A\",\"$C\",\"stranger\"]}]}")
check "after remove" "$(echo "$F" | rc)" "[('Cal', 'morning', 'Make your bed', 'photo', False, 1)]"
check "daily chore removed too" "$(echo "$F" | j "len([c for k in d['kids'] for c in k['chores']])")" 0
check "rotation" "$(echo "$F" | j "d['routines']['shared'][0]['kidIds']==['$A','$C']")" True
check "rows unchanged" "$(echo "$F" | j "len(d['settings']['choreRows'])")" 2

echo "--- refused, and nothing written"
check "empty rotation" "$(req POST /api/chore-chart "$P" -d "{\"add\":[{\"kidId\":\"$A\",\"title\":\"Sweep\",\"slot\":\"evening\"}],\"shared\":[{\"id\":\"$SH\",\"kidIds\":[]}]}" | j "d['error']")" "A shared chore needs at least one kid in its rotation."
check "unknown kid" "$(req POST /api/chore-chart "$P" -d '{"add":[{"kidId":"nobody","title":"Sweep","slot":"evening"}]}' | j "d['error']")" "Each added chore needs a kid, a title, and a routine."
check "no slot" "$(req POST /api/chore-chart "$P" -d "{\"add\":[{\"kidId\":\"$A\",\"title\":\"Sweep\"}]}" | j "d['error']")" "Each added chore needs a kid, a title, and a routine."
check "Sweep not added" "$(req GET /api/family "$P" | j "sum(len(k['routineChores']) for k in d['kids'])")" 1

echo "--- update: rename, photo off, carry on, every day"
CB=$(req GET /api/family "$P" | j "[c['id'] for k in d['kids'] if k['kid']['name']=='Cal' for c in k['routineChores']][0]")
F=$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$CB\",\"title\":\"Make the bed\",\"approval\":\"self\",\"carry\":true,\"dayTypes\":[\"school\",\"weekend\",\"holiday\"]},{\"id\":\"gone\"}]}")
check "updated" "$(echo "$F" | rc)" "[('Cal', 'morning', 'Make the bed', 'self', True, 3)]"
check "photo flag follows approval" "$(echo "$F" | j "[c['needsPhoto'] for k in d['kids'] for c in k['routineChores']]")" "[False]"
check "update with no id refused" "$(req POST /api/chore-chart "$P" -d '{"update":[{"title":"x"}]}' | j "d['error']")" "A chore change needs the chore's id."

echo "--- daily list chores (kids without routines)"
F=$(req POST /api/chore-chart "$P" -d "{\"add\":[{\"kidId\":\"$A\",\"title\":\"Read 20 minutes\",\"slot\":\"daily\",\"approval\":\"photo\"},{\"kidId\":\"$A\",\"title\":\"Read 20 minutes\",\"slot\":\"daily\"}],\"rows\":[{\"title\":\"Read 20 minutes\",\"slot\":\"daily\"}]}")
check "daily added once, with photo" "$(echo "$F" | j "[(c['title'], c['needsPhoto']) for k in d['kids'] for c in k['chores']]")" "[('Read 20 minutes', True)]"
check "daily row kept" "$(echo "$F" | j "[(r['slot'], r['title']) for r in d['settings']['choreRows']]")" "[('daily', 'Read 20 minutes')]"
DC=$(echo "$F" | j "[c['id'] for k in d['kids'] for c in k['chores']][0]")
check "daily photo off" "$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$DC\",\"approval\":\"parent\"}]}" | j "[c['needsPhoto'] for k in d['kids'] for c in k['chores']]")" "[False]"

echo "--- bedtime reminders"
F=$(req POST /api/chore-chart "$P" -d "{\"reminders\":[{\"kidId\":\"$A\",\"list\":[\"Brush teeth\",\" \",\"Charge phone\"]},{\"kidId\":\"$C\",\"list\":[]}]}")
check "reminders" "$(echo "$F" | j "[(k['kid']['name'], k['kid']['reminders']) for k in d['kids']]")" "[('Ada', ['Brush teeth', 'Charge phone']), ('Cal', [])]"
check "unknown kid reminders refused" "$(req POST /api/chore-chart "$P" -d '{"reminders":[{"kidId":"nobody","list":[]}]}' | j "d['error']")" "A reminder change needs a kid and a list."

echo "--- kid devices can't use it"
KC=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$A\"}" | j "d['code']")
K=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KC\"}" | j "d['token']")
CODEK=$(req POST /api/chore-chart "$K" -d '{"rows":[]}' -o /dev/null -w '%{http_code}')
[ "$CODEK" != 200 ] && echo "ok   kid refused: $CODEK" || { echo "FAIL kid saved the chart"; exit 1; }

echo "--- settings save from the Settings screen leaves the rows alone"
check "rows after settings PUT" "$(req PUT /api/settings "$P" -d '{"photoProof":true}' | j "len(d['choreRows'])")" 1
echo "all chore chart checks passed"
