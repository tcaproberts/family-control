#!/usr/bin/env bash
# The health check end to end, against a local `wrangler dev --port 8799 --test-scheduled` with
# migrations applied and SETUP_TOKEN and HEALTH_TOKEN in .dev.vars. (No APNs secrets locally, so
# "Pushes are off on the server" is expected.) The rules themselves: scripts/health-unit.mjs.
set -euo pipefail
B=${1:-http://localhost:8799}
SETUP=${SETUP_TOKEN:-local-setup-token-1234567890}
HEALTH=${HEALTH_TOKEN:-local-health-token-1234567890}
j() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
req() { local m=$1 p=$2 t=$3; shift 3; curl -sS -X "$m" "$B$p" -H "authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
keys() { req GET /api/health/status "$HEALTH" | j "' '.join(sorted(r['key'].split(':')[0]+':'+r['key'].split(':')[-1] for r in d['red']))"; }
expect() { local got; got=$(keys); echo "$1: $got"; [[ "$got" == "$2" ]] || { echo "  FAIL: wanted '$2'"; exit 1; }; }

echo "status needs its own token: $(curl -sS -o /dev/null -w '%{http_code}' $B/api/health/status -H "authorization: Bearer $SETUP")"
CODE=$(req POST /api/setup/parent-code "$SETUP" -d '{"name":"Chris"}' | j "d['code']")
P=$(curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$CODE\"}" | j "d['token']")
KID=$(req POST /api/kids "$P" -d '{"name":"Health Kid"}' | j "d['kid']['id']")
pair() { local c; c=$(req POST /api/pair-codes "$P" -d "{\"role\":\"kid\",\"kidId\":\"$KID\"}" | j "d['code']")
  curl -sS -X POST $B/api/pair -H 'content-type: application/json' -d "{\"code\":\"$c\",\"deviceName\":\"$1\"}" | j "d['token']"; }
PHONE=$(pair "Test iPhone"); PC=$(pair "TESTPC (PC)")

expect "new devices (old PC agent)" "dev:agent server:push"

req POST /api/kid/health "$PHONE" -d '{"platform":"ios","model":"iPhone","build":"57","buildDate":"2026-09-20T12:00:00Z","testFlight":true,"screenTime":"denied","always":{"apps":0,"categories":0,"sites":0}}' >/dev/null
req POST /api/kid/health "$PC" -d '{"platform":"windows","agentVersion":"2026.12.11","mode":"watch","admin":true,"accountFound":true}' >/dev/null
expect "after reports" "dev:57 dev:admin dev:screentime dev:testmode server:push"

echo "turn on the never-lock warning for this kid"
req PATCH /api/kids/$KID "$P" -d '{"neverLockCheck":true}' | j "d['kid']['neverLockCheck']"
expect "with never-lock warning" "dev:57 dev:admin dev:neverlock dev:screentime dev:testmode server:push"

req POST /api/kid/health "$PHONE" -d '{"platform":"ios","model":"iPhone","build":"58","buildDate":"2026-12-09T12:00:00Z","testFlight":true,"screenTime":"approved","always":{"apps":2,"categories":0,"sites":0}}' >/dev/null
req POST /api/kid/health "$PC" -d '{"platform":"windows","agentVersion":"2026.12.11","mode":"enforce","admin":false,"accountFound":true}' >/dev/null
expect "fixed" "server:push"

echo "bad report -> $(req POST /api/kid/health "$PHONE" -d '{"platform":"mac"}')"
echo "parents see it in /api/family: $(req GET /api/family "$P" | j "d['health']['line']")"
echo "scheduled run: $(curl -sS -o /dev/null -w '%{http_code}' "$B/cdn-cgi/handler/scheduled?cron=*+*+*+*+*")"

# Clean up the test kid's devices so a re-run starts fresh.
for t in "$PHONE" "$PC"; do req DELETE /api/device "$t" >/dev/null; done
echo "health check: all passed"
