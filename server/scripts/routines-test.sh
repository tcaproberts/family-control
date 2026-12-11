#!/usr/bin/env bash
# Scheduled routines against a local `wrangler dev --port 8799 --test-scheduled` with migrations applied.
# Sets gate times relative to now, then checks carry-forward, penalties, approval tiers, send-back, swaps, and day types.
set -euo pipefail
B=http://localhost:8799
SETUP=local-setup-token-1234567890
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
hm() { TZ=America/New_York date -d "$1" +%H:%M; }
CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
A=$(req POST /api/kids "$P" -d '{"name":"Ann"}' | j "d['kid']['id']")
Bk=$(req POST /api/kids "$P" -d '{"name":"Ben"}' | j "d['kid']['id']")
req PATCH /api/kids/$A "$P" -d "{\"bedtimeStart\":\"$(hm '+4 hours')\",\"penaltyLate\":15}" >/dev/null
DT=$(req GET /api/family "$P" | j "d['routines']['dayType']"); echo "today is $DT"
for t in school weekend holiday; do :; done
req PUT /api/kids/$A/routines "$P" -d "{\"routines\":[
 {\"slot\":\"morning\",\"dayType\":\"$DT\",\"start\":\"$(hm '-90 min')\",\"deadline\":\"$(hm '-60 min')\"},
 {\"slot\":\"after_school\",\"dayType\":\"$DT\",\"start\":\"$(hm '-30 min')\"},
 {\"slot\":\"evening\",\"dayType\":\"$DT\",\"beforeBedtime\":180}]}" | j "d['routines']"
req POST /api/kids/$A/chores "$P" -d '{"title":"Make bed","slot":"morning","approval":"self","carry":true}' >/dev/null
req POST /api/kids/$A/chores "$P" -d '{"title":"Brush teeth","slot":"morning","approval":"self","carry":false}' >/dev/null
req POST /api/kids/$A/chores "$P" -d '{"title":"Homework","slot":"after_school","approval":"parent"}' >/dev/null
req POST /api/kids/$A/chores "$P" -d '{"title":"Old daily chore"}' >/dev/null
req POST /api/shared-chores "$P" -d "{\"title\":\"Dishes\",\"slot\":\"evening\",\"approval\":\"photo\",\"kidIds\":[\"$A\",\"$Bk\"]}" >/dev/null
req POST /api/shared-chores "$P" -d "{\"title\":\"Trash\",\"slot\":\"evening\",\"approval\":\"photo\",\"kidIds\":[\"$A\",\"$Bk\"]}" | j "[(s['title'], s['today']==\"$A\" and 'Ann' or 'Ben') for s in d['routines']['shared']]"
KC=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$A\"}" | j "d['code']")
K=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KC\"}" | j "d['token']")
echo "--- before tick"
req GET /api/kid/state "$K" | j "(d['chores'], [(g['slot'], g['status'], [c['title'] for c in g['chores']]) for g in d['routine']['gates']], d['routine']['current'], len(d['routine']['plan']))"
curl -sS "$B/__scheduled?cron=*+*+*+*+*" >/dev/null; sleep 1
echo "--- after tick (morning closed)"
req GET /api/kid/state "$K" | j "([(g['slot'], g['status'], [(c['title'], c['carried']) for c in g['chores']]) for g in d['routine']['gates']], d['routine']['current'], d['routine']['locked'], d['routine']['penaltyMinutes'], [(l['title'],l['status'],l['penalty']) for l in d['routine']['log']])"
echo "--- submit after_school missing one"
req POST /api/kid/submit "$K" -d '{"slot":"after_school","items":[]}'; echo
S=$(req GET /api/kid/state "$K")
ITEMS=$(echo "$S" | j "__import__('json').dumps([{'choreId':c['id']} for g in d['routine']['gates'] if g['slot']=='after_school' for c in g['chores']])")
SUB=$(req POST /api/kid/submit "$K" -d "{\"slot\":\"after_school\",\"items\":$ITEMS}" | j "d")
echo "submit: $SUB"; SUBID=$(echo "$SUB" | python3 -c "import ast,sys; print(ast.literal_eval(sys.stdin.read())['submissionId'])")
req GET /api/kid/state "$K" | j "(d['routine']['current'], d['routine']['locked'], [(g['slot'], g['status']) for g in d['routine']['gates']])"
echo "--- parent approves"
req POST /api/submissions/$SUBID/decide "$P" -d '{"decision":"approve"}' | j "(d['routine']['locked'], d['routine']['penaltyMinutes'], [(l['title'],l['status'],l['late'],l['penalty']) for l in d['routine']['log']])"
echo "--- parent sends back after the fact"
req POST /api/submissions/$SUBID/overrule "$P" -d '{"decision":"send_back","note":"Bed is messy"}' | j "(d['routine']['locked'], d['routine']['penaltyMinutes'], [(g['slot'], g['status'], [(c['title'],c['late']) for c in g['chores']]) for g in d['routine']['gates']])"
echo "--- swap: Ben takes both evening chores today"
F=$(req GET /api/family "$P")
for sid in $(echo "$F" | j "' '.join(s['id'] for s in d['routines']['shared'])"); do req POST /api/shared-chores/$sid/swap "$P" -d "{\"kidId\":\"$Bk\"}" >/dev/null; done
req GET /api/family "$P" | j "[(s['title'], s['swapped'], s['today']==\"$Bk\") for s in d['routines']['shared']]"
echo "--- day type override to holiday (Ann has no holiday routines -> off today)"
req PUT /api/day-type "$P" -d '{"dayType":"holiday"}' | j "(d['routines']['dayType'], d['routines']['dayTypeSource'], [k['routine']['gates'] for k in d['kids'] if k['kid']['name']=='Ann'])"
req PUT /api/day-type "$P" -d '{"dayType":null}' | j "d['routines']['dayTypeSource']"
echo "--- windows the kid device locks in (next days)"
req GET /api/kid/state "$K" | j "[p['key'] for p in d['routine']['plan']][:6]"
echo "--- legacy submit still works with daily chore"
LC=$(req GET /api/kid/state "$K" | j "d['chores'][0]['id']")
req POST /api/kid/submit "$K" -d "{\"items\":[{\"choreId\":\"$LC\"}]}"; echo
echo "--- weekly pattern for offline use (plain school days and weekends; holiday override ignored)"
req PUT /api/day-type "$P" -d '{"dayType":"holiday"}' >/dev/null
req GET /api/kid/state "$K" | j "(len(d['routine']['fallback']), sorted(set(f['slot'] for f in d['routine']['fallback'])), d['routine']['fallback'][:2])"
req PUT /api/day-type "$P" -d '{"dayType":null}' >/dev/null
