#!/usr/bin/env bash
# End-to-end check against a local `wrangler dev` (default http://localhost:8799).
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
j() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }

echo "1. parent pairing"
CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "['code']")
PARENT=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"${CODE,,}\"}" | j "['token']")
req GET /api/me "$PARENT"; echo

echo "2. kid + chores"
KID=$(req POST /api/kids "$PARENT" -d '{"name":"Test Kid"}' | j "['kid']['id']")
req POST /api/kids/$KID/chores "$PARENT" -d '{"title":"Make bed","needsPhoto":true}' >/dev/null
req POST /api/kids/$KID/chores "$PARENT" -d '{"title":"Read 20 minutes"}' | j "['chores']"
req PUT /api/settings "$PARENT" -d '{"photoProof":true,"aiMode":"backup","aiWaitMinutes":15}'; echo
echo "   chore list: own chores dedupe case-insensitively, hidden list kept, older apps that omit it don't clear it"
req PUT /api/settings "$PARENT" -d '{"standardChores":["Water plants","water plants"," "],"hiddenChores":["Shovel snow"]}' | python3 -c "import json,sys; d=json.load(sys.stdin); print('   own:', d['standardChores'], 'hidden:', d['hiddenChores'])"
req PUT /api/settings "$PARENT" -d '{"photoProof":true}' | python3 -c "import json,sys; d=json.load(sys.stdin); print('   own:', d['standardChores'], 'hidden:', d['hiddenChores'])"

echo "3. kid device pairing"
KCODE=$(req POST /api/pair-codes "$PARENT" -d "{\"role\":\"kid\",\"kidId\":\"$KID\"}" | j "['code']")
KIDT=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KCODE\",\"deviceName\":\"Test iPad\"}" | j "['token']")
echo "   reused code -> $(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$KCODE\"}")"
STATE=$(req GET /api/kid/state "$KIDT")
C1=$(echo "$STATE" | j "['chores'][0]['id']"); C2=$(echo "$STATE" | j "['chores'][1]['id']")

echo "4. submit without photo is refused"
req POST /api/kid/submit "$KIDT" -d "{\"items\":[{\"choreId\":\"$C1\"},{\"choreId\":\"$C2\"}]}"; echo

echo "5. photo upload + submit"
IMG=$(mktemp --suffix=.jpg); magick -size 640x480 plasma: "$IMG"
KEY=$(curl -sS -X POST $B/api/kid/photo -H "authorization: Bearer $KIDT" -H 'content-type: image/jpeg' --data-binary @"$IMG" | j "['key']")
SUB=$(req POST /api/kid/submit "$KIDT" -d "{\"items\":[{\"choreId\":\"$C1\",\"photoKey\":\"$KEY\"},{\"choreId\":\"$C2\"}]}" | j "['submissionId']")
echo "   kid sees: $(req GET /api/kid/state "$KIDT" | j "['submission']['status']")"
echo "   parent photo fetch: $(curl -sS -o /dev/null -w '%{http_code} %{content_type}' $B/api/photos/$KEY -H "authorization: Bearer $PARENT")"
echo "   kid cannot reach parent API: $(req GET /api/family "$KIDT")"

echo "6. parent sends back, then kid resubmits the SAME photo bytes (duplicate flagged), parent approves"
req POST /api/submissions/$SUB/decide "$PARENT" -d '{"decision":"send_back","note":"Pillows on the floor"}' | j "['submission']['status']"
KEY2=$(curl -sS -X POST $B/api/kid/photo -H "authorization: Bearer $KIDT" -H 'content-type: image/jpeg' --data-binary @"$IMG" | j "['key']")
SUB2=$(req POST /api/kid/submit "$KIDT" -d "{\"items\":[{\"choreId\":\"$C1\",\"photoKey\":\"$KEY2\"},{\"choreId\":\"$C2\"}]}" | j "['submissionId']")
req GET /api/kid/state "$KIDT" | j "['submission']['items'][0]"
req POST /api/submissions/$SUB2/decide "$PARENT" -d '{"decision":"approve","bonusMinutes":5}' | j "['approved']" 2>/dev/null || req GET /api/kid/state "$KIDT" | j "['approved']"
echo "   bonus: $(req GET /api/kid/state "$KIDT" | j "['bonusMinutes']")"
echo "   double-decide -> $(req POST /api/submissions/$SUB2/decide "$PARENT" -d '{"decision":"approve"}')"

echo "7. pause and resume"
req POST /api/pause "$PARENT" -d '{"minutes":30}' >/dev/null
echo "   paused: $(req GET /api/kid/state "$KIDT" | j "['pause']")"
req POST /api/pause "$PARENT" -d '{}' >/dev/null
echo "   indefinite: $(req GET /api/kid/state "$KIDT" | j "['pause']")"
req POST /api/resume "$PARENT" -d '{}' >/dev/null
echo "   resumed: $(req GET /api/kid/state "$KIDT" | j "['pause']")"

echo "7b. lock in 10 min, extend +5, cancel"
req POST /api/pause "$PARENT" -d '{"inMinutes":10}' >/dev/null
echo "   countdown: $(req GET /api/kid/state "$KIDT" | j "['pause']")"
req POST /api/pause/extend "$PARENT" -d '{}' >/dev/null
echo "   extended: $(req GET /api/kid/state "$KIDT" | j "['pause']")"
req POST /api/resume "$PARENT" -d '{}' >/dev/null
echo "   extend with no countdown -> $(req POST /api/pause/extend "$PARENT" -d '{}')"

echo "7c. day pass (skip bedtime), then cancel"
req POST /api/day-pass "$PARENT" -d "{\"kidId\":\"$KID\",\"skipBedtime\":true}" >/dev/null
echo "   on: $(req GET /api/kid/state "$KIDT" | j "['dayPass']")"
req POST /api/day-pass "$PARENT" -d '{"cancel":true}' >/dev/null
echo "   off: $(req GET /api/kid/state "$KIDT" | j "['dayPass']")"

echo "7d. weekend bedtime"
req PATCH /api/kids/$KID "$PARENT" -d '{"weekendBedtimeStart":"22:00","weekendBedtimeEnd":"08:00"}' | j "['kid']"
req PATCH /api/kids/$KID "$PARENT" -d '{"weekendBedtimeStart":null,"weekendBedtimeEnd":null}' | j "['kid']['weekendBedtimeStart']"

echo "8. app lists from the parent phone"
SEL=$(printf '{"applicationTokens":[],"categoryTokens":[],"webDomainTokens":[]}' | base64 -w0)
req PUT /api/kids/$KID/apps "$PARENT" -d "{\"mode\":\"allowOnlyChosen\",\"allow\":\"$SEL\"}" | j "['apps']"
req PUT /api/kid/apps "$KIDT" -d '{"counts":{"block":{"apps":3,"categories":1,"sites":0}}}' >/dev/null
echo "   kid sees: $(req GET /api/kid/state "$KIDT" | j "['apps']")"
req PUT /api/kids/$KID/apps "$PARENT" -d '{"clearDevice":true,"block":null}' >/dev/null
echo "   after clear: $(req GET /api/kid/state "$KIDT" | j "['apps']")"
echo "   bad list -> $(req PUT /api/kids/$KID/apps "$PARENT" -d '{"block":"not base64!"}')"
echo "   kid cannot set parent lists -> $(req PUT /api/kids/$KID/apps "$KIDT" -d '{"mode":"blockChosen"}')"

echo "9. bad token -> $(req GET /api/me not-a-real-token-xxxxxxxxxxxx)"
rm -f "$IMG"
echo "ALL STEPS RAN"
