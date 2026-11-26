#!/bin/bash
# End-to-end test of the whole app through one public entry point:
# page, its JavaScript, the API (writes to Postgres), history (reads it back).
#   bash 20-kubernetes-frontend-ingress/k8s/e2e-test.sh http://weather.143.14.22.130.nip.io:30080
set -u
U=${1:?usage: e2e-test.sh BASE_URL}; U=${U%/}; FAIL=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi; }
PAGE=$(curl -fs "$U/")
check "page loads (frontend)" '[[ "$PAGE" == *"<title>Weather Board"* ]]'
JS=$(printf '%s' "$PAGE" | grep -o '/assets/[^"]*\.js' | head -1)
check "JavaScript bundle $JS" '[ "$(curl -fs -o /dev/null -w "%{http_code}" "$U$JS")" = 200 ]'
check "backend /health" 'curl -fs "$U/health" | grep -q "\"status\":\"ok\""'
CITY="e2e-$(date -u +%H%M%S)"
check "forecast via backend -> Open-Meteo" 'curl -fs "$U/api/v1/forecast?latitude=23.81&longitude=90.41&city=$CITY" | grep -q "\"current\""'
sleep 1
check "history contains $CITY (Postgres write + read)" 'curl -fs "$U/api/v1/history" | grep -q "$CITY"'
check "unknown path is the SPA, not an error" '[ "$(curl -fs -o /dev/null -w "%{http_code}" "$U/some/client/route")" = 200 ]'
exit $FAIL
