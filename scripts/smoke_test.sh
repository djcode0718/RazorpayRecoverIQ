#!/usr/bin/env bash
set -euo pipefail

# RecoverIQ End-to-End HTTP & Webhook Smoke Test
# Usage:
#   ./scripts/smoke_test.sh <BASE_URL> <WEBHOOK_SECRET>
#   BASE_URL=https://example.duckdns.org WEBHOOK_SECRET=... ./scripts/smoke_test.sh

BASE_URL="${1:-${BASE_URL:-}}"
WEBHOOK_SECRET="${2:-${WEBHOOK_SECRET:-}}"

if [[ -z "$BASE_URL" || -z "$WEBHOOK_SECRET" ]]; then
  echo "Usage: $0 <BASE_URL> <WEBHOOK_SECRET>" >&2
  echo "Example: $0 http://localhost:80 replace_with_webhook_secret" >&2
  exit 2
fi

BASE_URL="${BASE_URL%/}"

for bin in curl openssl awk; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "FAIL: required command '$bin' not found" >&2
    exit 1
  fi
done

FAILURES=0

pass() {
  echo "PASS: $1"
}

fail() {
  echo "FAIL: $1"
  FAILURES=$((FAILURES + 1))
}

# Helper to perform HTTP request and capture status code + body safely
http_request() {
  local method="$1"
  local url="$2"
  shift 2
  local tmp_body
  tmp_body="$(mktemp)"
  local status
  status="$(curl -sS -o "$tmp_body" -w '%{http_code}' -X "$method" "$url" "$@")"
  RESP_STATUS="$status"
  RESP_BODY="$(cat "$tmp_body")"
  rm -f "$tmp_body"
}

# 1. GET /health
http_request GET "$BASE_URL/health"
if [[ "$RESP_STATUS" == "200" && "$RESP_BODY" == *'"status"'*'"ok"'* ]]; then
  pass "GET /health returned HTTP 200 (status=ok)"
else
  fail "GET /health expected HTTP 200 with status=ok, got HTTP $RESP_STATUS ($RESP_BODY)"
fi

# 2. GET /ready
http_request GET "$BASE_URL/ready"
if [[ "$RESP_STATUS" == "200" && "$RESP_BODY" == *'"status"'*'"ready"'* ]]; then
  pass "GET /ready returned HTTP 200 (status=ready)"
else
  fail "GET /ready expected HTTP 200 with status=ready, got HTTP $RESP_STATUS ($RESP_BODY)"
fi

# 3. Signed Razorpay-style payment.failed webhook (shape from backend/tests/test_webhook_ingestion_idempotency.py)
NOW_TS="$(date +%s)"
EVENT_ID="evt_smoke_${NOW_TS}_$$"
PAYMENT_ID="pay_smoke_${NOW_TS}_$$"

RAW_PAYLOAD="{\"id\":\"${EVENT_ID}\",\"event\":\"payment.failed\",\"account_id\":\"acc_test_001\",\"created_at\":${NOW_TS},\"payload\":{\"payment\":{\"entity\":{\"id\":\"${PAYMENT_ID}\",\"order_id\":\"order_test_001\",\"amount\":749900,\"currency\":\"INR\",\"method\":\"card\",\"captured\":false,\"error_code\":\"BAD_REQUEST_ERROR\",\"error_description\":\"Card declined\",\"error_source\":\"gateway\",\"error_step\":\"payment_authentication\",\"error_reason\":\"issuer_declined\"}}}}"

SIGNATURE="$(printf '%s' "$RAW_PAYLOAD" | openssl dgst -sha256 -hmac "$WEBHOOK_SECRET" -hex | awk '{print $NF}')"

http_request POST "$BASE_URL/webhooks/razorpay" \
  -H "Content-Type: application/json" \
  -H "x-razorpay-signature: $SIGNATURE" \
  -H "x-razorpay-event-id: $EVENT_ID" \
  --data-binary "$RAW_PAYLOAD"

if [[ "$RESP_STATUS" == "200" && "$RESP_BODY" == *'"acknowledged":true'* && "$RESP_BODY" == *'"duplicate":false'* ]]; then
  pass "POST /webhooks/razorpay accepted valid signed event ($EVENT_ID, duplicate=false)"
else
  fail "POST /webhooks/razorpay valid signed event expected HTTP 200 duplicate=false, got HTTP $RESP_STATUS ($RESP_BODY)"
fi

# 4. Duplicate delivery of the exact same event
http_request POST "$BASE_URL/webhooks/razorpay" \
  -H "Content-Type: application/json" \
  -H "x-razorpay-signature: $SIGNATURE" \
  -H "x-razorpay-event-id: $EVENT_ID" \
  --data-binary "$RAW_PAYLOAD"

if [[ "$RESP_STATUS" == "200" && "$RESP_BODY" == *'"acknowledged":true'* && "$RESP_BODY" == *'"duplicate":true'* ]]; then
  pass "POST /webhooks/razorpay handled duplicate event idempotently ($EVENT_ID, duplicate=true)"
else
  fail "POST /webhooks/razorpay duplicate expected HTTP 200 duplicate=true, got HTTP $RESP_STATUS ($RESP_BODY)"
fi

# 5. Tampered body with an invalid signature for the modified bytes must be rejected with HTTP 401
TAMPERED_EVENT_ID="${EVENT_ID}_tampered"
TAMPERED_BASE="{\"id\":\"${TAMPERED_EVENT_ID}\",\"event\":\"payment.failed\",\"account_id\":\"acc_test_001\",\"created_at\":${NOW_TS},\"payload\":{\"payment\":{\"entity\":{\"id\":\"${PAYMENT_ID}\",\"order_id\":\"order_test_001\",\"amount\":749900,\"currency\":\"INR\",\"method\":\"card\",\"captured\":false,\"error_code\":\"BAD_REQUEST_ERROR\",\"error_description\":\"Card declined\",\"error_source\":\"gateway\",\"error_step\":\"payment_authentication\",\"error_reason\":\"issuer_declined\"}}}}"
TAMPERED_SIG="$(printf '%s' "$TAMPERED_BASE" | openssl dgst -sha256 -hmac "$WEBHOOK_SECRET" -hex | awk '{print $NF}')"
TAMPERED_PAYLOAD="${TAMPERED_BASE/749900/999900}"

http_request POST "$BASE_URL/webhooks/razorpay" \
  -H "Content-Type: application/json" \
  -H "x-razorpay-signature: $TAMPERED_SIG" \
  -H "x-razorpay-event-id: $TAMPERED_EVENT_ID" \
  --data-binary "$TAMPERED_PAYLOAD"

if [[ "$RESP_STATUS" == "401" && "$RESP_BODY" == *'"INVALID_SIGNATURE"'* ]]; then
  pass "POST /webhooks/razorpay rejected tampered payload with HTTP 401 (INVALID_SIGNATURE)"
else
  fail "POST /webhooks/razorpay tampered payload expected HTTP 401 INVALID_SIGNATURE, got HTTP $RESP_STATUS ($RESP_BODY)"
fi

if [[ "$FAILURES" -gt 0 ]]; then
  echo "Smoke test finished with $FAILURES failure(s)."
  exit 1
fi

echo "All 5 smoke checks passed."
