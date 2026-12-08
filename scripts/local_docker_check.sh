#!/usr/bin/env bash
set -euo pipefail

# Repeatable local Docker Compose verification for RazorpayRecoverIQ.
# Backs up and restores any existing .env.production, uses dummy random secrets,
# verifies all checks through Caddy at http://localhost, and always cleans up.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

for bin in docker curl openssl python3; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "ERROR: required command '$bin' not found." >&2
    exit 1
  fi
done

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Docker daemon is not reachable. Start Docker Desktop and retry." >&2
  exit 1
fi

if [[ ! -f ".env.production.example" ]]; then
  echo "ERROR: .env.production.example not found in $ROOT_DIR." >&2
  exit 1
fi

HAD_ENV_PROD=0
ENV_BACKUP=""
if [[ -f ".env.production" ]]; then
  HAD_ENV_PROD=1
  ENV_BACKUP="$(mktemp "${TMPDIR:-/tmp}/recoveriq_env_prod_backup.XXXXXX")"
  cp -p ".env.production" "$ENV_BACKUP"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recoveriq_docker_check.XXXXXX")"

cleanup() {
  local exit_code=$?
  echo ""
  echo "Cleaning up Docker Compose stack and temporary files..."
  docker compose down -v >/dev/null 2>&1 || true
  if [[ "$HAD_ENV_PROD" -eq 1 && -n "$ENV_BACKUP" && -f "$ENV_BACKUP" ]]; then
    mv "$ENV_BACKUP" ".env.production"
    echo "Restored pre-existing .env.production."
  else
    rm -f ".env.production"
  fi
  rm -rf "$TMP_DIR"
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

# 1. Generate dummy random secrets (never printed)
WEBHOOK_SECRET="$(openssl rand -hex 16)"
ADMIN_KEY="$(openssl rand -hex 16)"

# 2. Generate .env.production from .env.production.example using Python (portable macOS/Linux)
WEBHOOK_SECRET="$WEBHOOK_SECRET" ADMIN_KEY="$ADMIN_KEY" python3 - <<'PY'
import os
from pathlib import Path

overrides = {
    "DOMAIN": ":80",
    "APP_ENV": "production",
    "APP_MODE": "simulation",
    "PAYMENT_ADAPTER_MODE": "simulation",
    "AI_PROVIDER": "mock",
    "LOG_LEVEL": "INFO",
    "LOG_SQL_QUERIES": "false",
    "RECOVERIQ_DB_URL": "sqlite:////data/recoveriq.db",
    "RAZORPAY_KEY_ID": "rzp_test_dummycheck0001",
    "RAZORPAY_KEY_SECRET": "dummy_test_secret_0001",
    "RAZORPAY_WEBHOOK_SECRET": os.environ["WEBHOOK_SECRET"],
    "RAZORPAY_MCP_ENABLED": "false",
    "ADMIN_API_KEY": os.environ["ADMIN_KEY"],
}

lines = Path(".env.production.example").read_text(encoding="utf-8").splitlines()
out = []
seen = set()
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in line:
        key = line.split("=", 1)[0].strip()
        if key in overrides:
            out.append(f"{key}={overrides[key]}")
            seen.add(key)
            continue
    out.append(line)

for key, val in overrides.items():
    if key not in seen:
        out.append(f"{key}={val}")

Path(".env.production").write_text("\n".join(out) + "\n", encoding="utf-8")
PY

# Tracking results
CHECK_IDS=()
CHECK_STATUS=()
CHECK_DETAIL=()
FAILURES=0

record_pass() {
  local id="$1"
  local detail="$2"
  CHECK_IDS+=("$id")
  CHECK_STATUS+=("PASS")
  CHECK_DETAIL+=("$detail")
  echo "PASS [$id]: $detail"
}

record_fail() {
  local id="$1"
  local detail="$2"
  CHECK_IDS+=("$id")
  CHECK_STATUS+=("FAIL")
  CHECK_DETAIL+=("$detail")
  FAILURES=$((FAILURES + 1))
  echo "FAIL [$id]: $detail"
}

wait_for_backend_healthy() {
  local timeout="${1:-90}"
  local elapsed=0
  while (( elapsed < timeout )); do
    local cid
    cid="$(docker compose ps -q backend 2>/dev/null || true)"
    if [[ -n "$cid" ]]; then
      local health
      health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || true)"
      if [[ "$health" == "healthy" ]]; then
        return 0
      fi
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

wait_for_http_ok() {
  local url="$1"
  local timeout="${2:-60}"
  local elapsed=0
  while (( elapsed < timeout )); do
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || echo "000")"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

http_get_full() {
  local url="$1"
  local body_file="$2"
  local hdr_file="$3"
  curl -sS -D "$hdr_file" -o "$body_file" -w '%{http_code}' "$url" 2>/dev/null || echo "000"
}

# 3. Clean start, build, and wait for healthy backend + Caddy HTTP/200
echo "Starting fresh Docker Compose stack (building images)..."
docker compose down -v >/dev/null 2>&1 || true
docker compose up -d --build

echo "Waiting for backend container health..."
if ! wait_for_backend_healthy 90; then
  echo "ERROR: backend did not become healthy within 90s." >&2
  docker compose logs --tail=40 backend >&2 || true
  exit 1
fi

echo "Waiting for http://localhost/health via Caddy..."
if ! wait_for_http_ok "http://localhost/health" 60; then
  echo "ERROR: http://localhost/health did not return HTTP 200 within 60s." >&2
  curl -sSI http://localhost/health >&2 || true
  docker compose logs --tail=40 caddy >&2 || true
  exit 1
fi

echo ""
echo "Running local Docker verification checks against http://localhost..."

# (a) GET /health = 200 and GET /ready = 200
HEALTH_CODE="$(http_get_full "http://localhost/health" "$TMP_DIR/health.json" "$TMP_DIR/health.hdr")"
READY_CODE="$(http_get_full "http://localhost/ready" "$TMP_DIR/ready.json" "$TMP_DIR/ready.hdr")"
if [[ "$HEALTH_CODE" == "200" && "$READY_CODE" == "200" ]] \
   && grep -q '"status"' "$TMP_DIR/health.json" \
   && grep -q '"ready"' "$TMP_DIR/ready.json"; then
  record_pass "a. health & ready" "GET /health=200, GET /ready=200"
else
  record_fail "a. health & ready" "GET /health=$HEALTH_CODE, GET /ready=$READY_CODE"
fi

# (b) GET / and deep SPA path /opportunities return React index.html
ROOT_CODE="$(http_get_full "http://localhost/" "$TMP_DIR/root.html" "$TMP_DIR/root.hdr")"
SPA_CODE="$(http_get_full "http://localhost/opportunities" "$TMP_DIR/spa.html" "$TMP_DIR/spa.hdr")"
if [[ "$ROOT_CODE" == "200" && "$SPA_CODE" == "200" ]] \
   && grep -qi 'id="root"' "$TMP_DIR/root.html" && grep -qi '<script' "$TMP_DIR/root.html" \
   && grep -qi 'id="root"' "$TMP_DIR/spa.html" && grep -qi '<script' "$TMP_DIR/spa.html"; then
  record_pass "b. SPA index & fallback" "GET /=200 and GET /opportunities=200 both serve index.html"
else
  record_fail "b. SPA index & fallback" "GET /=$ROOT_CODE, GET /opportunities=$SPA_CODE (missing root/script markers)"
fi

# (c) Static asset under /assets/ referenced by index.html returns 200 with sensible Content-Type
ASSET_PATH="$(python3 - "$TMP_DIR/root.html" <<'PY'
import re, sys
from pathlib import Path
html = Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore")
m = re.search(r'(?:src|href)=["\'](/assets/[^"\']+)["\']', html)
print(m.group(1) if m else "")
PY
)"
if [[ -n "$ASSET_PATH" ]]; then
  ASSET_CODE="$(http_get_full "http://localhost${ASSET_PATH}" "$TMP_DIR/asset.bin" "$TMP_DIR/asset.hdr")"
  ASSET_CT="$(grep -i '^content-type:' "$TMP_DIR/asset.hdr" | head -n 1 | tr -d '\r' | cut -d: -f2- | xargs || true)"
  if [[ "$ASSET_CODE" == "200" && "$ASSET_CT" =~ (javascript|css) ]]; then
    record_pass "c. static asset" "GET $ASSET_PATH=200 ($ASSET_CT)"
  else
    record_fail "c. static asset" "GET $ASSET_PATH=$ASSET_CODE (Content-Type: ${ASSET_CT:-missing})"
  fi
else
  record_fail "c. static asset" "No /assets/* reference found in index.html"
fi

# (d) GET /api/v1/opportunities returns JSON, not HTML
OPP_CODE="$(http_get_full "http://localhost/api/v1/opportunities" "$TMP_DIR/opp.json" "$TMP_DIR/opp.hdr")"
OPP_CT="$(grep -i '^content-type:' "$TMP_DIR/opp.hdr" | head -n 1 | tr -d '\r' | cut -d: -f2- | xargs || true)"
if [[ "$OPP_CODE" == "200" && "$OPP_CT" == *"application/json"* ]] && python3 - "$TMP_DIR/opp.json" <<'PY' >/dev/null 2>&1
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert isinstance(data, dict) and data.get("success") is True and "data" in data
PY
then
  record_pass "d. API JSON routing" "GET /api/v1/opportunities=200 ($OPP_CT)"
else
  record_fail "d. API JSON routing" "GET /api/v1/opportunities=$OPP_CODE ($OPP_CT)"
fi

# (e) Webhook smoke test through Caddy on port 80
if ./scripts/smoke_test.sh "http://localhost:80" "$WEBHOOK_SECRET" >"$TMP_DIR/smoke.out" 2>&1; then
  record_pass "e. webhook smoke test" "scripts/smoke_test.sh passed all 5 checks via Caddy"
else
  record_fail "e. webhook smoke test" "scripts/smoke_test.sh failed: $(tr '\n' '; ' < "$TMP_DIR/smoke.out")"
fi

# (f) Admin guard denies unauthenticated / wrong key calls through Caddy
RESET_NO_KEY="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "http://localhost/api/v1/demo/reset-core-recovery")"
RESET_BAD_KEY="$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H "X-API-Key: wrong_dummy_key" "http://localhost/api/v1/demo/reset-core-recovery")"
EVAL_NO_KEY="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "http://localhost/api/v1/opportunities/1/evaluate")"
if [[ "$RESET_NO_KEY" == "401" && "$RESET_BAD_KEY" == "401" && "$EVAL_NO_KEY" == "401" ]]; then
  record_pass "f. admin guard deny" "reset(no key)=401, reset(wrong key)=401, evaluate(no key)=401"
else
  record_fail "f. admin guard deny" "reset(no key)=$RESET_NO_KEY, reset(wrong key)=$RESET_BAD_KEY, evaluate(no key)=$EVAL_NO_KEY"
fi

# (g) Admin guard allows valid key: seed demo and confirm opportunities populated
SEED_CODE="$(curl -sS -o "$TMP_DIR/seed.json" -w '%{http_code}' -X POST -H "X-API-Key: $ADMIN_KEY" "http://localhost/api/v1/demo/seed-core-recovery")"
OPP_AFTER_SEED_CODE="$(http_get_full "http://localhost/api/v1/opportunities" "$TMP_DIR/opp_seeded.json" "$TMP_DIR/opp_seeded.hdr")"
SEEDED_COUNT="$(python3 - "$TMP_DIR/opp_seeded.json" <<'PY' 2>/dev/null || echo "0"
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
print(len(d.get("data", {}).get("items", [])))
PY
)"
if [[ "$SEED_CODE" == "200" && "$OPP_AFTER_SEED_CODE" == "200" && "$SEEDED_COUNT" -gt 0 ]]; then
  record_pass "g. admin guard allow & seed" "seed=200, opportunities returned $SEEDED_COUNT item(s)"
else
  record_fail "g. admin guard allow & seed" "seed=$SEED_CODE, opps=$OPP_AFTER_SEED_CODE, count=$SEEDED_COUNT"
fi

# (h) Persistence across backend container restart
docker compose restart backend >/dev/null
if wait_for_backend_healthy 90 && wait_for_http_ok "http://localhost/ready" 60; then
  OPP_AFTER_RESTART_CODE="$(http_get_full "http://localhost/api/v1/opportunities" "$TMP_DIR/opp_restart.json" "$TMP_DIR/opp_restart.hdr")"
  RESTART_COUNT="$(python3 - "$TMP_DIR/opp_restart.json" <<'PY' 2>/dev/null || echo "0"
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
print(len(d.get("data", {}).get("items", [])))
PY
)"
  if [[ "$OPP_AFTER_RESTART_CODE" == "200" && "$SEEDED_COUNT" -gt 0 && "$RESTART_COUNT" -ge "$SEEDED_COUNT" ]]; then
    record_pass "h. SQLite persistence" "after backend restart, opportunities still returned $RESTART_COUNT item(s)"
  else
    record_fail "h. SQLite persistence" "after restart code=$OPP_AFTER_RESTART_CODE, count=$RESTART_COUNT (expected >= $SEEDED_COUNT)"
  fi
else
  record_fail "h. SQLite persistence" "backend did not recover to healthy/ready after restart"
fi

# (i) Container hardening: non-root UID and backend port 8000 NOT published to host
BACKEND_UID="$(docker compose exec -T backend id -u | tr -d '\r\n' || echo "0")"
BACKEND_CID="$(docker compose ps -q backend)"
PUBLISHED_PORTS="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$BACKEND_CID" 2>/dev/null || echo "unknown")"
NET_PORT_8000="$(docker inspect --format '{{json (index .NetworkSettings.Ports "8000/tcp")}}' "$BACKEND_CID" 2>/dev/null || echo "unknown")"
HOST_PORT_8000="$(docker compose port backend 8000 2>/dev/null || true)"
if [[ "$BACKEND_UID" =~ ^[0-9]+$ && "$BACKEND_UID" -ne 0 ]] \
   && [[ -z "$HOST_PORT_8000" || "$HOST_PORT_8000" == ":0" ]] \
   && [[ "$PUBLISHED_PORTS" == "{}" || "$PUBLISHED_PORTS" == "null" ]] \
   && [[ "$NET_PORT_8000" == "null" ]]; then
  record_pass "i. container hardening" "backend uid=$BACKEND_UID (non-root), port 8000 internal-only (bindings=$PUBLISHED_PORTS)"
else
  record_fail "i. container hardening" "uid=$BACKEND_UID, port8000='${HOST_PORT_8000}', bindings=$PUBLISHED_PORTS, net8000=$NET_PORT_8000"
fi

# (j) Logging sanity: no SQL echo lines and no secret values leaked in backend logs
docker compose logs --no-color backend >"$TMP_DIR/backend.log" 2>&1 || true
LOG_ISSUES="$(WEBHOOK_SECRET="$WEBHOOK_SECRET" ADMIN_KEY="$ADMIN_KEY" python3 - "$TMP_DIR/backend.log" <<'PY'
import os, re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore")
issues = []
if os.environ["WEBHOOK_SECRET"] in text:
    issues.append("WEBHOOK_SECRET leaked in logs")
if os.environ["ADMIN_KEY"] in text:
    issues.append("ADMIN_KEY leaked in logs")
sql_patterns = [
    r"sqlalchemy\.engine\.Engine",
    r"\bSELECT\s+\w+",
    r"\bINSERT\s+INTO\b",
    r"\bCREATE\s+TABLE\b",
    r"\bPRAGMA\s+",
]
for pat in sql_patterns:
    if re.search(pat, text):
        issues.append(f"SQL echo pattern matched: {pat}")
        break
print("; ".join(issues))
PY
)"
if [[ -z "$LOG_ISSUES" ]]; then
  record_pass "j. logging sanity" "no SQL echo lines and no secrets in backend logs"
else
  record_fail "j. logging sanity" "$LOG_ISSUES"
fi

# Print summary table
echo ""
echo "============================================================================"
printf "%-30s | %-6s | %s\n" "CHECK" "RESULT" "DETAILS"
echo "----------------------------------------------------------------------------"
for idx in "${!CHECK_IDS[@]}"; do
  printf "%-30s | %-6s | %s\n" "${CHECK_IDS[$idx]}" "${CHECK_STATUS[$idx]}" "${CHECK_DETAIL[$idx]}"
done
echo "============================================================================"

if [[ "$FAILURES" -gt 0 ]]; then
  echo "SUMMARY: $FAILURES check(s) FAILED."
  exit 1
fi

echo "SUMMARY: All ${#CHECK_IDS[@]} checks PASSED."
