# Deploying RecoverIQ with Docker Compose & HTTPS

This guide describes how to deploy RecoverIQ on a single Linux VM (such as an AWS EC2 Ubuntu instance with 1–2 GB RAM) using Docker Compose, Caddy (automatic Let's Encrypt HTTPS), SQLite on a Docker volume, and a DuckDNS-style domain.

> **Test Mode Only:** RecoverIQ intentionally blocks Razorpay live keys (`rzp_live_*`). Only Razorpay Test Mode keys (`rzp_test_*`) or `simulation` mode are supported.

---

## 1. Prerequisites

- A Linux VM (e.g., Ubuntu 22.04/24.04 on EC2, 1–2 GB RAM) with:
  - Public IPv4 address (`<EC2_PUBLIC_IP>`)
  - Security Group / firewall allowing inbound **TCP 22** (SSH), **TCP 80** (HTTP / ACME challenge), and **TCP 443** (HTTPS). Do **not** open port `8000` publicly.
- Docker Engine and the Docker Compose plugin installed on the host.
- A domain or free dynamic DNS hostname (e.g., `<your-subdomain>.duckdns.org`) whose DNS `A` record points to `<EC2_PUBLIC_IP>`.

---

## 2. Configure DuckDNS (or Any DNS Provider)

1. Create a free subdomain at [duckdns.org](https://www.duckdns.org) (for example, `<your-subdomain>.duckdns.org`).
2. Set its IPv4 address to `<EC2_PUBLIC_IP>`.
3. Verify DNS propagation before starting Caddy so Let's Encrypt issuance succeeds:
   ```bash
   dig +short <your-subdomain>.duckdns.org
   ```

---

## 3. Clone & Create `.env.production`

On the server:

```bash
git clone <YOUR_REPO_URL> RazorpayRecoverIQ
cd RazorpayRecoverIQ
cp .env.production.example .env.production
chmod 600 .env.production
```

Generate a strong `ADMIN_API_KEY`:

```bash
openssl rand -hex 32
```

Edit `.env.production` and fill in your values (never commit this file):

- `APP_ENV=production`
- `APP_MODE=test` (or `simulation`)
- `LOG_LEVEL=INFO`
- `LOG_SQL_QUERIES=false`
- `RECOVERIQ_DB_URL=sqlite:////data/recoveriq.db`
- `PAYMENT_ADAPTER_MODE=razorpay_test` (or `simulation` / `rest_primary` / `mcp_primary`)
- `RAZORPAY_KEY_ID=rzp_test_<your_test_key_id>`
- `RAZORPAY_KEY_SECRET=<your_test_key_secret>`
- `RAZORPAY_WEBHOOK_SECRET=<your_webhook_secret>`
- `AI_PROVIDER=mock` (or `groq` / `gemini` with API key; **do not** run local Ollama on a 1–2 GB instance)
- `ADMIN_API_KEY=<generated_hex_key>`
- `DOMAIN=<your-subdomain>.duckdns.org`

---

## 4. Build & Start Services

```bash
docker compose up -d --build
```

Check container health and logs:

```bash
docker compose ps
docker compose logs -f caddy backend
```

Architecture inside Docker Compose:
- **`caddy`** listens on ports `80` and `443`, provisions TLS automatically for `{$DOMAIN}`, serves the static React SPA (`frontend/dist`), and reverse-proxies `/api/*`, `/health`, `/ready`, and `/webhooks/*` to `backend:8000` on the internal Compose network.
- **`backend`** runs a single Uvicorn worker (`--workers 1`) as a non-root user, storing SQLite at `/data/recoveriq.db` on the named volume `recoveriq_data`.

---

## 5. Local Verification

Before deploying to EC2, verify the full Docker Compose + Caddy stack locally with a single command (uses temporary dummy secrets, backs up/restores any existing `.env.production`, tests all HTTP/SPA/API/webhook/auth/persistence/hardening checks through Caddy on `http://localhost`, and cleans up with `docker compose down -v`):

```bash
./scripts/local_docker_check.sh
```

---

## 6. Run the Smoke Test on EC2

Verify `/health`, `/ready`, HMAC-SHA256 webhook ingestion, idempotent duplicate handling, and tampered-payload rejection:

```bash
./scripts/smoke_test.sh https://<your-subdomain>.duckdns.org "<your_webhook_secret>"
```

All 5 checks should print `PASS`.

---

## 7. Configure Razorpay Test Mode Webhook

1. Open the **Razorpay Dashboard** and switch to **Test Mode**.
2. Go to **Account & Settings → Webhooks → Add New Webhook**.
3. Set:
   - **Webhook URL:** `https://<your-subdomain>.duckdns.org/webhooks/razorpay`
   - **Secret:** the exact same value as `RAZORPAY_WEBHOOK_SECRET` in `.env.production`
   - **Active Events:** `payment.failed`, `payment.captured`, `payment.authorized`, `payment_link.paid`, `payment_link.expired`, `order.paid`
4. Save the webhook and confirm deliveries succeed with HTTP `200`.

---

## 8. Using the Admin UI

- Read-only views (Command Center, Opportunities, Evaluation history, Reliability status) load immediately at `https://<your-subdomain>.duckdns.org` without an admin key.
- Protected mutating actions (Execute Recovery, Seed/Reset Simulation, Run Evaluation, Trigger Failure Demo, Execute Readiness) require the `X-API-Key` header.
- Enter your `ADMIN_API_KEY` into the **Admin key** field in the top-right header bar (stored in browser `sessionStorage` for the current tab only).

---

## 9. Persistence & Maintenance

- **SQLite data:** stored in Docker volume `recoveriq_data` (`/data/recoveriq.db`). Survives `docker compose restart` and `docker compose down && docker compose up -d` (avoid `docker compose down -v`, which deletes volumes).
- **Caddy certificates:** stored in `caddy_data` and `caddy_config`.
- **Updating:**
  ```bash
  git pull
  docker compose up -d --build
  ```
