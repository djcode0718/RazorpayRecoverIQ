import hashlib
import hmac
import json
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.config import get_settings
from app.db import init_db, reset_db_runtime
from app.main import create_app


def _build_client(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    *,
    app_env: str = "production",
    admin_api_key: str = "",
    webhook_secret: str = "test_webhook_secret_guard",
) -> TestClient:
    db_file = tmp_path / "admin_guard.db"
    monkeypatch.setenv("RECOVERIQ_DB_URL", f"sqlite:///{db_file}")
    monkeypatch.setenv("APP_ENV", app_env)
    monkeypatch.setenv("APP_MODE", "simulation")
    monkeypatch.setenv("PAYMENT_ADAPTER_MODE", "simulation")
    monkeypatch.setenv("ADMIN_API_KEY", admin_api_key)
    monkeypatch.setenv("RAZORPAY_WEBHOOK_SECRET", webhook_secret)
    get_settings.cache_clear()
    reset_db_runtime()
    init_db()
    return TestClient(create_app())


PROTECTED_ROUTES: list[tuple[str, dict | None]] = [
    ("/api/v1/demo/reset-core-recovery", None),
    ("/api/v1/demo/seed-core-recovery", None),
    ("/api/v1/failure-demos/trigger", {"scenario_id": "opportunity_not_found"}),
    (
        "/api/v1/evaluation/run",
        {"dataset_version": "guard_v1", "split": "TEST", "generation_seed": 7, "total_cases": 10},
    ),
    ("/api/v1/opportunities/999999/evaluate", None),
    ("/api/v1/opportunities/999999/execute", None),
]


def test_admin_guard_denies_missing_and_wrong_key(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    client = _build_client(tmp_path, monkeypatch, app_env="production", admin_api_key="super_secret_admin_key")

    for path, body in PROTECTED_ROUTES:
        no_key = client.post(path, json=body)
        assert no_key.status_code == 401, f"Expected 401 without key on {path}, got {no_key.status_code}"
        assert no_key.json()["error"]["code"] == "UNAUTHORIZED"

        wrong_key = client.post(path, json=body, headers={"X-API-Key": "wrong_key"})
        assert wrong_key.status_code == 401, f"Expected 401 with wrong key on {path}, got {wrong_key.status_code}"
        assert wrong_key.json()["error"]["code"] == "UNAUTHORIZED"


def test_admin_guard_allows_valid_key(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    key = "valid_admin_key_12345"
    client = _build_client(tmp_path, monkeypatch, app_env="production", admin_api_key=key)
    headers = {"X-API-Key": key}

    seed_resp = client.post("/api/v1/demo/seed-core-recovery", headers=headers)
    assert seed_resp.status_code == 200
    assert seed_resp.json()["success"] is True

    reset_resp = client.post("/api/v1/demo/reset-core-recovery", headers=headers)
    assert reset_resp.status_code == 200
    assert reset_resp.json()["success"] is True

    demo_resp = client.post(
        "/api/v1/failure-demos/trigger",
        json={"scenario_id": "opportunity_not_found"},
        headers=headers,
    )
    assert demo_resp.status_code == 404
    assert demo_resp.json()["error"]["code"] == "OPPORTUNITY_NOT_FOUND"

    eval_resp = client.post(
        "/api/v1/evaluation/run",
        json={"dataset_version": "guard_v1", "split": "TEST", "generation_seed": 7, "total_cases": 10},
        headers=headers,
    )
    assert eval_resp.status_code == 200
    assert eval_resp.json()["success"] is True

    exec_resp = client.post("/api/v1/opportunities/999999/execute", headers=headers)
    assert exec_resp.status_code == 404
    assert exec_resp.json()["error"]["code"] == "OPPORTUNITY_NOT_FOUND"


def test_admin_guard_protects_opportunity_evaluate_end_to_end(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    key = "eval_guard_admin_key_999"
    client = _build_client(tmp_path, monkeypatch, app_env="production", admin_api_key=key)
    headers = {"X-API-Key": key}

    # Seed an opportunity so /evaluate exercises the real handler path on valid auth
    seed_resp = client.post("/api/v1/demo/seed-core-recovery", headers=headers)
    assert seed_resp.status_code == 200
    opp_list = client.get("/api/v1/opportunities").json()["data"]["items"]
    assert len(opp_list) > 0
    opp_id = opp_list[0]["id"]

    # No key -> 401
    no_key = client.post(f"/api/v1/opportunities/{opp_id}/evaluate")
    assert no_key.status_code == 401
    assert no_key.json()["error"]["code"] == "UNAUTHORIZED"

    # Wrong key -> 401
    wrong_key = client.post(f"/api/v1/opportunities/{opp_id}/evaluate", headers={"X-API-Key": "wrong_key"})
    assert wrong_key.status_code == 401
    assert wrong_key.json()["error"]["code"] == "UNAUTHORIZED"

    # Correct key -> 200 with evaluation result
    ok_resp = client.post(f"/api/v1/opportunities/{opp_id}/evaluate", headers=headers)
    assert ok_resp.status_code == 200
    body = ok_resp.json()
    assert body["success"] is True
    assert body["data"]["opportunity_id"] == opp_id
    assert body["data"]["decision_id"] is not None
    assert body["data"]["policy_evaluation_id"] is not None


def test_admin_guard_fails_closed_in_production_without_configured_key(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    client = _build_client(tmp_path, monkeypatch, app_env="production", admin_api_key="")

    for path, body in PROTECTED_ROUTES:
        resp = client.post(path, json=body)
        assert resp.status_code == 403, f"Expected 403 fail-closed on {path}, got {resp.status_code}"
        assert resp.json()["error"]["code"] == "FORBIDDEN"

        resp_with_header = client.post(path, json=body, headers={"X-API-Key": "anything"})
        assert resp_with_header.status_code == 403


def test_public_read_and_webhook_routes_remain_open_without_admin_key(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    webhook_secret = "webhook_hmac_secret_open_test"
    client = _build_client(
        tmp_path,
        monkeypatch,
        app_env="production",
        admin_api_key="strict_admin_key",
        webhook_secret=webhook_secret,
    )

    assert client.get("/health").status_code == 200
    assert client.get("/ready").status_code == 200
    assert client.get("/api/v1/dashboard/summary").status_code == 200
    assert client.get("/api/v1/opportunities").status_code == 200

    payload = {
        "id": "evt_guard_webhook_open_1",
        "event": "payment.failed",
        "account_id": "acc_test_guard",
        "created_at": 1700000100,
        "payload": {
            "payment": {
                "entity": {
                    "id": "pay_guard_open_1",
                    "order_id": "order_guard_open_1",
                    "amount": 250000,
                    "currency": "INR",
                    "status": "failed",
                    "method": "upi",
                    "captured": False,
                    "error_code": "GATEWAY_ERROR",
                    "error_description": "Upstream timeout",
                    "error_source": "bank",
                    "error_step": "payment_processing",
                    "error_reason": "gateway_timeout",
                }
            }
        },
    }
    raw_body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    sig = hmac.new(webhook_secret.encode("utf-8"), raw_body, hashlib.sha256).hexdigest()

    wh_resp = client.post(
        "/webhooks/razorpay",
        content=raw_body,
        headers={
            "content-type": "application/json",
            "x-razorpay-signature": sig,
            "x-razorpay-event-id": payload["id"],
        },
    )
    assert wh_resp.status_code == 200
    assert wh_resp.json()["data"]["acknowledged"] is True
