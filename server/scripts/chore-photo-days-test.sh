#!/usr/bin/env bash
# "Done right" reference photos and weekday picks, against a local `wrangler dev --port 8799`
# with migrations applied. Checks the upload, who can see the photo, weekday filtering of the
# kid's daily list, moving a chore between routines, and shared chores' weekdays.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
code() { local p=$1 t=$2; curl -sS -o /dev/null -w '%{http_code}' "$B$p" -H "authorization: Bearer $t"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got $2, want $3"; exit 1; fi; }
JPG=$(mktemp); python3 -c "import sys; sys.stdout.buffer.write(b'\xff\xd8\xff\xe0' + bytes(2000) + b'\xff\xd9')" > "$JPG"
up() { curl -sS -X POST "$B/api/reference-photo" -H "authorization: Bearer $1" -H 'content-type: image/jpeg' --data-binary @"$JPG"; }

CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
A=$(req POST /api/kids "$P" -d '{"name":"Ada"}' | j "d['kid']['id']")
C=$(req POST /api/kids "$P" -d '{"name":"Cal"}' | j "d['kid']['id']")
pair() { local c; c=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$1\"}" | j "d['code']"); curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$c\"}" | j "d['token']"; }
KA=$(pair "$A"); KC=$(pair "$C")
DATE=$(req GET /api/family "$P" | j "d['kids'][0]['date']")
WD=$(python3 -c "import datetime; print((datetime.date.fromisoformat('$DATE').weekday() + 1) % 7)")   # 0 = Sunday
OTHER=$(( (WD + 3) % 7 ))

echo "--- reference photo upload (parents only)"
R1=$(up "$P" | j "d['key']")
case "$R1" in ref-*.jpg) echo "ok   key: $R1";; *) echo "FAIL key: $R1"; exit 1;; esac
check "kid can't upload one" "$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$B/api/reference-photo" -H "authorization: Bearer $KA" -H 'content-type: image/jpeg' --data-binary @"$JPG")" 404
check "not a JPEG" "$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$B/api/reference-photo" -H "authorization: Bearer $P" -H 'content-type: image/png' --data-binary @"$JPG")" 415

echo "--- daily chores with weekdays and a reference photo"
F=$(req POST /api/chore-chart "$P" -d "{\"add\":[
 {\"kidId\":\"$A\",\"title\":\"Trash bins\",\"slot\":\"daily\",\"weekdays\":[$WD],\"refPhoto\":\"$R1\",\"showRef\":true},
 {\"kidId\":\"$A\",\"title\":\"Mow\",\"slot\":\"daily\",\"weekdays\":[$OTHER]},
 {\"kidId\":\"$A\",\"title\":\"Feed fish\",\"slot\":\"daily\",\"weekdays\":[0,1,2,3,4,5,6],\"refPhoto\":\"not-a-ref.jpg\"}]}")
check "whole daily list for the chart" "$(echo "$F" | j "sorted((c['title'], c['weekdays'], c['refPhoto'], c['showRef']) for k in d['kids'] for c in k['dailyChores'])")" \
  "[('Feed fish', None, None, False), ('Mow', [$OTHER], None, False), ('Trash bins', [$WD], '$R1', True)]"
check "today's list" "$(echo "$F" | j "sorted(c['title'] for k in d['kids'] for c in k['chores'])")" "['Feed fish', 'Trash bins']"
check "kid's today list" "$(req GET /api/kid/state "$KA" | j "sorted((c['title'], c['refPhoto']) for c in d['chores'])")" "[('Feed fish', None), ('Trash bins', '$R1')]"

echo "--- who sees the reference photo"
check "parent" "$(code /api/photos/$R1 "$P")" 200
check "the kid, turned on" "$(code /api/photos/$R1 "$KA")" 200
check "another kid" "$(code /api/photos/$R1 "$KC")" 404
TB=$(echo "$F" | j "[c['id'] for k in d['kids'] for c in k['dailyChores'] if c['title']=='Trash bins'][0]")
F=$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$TB\",\"showRef\":false}]}")
check "the kid, turned off" "$(code /api/photos/$R1 "$KA")" 404
check "kid's copy drops it" "$(req GET /api/kid/state "$KA" | j "[c['refPhoto'] for c in d['chores'] if c['title']=='Trash bins']")" "[None]"
check "parent's copy keeps it" "$(echo "$F" | j "[c['refPhoto'] for k in d['kids'] for c in k['dailyChores'] if c['title']=='Trash bins']")" "['$R1']"

echo "--- move to a routine, change weekdays, swap the photo"
R2=$(up "$P" | j "d['key']")
F=$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$TB\",\"slot\":\"evening\",\"weekdays\":[3],\"refPhoto\":\"$R2\"}]}")
check "now an evening chore" "$(echo "$F" | j "[(c['slot'], c['weekdays'], c['refPhoto']) for k in d['kids'] for c in k['routineChores'] if c['title']=='Trash bins']")" "[('evening', [3], '$R2')]"
check "off the daily list" "$(echo "$F" | j "[c['title'] for k in d['kids'] for c in k['dailyChores'] if c['title']=='Trash bins']")" "[]"
sleep 1
check "old photo removed" "$(code /api/photos/$R1 "$P")" 404
F=$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$TB\",\"weekdays\":null,\"refPhoto\":null}]}")
check "every day, no photo" "$(echo "$F" | j "[(c['weekdays'], c['refPhoto']) for k in d['kids'] for c in k['routineChores'] if c['title']=='Trash bins']")" "[(None, None)]"
MW=$(echo "$F" | j "[c['id'] for k in d['kids'] for c in k['dailyChores'] if c['title']=='Mow'][0]")
req POST /api/chore-chart "$P" -d "{\"add\":[{\"kidId\":\"$A\",\"title\":\"Mow\",\"slot\":\"evening\"}]}" >/dev/null
check "move refused onto a chore by that name" "$(req POST /api/chore-chart "$P" -d "{\"update\":[{\"id\":\"$MW\",\"slot\":\"evening\"}]}" | j "[c['title'] for k in d['kids'] for c in k['dailyChores']]")" "['Mow', 'Feed fish']"

echo "--- shared chores take weekdays"
SH=$(req POST /api/shared-chores "$P" -d "{\"title\":\"Recycling\",\"slot\":\"evening\",\"kidIds\":[\"$A\"],\"weekdays\":[$WD]}" | j "d['routines']['shared'][0]['id']")
check "created" "$(req GET /api/family "$P" | j "d['routines']['shared'][0]['weekdays']")" "[$WD]"
check "cleared" "$(req PATCH /api/shared-chores/$SH "$P" -d '{"weekdays":null}' | j "d['routines']['shared'][0]['weekdays']")" None
check "left as is" "$(req PATCH /api/shared-chores/$SH "$P" -d '{"weekdays":[1,3]}' >/dev/null; req PATCH /api/shared-chores/$SH "$P" -d '{"title":"Recycle"}' | j "d['routines']['shared'][0]['weekdays']")" "[1, 3]"
rm -f "$JPG"
echo "all photo and weekday checks passed"
