# Kong Gateway on OpenShift 4.20 — DB-Backed Install

Deploys Kong Gateway (3.9) + Kong Ingress Controller (3.5) + PostgreSQL (15) on OpenShift, using DB-backed (PostgreSQL) mode with key-auth, ACL, and rate-limiting plugins.

---

## Architecture

```
Internet
   │
   │  HTTPS/HTTP
   ▼
┌──────────────────────────────────────────────────────┐
│                   OpenShift Cluster                   │
│                                                      │
│  ┌──────────────────────────────────────────────┐  │
│  │         Kong Proxy (LoadBalancer)             │  │
│  │         a7206be...elb.amazonaws.com:80        │  │
│  └─────────────────┬────────────────────────────┘  │
│                    │                                │
│                    │ :8000 / :8443                │
│  ┌─────────────────▼────────────────────────────┐  │
│  │         Kong Pod (2/2)                        │  │
│  │  ┌──────────────┐  ┌──────────────────────┐  │  │
│  │  │   Ingress    │  │        Proxy          │  │  │
│  │  │ Controller  │  │   (Kong Gateway)       │  │  │
│  │  │  :8444      │  │    :8000 :8443       │  │  │
│  │  └──────────────┘  └──────────┬───────────┘  │  │
│  │                                │                │  │
│  │  ┌─────────────────────────────▼───────────┐  │  │
│  │  │        db-bootstrap (init container)     │  │  │
│  │  │        kong migrations bootstrap         │  │  │
│  │  └─────────────────────────────────────────┘  │  │
│  └────────────────────┬───────────────────────────┘  │
│                       │ DB (:5432)                  │
│  ┌───────────────────▼───────────────────────────┐  │
│  │         PostgreSQL Pod ( Deployment )          │  │
│  │         kong-postgres:5432                    │  │
│  │         PVC: 1Gi EBS (ReadWriteOnce)         │  │
│  │         RunAsUser: 0 (root)                   │  │
│  └───────────────────────────────────────────────┘  │
│                                                      │
│  ┌──────────────────────────────────────────────┐  │
│  │         hello-openshift (upstream)             │  │
│  │         ClusterIP:8080                         │  │
│  └──────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────┘
```

### Data Flow

```
Client Request
    │
    ▼
┌─────────────────┐
│ ELB ( Kong Proxy │
│  :80            │
└────────┬────────┘
         │
         ▼ Route by Host header
┌─────────────────────────────────────────────────────────────────┐
│  key-auth plugin → ACL plugin → rate-limit plugin → Upstream   │
│       ↓                 ↓              ↓                         │
│  401 (no key)     403 (wrong      429 (limit       hello-openshift
│                   group)           exceeded)           ClusterIP:8080
└─────────────────────────────────────────────────────────────────┘
```

### Components

| Component | Type | Version | Purpose |
|----------|------|---------|---------|
| `kong-gateway` | Helm Deployment | 3.9.3 | API Gateway (proxy + admin) |
| `kong-ingress-controller` | sidecar container | 3.5.11 | K8s → Kong config sync |
| `kong-postgres` | Kubernetes Deployment | 15-alpine | DB for Kong config storage |
| `hello-openshift` | Kubernetes Deployment | latest | Test upstream service |

---

## Prerequisites

- OpenShift 4.20 cluster with `oc` CLI configured
- `helm` v3
- `yq` v4 (for dynamic Helm values)
- `python3` (for JSON parsing in test scripts)
- AWS EBS storage class (for PostgreSQL PVC)

---

## Quick Start

```bash
# 1. Login to OpenShift
oc login --token=<your-token> --server=<your-server>

# 2. Run the install script
./install-kong.sh
```

The script deploys everything end-to-end including smoke tests and auth/rate-limit tests.

---

## Manual Steps (if not using the script)

### 1. Apply PostgreSQL

```bash
kubectl apply -f ./postgresql.yaml

# Wait for postgres to be ready
kubectl rollout status deployment/kong-postgres -n kong --timeout=120s
```

### 2. Apply hostmount-anyuid SCC (required for postgres root)

```bash
oc adm policy add-scc-to-user hostmount-anyuid -z default -n kong
```

### 3. Create the password secret Kong expects

```bash
kubectl create secret generic kong-postgresql -n kong \
  --from-literal=password=kongpass123
```

### 4. Install Kong via Helm

```bash
helm repo add kong https://charts.konghq.com && helm repo update

helm upgrade --install kong ./kong \
  --namespace kong \
  --create-namespace \
  --values ./kong-values.yaml \
  --wait --timeout=5m
```

### 5. Verify Kong is running

```bash
kubectl get pods -n kong
# NAME                         READY   STATUS    AGE
# kong-kong-xxxx-xxxx          2/2     Running   2m
# kong-postgres-xxxxx          1/1     Running   5m
```

### 6. Deploy auth plugins and protected ingress

```bash
PROXY_HOST=$(kubectl get svc -n kong kong-kong-proxy \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

kubectl apply -f ./test-key-auth-plugin.yaml -n kong
kubectl apply -f ./test-acl-plugin.yaml -n kong
kubectl apply -f ./test-rate-limit-plugin.yaml -n kong

sed "s|REPLACE_WITH_PROXY_HOST|secure.${PROXY_HOST}|g" \
  ./test-auth-ingress.yaml | kubectl apply -n kong -f -
```

### 7. Run auth + rate-limit tests

```bash
./install-kong.sh   # re-run or call test_auth_and_rate_limit manually
```

---

## Configuration

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `NAMESPACE` | `kong` | Kubernetes namespace |
| `RELEASE_NAME` | `kong` | Helm release name |
| `HELM_CHART` | `/tmp/kong-chart/kong` | Helm chart path (or `kong/kong`) |
| `HELM_VALUES` | `./kong-values.yaml` | Helm values file |

### PostgreSQL Credentials

| Field | Value |
|-------|-------|
| Host | `kong-postgres.kong.svc` |
| Port | `5432` |
| User | `kong` |
| Password | `kongpass123` |
| Database | `kong` |

### Kong Admin API

Not exposed externally. Use port-forward:

```bash
kubectl port-forward -n kong \
  $(kubectl get pod -n kong -l app.kubernetes.io/name=kong \
    -o jsonpath='{.items[0].metadata.name}') \
  8444:8444

# Admin API: https://localhost:8444
# Consumer creation via Admin API:
curl -X POST https://localhost:8444/consumers \
  -H "Content-Type: application/json" \
  -d '{"username":"my-user"}'
```

### Rate Limiting

- **Limit**: 5 requests per minute per consumer
- **Policy**: `local` (in-memory counter per pod)
- **Error code**: 429

### Key Auth Credentials

| Consumer | Key | Groups | Expected Result |
|----------|-----|--------|-----------------|
| `test-consumer` | `KONG_TEST_API_KEY_abc123xyz789` | `authenticated-users`, `premium-users` | 200 — ACL allowed |
| `basic-consumer` | `KONG_BASIC_API_KEY_def456uvw012` | `basic-users` | 403 — ACL denied |

---

## Test Endpoints

```bash
PROXY_HOST=<elb-hostname>   # e.g. a7206be...elb.amazonaws.com
PROXY_URL=http://$PROXY_HOST

# Smoke test — public route
curl -H "Host: hello.${PROXY_HOST}" $PROXY_URL/
# Expected: 200

# Auth test — no key
curl -H "Host: secure.${PROXY_HOST}" $PROXY_URL/secure
# Expected: 401

# Auth test — valid key + premium group
curl -H "Host: secure.${PROXY_HOST}" \
     -H "apikey: KONG_TEST_API_KEY_abc123xyz789" \
     $PROXY_URL/secure
# Expected: 200

# Auth test — valid key + wrong group (basic-users)
curl -H "Host: secure.${PROXY_HOST}" \
     -H "apikey: KONG_BASIC_API_KEY_def456uvw012" \
     $PROXY_URL/secure
# Expected: 403

# Rate limit — exceed 5 req/min
for i in {1..7}; do
  curl -s -o /dev/null -w "%{http_code}\n" \
    -H "Host: secure.${PROXY_HOST}" \
    -H "apikey: KONG_TEST_API_KEY_abc123xyz789" \
    $PROXY_URL/secure
done
# Expected: 200 200 200 200 200 429 429
```

---

## Troubleshooting

### Kong pod stuck in `Init:2/3`

```bash
# Check init container logs
kubectl logs -n kong <pod> -c wait-for-db
# Common issue: missing KONG_PG_PASSWORD in wait-for-db

# Fix: ensure kong-postgresql secret exists
kubectl get secret kong-postgresql -n kong
```

### PostgreSQL `CrashLoopBackOff` — `lost+found` error

```
initdb: error: directory "/var/lib/postgresql/data" exists but is not empty
detail: It contains a lost+found directory
```

Fix: set `PGDATA` to a subdirectory. Already fixed in `postgresql.yaml`:

```yaml
env:
  - name: PGDATA
    value: /var/lib/postgresql/data/pgdata
```

### PostgreSQL `CrashLoopBackOff` — `chmod: Operation not permitted`

PostgreSQL needs to `chown` its data directory. On OpenShift with random UID:

```bash
# Apply hostmount-anyuid SCC to the default service account
oc adm policy add-scc-to-user hostmount-anyuid -z default -n kong
```

Also ensure the postgres container runs as root (`runAsUser: 0`).

### Migration Jobs failing with `BackoffLimitExceeded`

```bash
# The chart creates init-migrations and pre-upgrade-migrations Jobs.
# Disable them if they keep failing:

helm upgrade --install kong ./kong \
  --set migrations.preUpgrade=false \
  --set migrations.postUpgrade=false \
  --set migrations.init=false
```

The `db-bootstrap` init container handles migrations instead.

### `helm upgrade` fails with pre-upgrade hook error

Stale Jobs from previous installs can block Helm:

```bash
# Delete stale hook Jobs before reinstalling
kubectl delete job kong-kong-init-migrations kong-kong-pre-upgrade-migrations -n kong
helm uninstall kong -n kong
```

### Kong returns `400 Bad Request` with malformed Host header

Check that the `Host` header uses only the hostname, not the full URL:

```bash
# Wrong:
-H "Host: hello.http://myhost.elb.amazonaws.com"

# Correct:
-H "Host: hello.myhost.elb.amazonaws.com"
```

### Kong IC not programming plugins — `PROGRAMMED` column stays empty

The KongPlugin CRDs are applied and synced, but `PROGRAMMED` may not update.
Check IC logs:

```bash
kubectl logs -n kong <kong-pod> -c ingress-controller | grep -i "plugin\|PROGRAMMED\|synced"
```

If the ingress/policy was applied before the plugin CRDs, delete and re-apply the ingress:

```bash
kubectl delete ingress protected-ingress -n kong
sed "s|REPLACE_WITH_PROXY_HOST|secure.${PROXY_HOST}|g" \
  ./test-auth-ingress.yaml | kubectl apply -n kong -f -
```

---

## File Structure

```
.
├── install-kong.sh              # Main install + test script
├── kong-values.yaml             # Helm values (DB-backed, no migrations Jobs)
├── postgresql.yaml              # PostgreSQL Deployment + PVC + Service
├── kong-namespace.yaml          # Namespace manifest
├── kong-declarative-config.yaml # (unused in DB mode)
├── kong-declarative-config.json # (unused in DB mode)
├── test-key-auth-plugin.yaml    # KongPlugin: key-auth
├── test-acl-plugin.yaml        # KongPlugin: ACL (authenticated-users, premium-users)
├── test-rate-limit-plugin.yaml  # KongPlugin: rate-limiting (5 req/min)
├── test-auth-consumer.yaml      # KongConsumer + Secret (not used in DB mode)
├── test-auth-ingress.yaml       # Protected Ingress绑定了key-auth, ACL, rate-limit
├── hello-openshift.yaml         # Test upstream Deployment + Service
└── README.md
```
