#!/usr/bin/env bash
#
# install-kong.sh — Deploy Kong Gateway + IC + PostgreSQL on OpenShift 4.20
# Usage: ./install-kong.sh [--uninstall]
#

set -euo pipefail

NAMESPACE="${NAMESPACE:-kong}"
RELEASE_NAME="${RELEASE_NAME:-kong}"
HELM_CHART="${HELM_CHART:-/tmp/kong-chart/kong}"
HELM_VALUES="${HELM_VALUES:-./kong-values.yaml}"
PROXY_HOST_VAR=""
PG_HOST_VAR=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "\n${GREEN}==== ${*} ====${NC}"; }

kubectl() { oc "$@"; }

wait_for_pods() {
  local ns="${1:?}" label="${2:-}" timeout="${3:-120s}"
  if [[ -n "$label" ]]; then
    kubectl wait --for=condition=Ready pod -n "$ns" -l "$label" --timeout="$timeout" 2>/dev/null || \
      kubectl wait --for=condition=Ready pod -n "$ns" -l "$label" --timeout="$timeout"
  else
    kubectl wait --for=condition=Ready pod -n "$ns" --timeout="$timeout" 2>/dev/null || \
      kubectl wait --for=condition=Ready pod -n "$ns" --timeout="$timeout"
  fi
}

get_pod() {
  kubectl get pods -n "${1:?}" -l "${2:?}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

uninstall() {
  log_step "Uninstalling Kong + PostgreSQL"
  helm uninstall kong -n "$NAMESPACE" 2>/dev/null || true
  kubectl delete namespace "$NAMESPACE" 2>/dev/null || true
  exit 0
}

preflight() {
  log_step "Pre-flight checks"
  oc whoami &>/dev/null || { log_error "Not logged into OpenShift."; exit 1; }
  log_info "Logged in as: $(oc whoami 2>/dev/null)"
  if ! helm repo list 2>/dev/null | grep -q konghq.com; then
    helm repo add kong https://charts.konghq.com && helm repo update
  fi
}

deploy_postgres() {
  log_step "Deploying PostgreSQL"
  kubectl apply -f ./postgresql.yaml 2>/dev/null || true
  kubectl rollout status deployment/kong-postgres -n "$NAMESPACE" --timeout=120s 2>/dev/null

  # Wait for PostgreSQL to be ready
  local pg_pod
  pg_pod=$(get_pod "$NAMESPACE" "app=kong-postgres")
  kubectl wait --for=condition=Ready pod/"$pg_pod" -n "$NAMESPACE" --timeout=120s 2>/dev/null
  log_info "PostgreSQL pod: $pg_pod"
}

get_pg_ip() {
  local pg_pod
  pg_pod=$(get_pod "$NAMESPACE" "app=kong-postgres")
  kubectl get pod -n "$NAMESPACE" "$pg_pod" -o jsonpath='{.status.podIP}'
}

apply_scc() {
  log_step "Applying SCC"
  for sa in "${RELEASE_NAME}-kong" "${RELEASE_NAME}-kong-controller"; do
    oc adm policy add-scc-to-user nonroot -z "$sa" -n "$NAMESPACE" 2>/dev/null && \
      log_info "SCC nonroot → $sa" || log_warn "SCC already applied for $sa"
  done
}

install_kong() {
  log_step "Installing Kong via Helm"
  kubectl apply -f ./kong-namespace.yaml 2>/dev/null || true
  apply_scc

  # Get PostgreSQL pod IP for hostAliases
  local pg_ip
  pg_ip=$(get_pg_ip)
  log_info "PostgreSQL pod IP: $pg_ip"

  # Try yq-based dynamic values first, fall back to sed
  helm upgrade --install "$RELEASE_NAME" "$HELM_CHART" \
    --namespace "$NAMESPACE" \
    --values <(env PG_HOST="$pg_ip" KONG_NAMESPACE="$NAMESPACE" \
      yq '.env.database = "postgres" | .deployment.hostAliases[0].ip = env(PG_HOST) | .deployment.hostAliases[0].hostnames = ["kong-postgres-postgresql", "kong-postgres-postgresql.kong.svc"] | .namespace = env(KONG_NAMESPACE)' \
      "$HELM_VALUES" 2>&1) \
    && { log_info "Helm release deployed (yq values)."; } \
    || { \
      helm upgrade --install "$RELEASE_NAME" "$HELM_CHART" \
        --namespace "$NAMESPACE" \
        --values <(sed -e "s/10.129.3.134/$pg_ip/g" -e '/^database:/d' -e '/^env:/a\  database: postgres' "$HELM_VALUES") \
        --create-namespace \
        --wait --timeout=5m 2>&1 \
        && { log_info "Helm release deployed (sed values)."; } \
        || { log_error "Helm upgrade failed."; return 1; }; \
    }
}

wait_kong_ready() {
  log_step "Waiting for Kong pods"
  wait_for_pods "$NAMESPACE" "app.kubernetes.io/name=kong" "300s"
  local pod
  pod=$(get_pod "$NAMESPACE" "app.kubernetes.io/name=kong")
  log_info "Kong pod: $pod"
  local health
  health=$(kubectl exec -n "$NAMESPACE" "$pod" -c proxy -- kong health 2>/dev/null || true)
  if echo "$health" | grep -q "Kong is healthy"; then
    log_info "Kong healthy."
  else
    log_warn "Kong health: $health"
  fi
  # Also wait for ingress controller to be ready
  local ic_pod
  ic_pod=$(get_pod "$NAMESPACE" "app.kubernetes.io/name=kong" 2>/dev/null | head -1)
  if [[ -n "$ic_pod" ]]; then
    kubectl wait --for=condition=Ready pod/"$ic_pod" -n "$NAMESPACE" --timeout=120s 2>/dev/null && \
      log_info "Kong Ingress Controller ready." || log_warn "IC not ready yet."
  fi
}

deploy_test_app() {
  log_step "Deploying test app (hello-openshift)"
  kubectl delete ingress hello-ingress protected-ingress -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
  kubectl delete KongPlugin key-auth-plugin acl-plugin rate-limit-plugin -n "$NAMESPACE" --ignore-not-found=true 2>/dev/null || true
  kubectl apply -f ./hello-openshift.yaml
  wait_for_pods "$NAMESPACE" "app=hello-openshift" "120s"
}

wait_consumer_sync() {
  local consumer="${1:?consumer name}"
  local max_wait="${2:-60}"
  local waited=0
  log_info "Waiting up to ${max_wait}s for $consumer to be synced..."
  while [[ $waited -lt $max_wait ]]; do
    local programmed
    programmed=$(kubectl get KongConsumer "$consumer" -n "$NAMESPACE" \
      -o jsonpath='{.status.conditions[0].status}' 2>/dev/null || echo "Unknown")
    if [[ "$programmed" == "True" ]]; then
      log_info "$consumer synced."
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  log_warn "$consumer not PROGRAMMED after ${max_wait}s (KIC may have a consumer sync delay)"
  return 1
}

smoke_test() {
  log_step "Smoke tests"
  local proxy_host="${1:?proxy host required}"
  local proxy_url="http://${proxy_host}"
  local hello_host="hello.${proxy_host}"
  local ok=0

  # Basic routing
  log_info "Test: GET / → 200"
  local code
  code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
    -H "Host: $hello_host" "$proxy_url/" 2>/dev/null || echo "000")
  if [[ "$code" == "200" ]]; then
    log_info "  ✓ HTTP 200"
  else
    log_error "  ✗ Expected 200, got $code"
    ((ok++))
  fi

  if [[ "$ok" -eq 0 ]]; then
    log_step "ALL SMOKE TESTS PASSED"
  else
    log_error "SMOKE TESTS FAILED ($ok test(s))"
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Auth tests (DB-backed Kong only — Admin API works in DB mode)
# ---------------------------------------------------------------------------
test_auth_and_rate_limit() {
  log_step "Auth + Rate-Limit tests (DB-backed Kong)"
  local proxy_host="${1:?proxy host required}"
  local proxy_url="http://${proxy_host}"
  local secure_host="secure.${proxy_host}"
  local ok=0

  local test_key="KONG_TEST_API_KEY_abc123xyz789"
  local basic_key="KONG_BASIC_API_KEY_def456uvw012"

  local kong_pod
  kong_pod=$(get_pod "$NAMESPACE" "app.kubernetes.io/name=kong")
  # Admin API is HTTP on port 8001 inside the container; port-forward to local 8001
  kubectl port-forward -n "$NAMESPACE" "pod/$kong_pod" 8444:8444 &
  local pf_pid=$!
  sleep 3

  # Create consumers + credentials directly via Admin API (DB-backed Kong supports POST)
  # Admin API is HTTPS on 8444 (SSL) inside the container
  log_info "Creating consumers via Admin API..."
  local test_id basic_id
  test_id=$(curl -sk -X POST https://localhost:8444/consumers \
    -H "Content-Type: application/json" \
    -d '{"username":"test-consumer"}' 2>/dev/null | \
    python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('id','ERROR'))")
  basic_id=$(curl -sk -X POST https://localhost:8444/consumers \
    -H "Content-Type: application/json" \
    -d '{"username":"basic-consumer"}' 2>/dev/null | \
    python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('id','ERROR'))")
  log_info "Consumers: test-consumer=$test_id basic-consumer=$basic_id"

  curl -sk -X POST "https://localhost:8444/consumers/${test_id}/key-auth" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"$test_key\"}" 2>/dev/null | python3 -m json.tool 2>/dev/null | grep -q id && \
    log_info "test-consumer key-auth: OK" || log_warn "test-consumer key-auth failed"

  curl -sk -X POST "https://localhost:8444/consumers/${test_id}/acls" \
    -H "Content-Type: application/json" \
    -d '{"group":"authenticated-users"}' 2>/dev/null | python3 -m json.tool 2>/dev/null | grep -q id && \
    curl -sk -X POST "https://localhost:8444/consumers/${test_id}/acls" \
      -H "Content-Type: application/json" \
      -d '{"group":"premium-users"}' 2>/dev/null | python3 -m json.tool 2>/dev/null | grep -q id && \
    log_info "test-consumer ACLs: OK" || log_warn "ACL creation issue"

  curl -sk -X POST "https://localhost:8444/consumers/${basic_id}/key-auth" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"$basic_key\"}" 2>/dev/null | python3 -m json.tool 2>/dev/null | grep -q id && \
    curl -sk -X POST "https://localhost:8444/consumers/${basic_id}/acls" \
      -H "Content-Type: application/json" \
      -d '{"group":"basic-users"}' 2>/dev/null | python3 -m json.tool 2>/dev/null | grep -q id && \
    log_info "basic-consumer credentials: OK" || log_warn "basic-consumer failed"

  # Test 1: premium consumer → 200
  log_info "Test: premium key → 200 + Hello OpenShift"
  local body
  body=$(curl -sk --max-time 10 \
    -H "Host: $secure_host" -H "apikey: $test_key" \
    "$proxy_url/secure" 2>/dev/null)
  code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
    -H "Host: $secure_host" -H "apikey: $test_key" \
    "$proxy_url/secure" 2>/dev/null || echo "000")
  if [[ "$code" == "200" && "$body" == *"Hello OpenShift"* ]]; then
    log_info "  ✓ HTTP $code — authenticated + upstream OK"
  else
    log_error "  ✗ Expected 200 + Hello OpenShift, got $code | $body"
    ((ok++))
  fi

  # Test 2: basic-consumer (wrong group) → 403
  log_info "Test: basic-consumer key (basic-users not in ACL allow list) → 403"
  code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
    -H "Host: $secure_host" -H "apikey: $basic_key" \
    "$proxy_url/secure" 2>/dev/null || echo "000")
  if [[ "$code" == "403" ]]; then
    log_info "  ✓ HTTP 403 — ACL correctly denied (basic-users not in allow list)"
  else
    log_error "  ✗ Expected 403, got $code — ACL may not be enforced"
    ((ok++))
  fi

  # Test 3: invalid key → 401
  log_info "Test: invalid key → 401"
  code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
    -H "Host: $secure_host" -H "apikey: BADKEY" \
    "$proxy_url/secure" 2>/dev/null || echo "000")
  if [[ "$code" == "401" ]]; then
    log_info "  ✓ HTTP 401"
  else
    log_error "  ✗ Expected 401, got $code"
    ((ok++))
  fi

  # Test 4: rate limiting — 5 requests per minute, hit limit → 429
  log_info "Test: rate-limit — 5 req/min, exceeding limit → 429"
  local rl_code rl_body
  local rl_pass=false
  for i in {1..7}; do
    rl_code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
      -H "Host: $secure_host" -H "apikey: $test_key" \
      "$proxy_url/secure" 2>/dev/null || echo "000")
    if [[ "$rl_code" == "429" ]]; then
      log_info "  ✓ HTTP 429 on request $i — rate-limit enforced"
      rl_pass=true
      break
    elif [[ "$rl_code" != "200" ]]; then
      log_warn "  ~ Request $i: unexpected HTTP $rl_code (rate-limit may not be applied yet)"
    fi
  done
  if ! $rl_pass; then
    log_error "  ✗ Rate-limit not triggered after 7 requests"
    ((ok++))
  fi

  kill $pf_pid 2>/dev/null

  echo ""
  if [[ "$ok" -eq 0 ]]; then
    log_step "ALL AUTH TESTS PASSED ✓"
  else
    log_error "AUTH TESTS FAILED ($ok test(s))"
    exit 1
  fi
}

main() {
  echo ""
  echo "============================================================"
  echo "  Kong on OpenShift 4.20 — DB-backed Install"
  echo "============================================================"

  if [[ "${1:-}" == "--uninstall" ]]; then uninstall; fi

  preflight
  deploy_postgres
  install_kong
  wait_kong_ready
  deploy_test_app

  local proxy_host
  proxy_host=$(kubectl get svc -n "$NAMESPACE" "${RELEASE_NAME}-kong-proxy" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || \
    kubectl get svc -n "$NAMESPACE" "${RELEASE_NAME}-kong-proxy" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)

  # Create hello ingress
  local hello_host="hello.${proxy_host}"
  sed "s|REPLACE_WITH_PROXY_HOST|${hello_host}|g" ./hello-ingress.yaml | \
    kubectl apply -n "$NAMESPACE" -f -
  log_info "Hello ingress host: $hello_host"

  # Wait for KIC to sync the ingress to Kong
  log_info "Waiting for Ingress controller to sync ingress..."
  local ic_pod
  ic_pod=$(get_pod "$NAMESPACE" "app.kubernetes.io/name=kong")
  local synced=false
  for i in {1..30}; do
    if kubectl logs -n "$NAMESPACE" "$ic_pod" -c ingress-controller --tail=5 2>/dev/null | grep -q "Successfully synced"; then
      synced=true
      break
    fi
    sleep 2
  done
  if $synced; then
    log_info "Ingress synced."
  else
    log_warn "Ingress sync not confirmed — continuing anyway."
  fi

  # Wait for ELB to stabilize and route to Kong (ELB target registration can lag)
  log_info "Waiting for ELB targets to register..."
  for i in {1..12}; do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
      -H "Host: ${hello_host}" "http://${proxy_host}/" 2>/dev/null || echo "000")
    if [[ "$code" == "200" ]]; then
      log_info "ELB routing confirmed (HTTP $code)."
      break
    fi
    sleep 5
  done

  echo ""
  log_info "Proxy URL: http://${proxy_host}"
  smoke_test "$proxy_host"

  if [[ -f ./test-key-auth-plugin.yaml ]]; then
    log_info "Deploying auth plugins (KongPlugin CRDs)..."
    kubectl apply -f ./test-key-auth-plugin.yaml
    kubectl apply -f ./test-acl-plugin.yaml
    kubectl apply -f ./test-rate-limit-plugin.yaml
    sed "s|REPLACE_WITH_PROXY_HOST|secure.${proxy_host}|g" ./test-auth-ingress.yaml | \
      kubectl apply -n "$NAMESPACE" -f -
    sleep 5
    test_auth_and_rate_limit "$proxy_host"
  fi
}

main "$@"
