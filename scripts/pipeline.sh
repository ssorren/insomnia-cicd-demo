#!/usr/bin/env bash
# API pipeline: the same stages run on your laptop and in GitHub Actions.
#
#   scripts/pipeline.sh              # run every stage
#   scripts/pipeline.sh lint mock    # run some stages
#   scripts/pipeline.sh down         # stop the mock server and gateway
#
# Stages: lint -> mock -> contract -> build -> gateway   (+ konnect: after CI has deployed)
set -euo pipefail
cd "$(dirname "$0")/.."

SPEC=spec/orders-api.yaml
COLLECTION=insomnia/orders-collection.yaml
WORKSPACE="Orders API - Consumer Contract"
COMPOSE="docker compose -f mock/docker-compose.yaml"
MOCK_URL=${MOCK_URL:-http://localhost:8900}
GATEWAY_URL=${GATEWAY_URL:-http://localhost:8910}
KONNECT_DP_URL=${KONNECT_DP_URL:-http://localhost:8920}
MOCK_ID=mock_0d3e5a1c0ffee0000000000000000001
REPORTER=${REPORTER:-spec}
mkdir -p build

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; C=$'\e[36m'; R=$'\e[0m'; else B=; G=; C=; R=; fi
stage() { echo; echo "${B}${C}━━━ $1 ━━━${R}"; }
ok()    { echo "${G}✔ $1${R}"; }
run()   { echo "${B}\$ $*${R}"; "$@"; }
# inso prints plugin/network noise in CI; keep the test output readable.
quiet() { "$@" 2>&1 | grep -vE '^\[(plugin|network)\]'; return "${PIPESTATUS[0]}"; }

wait_for() {  # url name
  for _ in $(seq 1 60); do curl -fs -o /dev/null "$1" && return 0; sleep 1; done
  echo "$2 did not come up at $1" >&2; exit 1
}

lint() {
  stage "1. Lint: API governance rules (inso lint spec + spec/.spectral.yaml)"
  run inso lint spec "$SPEC"
  ok "spec passes governance rules"
}

mock() {
  stage "2. Mock: self-hosted Insomnia mock server, routes generated from spec examples"
  run $COMPOSE up -d redis mockbin
  wait_for "$MOCK_URL/" "mock server"
  run uv run -q scripts/seed-mock.py --spec "$SPEC" --mock-url "$MOCK_URL"
  ok "mock server ready (import insomnia/orders-mock.yaml into Insomnia to see the routes)"
}

contract() {
  stage "3. Contract tests vs MOCK (inso run collection -e mock)"
  quiet run inso run collection "$WORKSPACE" -w "$COLLECTION" -e mock --ci -r "$REPORTER" \
    --env-var "base_url=$MOCK_URL/bin/$MOCK_ID"
  ok "consumer contract holds against the mock"
}

build() {
  stage "4. Build: spec -> Kong config (deck file openapi2kong)"
  # Upstream = the mock, so the gateway can ship before the backend does.
  # In a real pipeline set UPSTREAM_URL to the backend for each environment.
  local upstream=${UPSTREAM_URL:-http://mockbin:8080/bin/$MOCK_ID}
  # Split the upstream URL into the fields a Kong service uses.
  read -r proto host port path < <(python3 -c 'import sys,urllib.parse as u;x=u.urlparse(sys.argv[1]);print(x.scheme,x.hostname,x.port or (443 if x.scheme=="https" else 80),x.path or "/")' "$upstream")
  deck file openapi2kong -s "$SPEC" --uuid-base orders-api-cicd \
    | deck file add-tags orders-api-cicd \
    | deck file patch --selector '$.services[*]' \
        --value "protocol:\"$proto\"" --value "host:\"$host\"" --value "port:$port" --value "path:\"$path\"" \
    > build/kong.yaml
  echo "${B}\$ deck file openapi2kong | add-tags | patch upstream=$upstream > build/kong.yaml${R}"
  run deck file validate build/kong.yaml
  ok "build/kong.yaml is valid ($(grep -c '  name: ' build/kong.yaml) named entities)"
}

gateway() {
  stage "5. Deploy to an ephemeral Kong Gateway + rerun the SAME tests through it"
  run $COMPOSE --profile gateway up -d --force-recreate kong
  wait_for "$GATEWAY_URL/orders" "Kong Gateway"
  quiet run inso run collection "$WORKSPACE" -w "$COLLECTION" -e gateway --ci -r "$REPORTER" \
    --env-var "base_url=$GATEWAY_URL"
  echo "${B}\$ curl -i $GATEWAY_URL/orders/ORD-1001${R}"
  curl -si "$GATEWAY_URL/orders/ORD-1001" | grep -iE '^(HTTP|x-correlation-id|ratelimit-limit|x-mocked-by|via):?'
  ok "same contract holds through Kong (spec-defined plugins applied)"
}

konnect() {
  stage "6. Konnect: local data plane gets the config CI deployed, SAME tests through it"
  [ -f certs/konnect.env ] || { echo "certs/konnect.env missing (see README: Wiring up GitHub Actions)" >&2; exit 1; }
  set -a; . certs/konnect.env; set +a
  run $COMPOSE --profile konnect up -d konnect-dp
  echo "waiting for the config from Konnect (the deploy job must have run at least once)..."
  for _ in $(seq 1 90); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$KONNECT_DP_URL/orders")" = 200 ] && break; sleep 2
  done
  quiet run inso run collection "$WORKSPACE" -w "$COLLECTION" -e gateway --ci -r "$REPORTER" \
    --env-var "base_url=$KONNECT_DP_URL"
  echo "${B}\$ curl -i $KONNECT_DP_URL/orders/ORD-1001${R}"
  curl -si "$KONNECT_DP_URL/orders/ORD-1001" | grep -iE '^(HTTP|x-correlation-id|ratelimit-limit|x-mocked-by|via):?'
  ok "config deployed by CI to Konnect is live on the data plane"
}

down() {
  stage "Teardown"
  run $COMPOSE --profile gateway --profile konnect down
}

stages=("$@"); [ ${#stages[@]} -eq 0 ] && stages=(lint mock contract build gateway)
for s in "${stages[@]}"; do "$s"; done
echo; ok "pipeline finished: ${stages[*]}"
