# Self-Hosting (Home Server)

Moves the app off Railway onto a home server running plain Docker. The stack is defined in `docker-compose.yml`:

| Service       | What it is                                                        |
|---------------|-------------------------------------------------------------------|
| `mysql`       | MySQL 8.4, data on the `mysql-data` named volume                   |
| `app`         | The existing `Dockerfile` (Node + Chromium for the scraper), port 3000 |
| `cloudflared` | Cloudflare Tunnel for public HTTPS — only runs with `--profile tunnel` |

Helper scripts:
- `scripts/backup-db.sh` — gzipped `mysqldump` into `./backups/`, keeps 14 days
- `scripts/deploy.sh` — `git pull` + rebuild + restart

---

## 1. Prerequisites

- Docker Engine with the Compose plugin (`docker compose version`)
- Git access to this repo from the server
- For public access: a domain on Cloudflare (free plan is fine)

## 2. Clone and configure

```bash
git clone <repo-url> carter_badge_tracker
cd carter_badge_tracker
cp .env.example .env
```

Fill in `.env`. **Copy these values from the Railway service variables exactly:**

| Variable                                  | Why it must match                                              |
|-------------------------------------------|----------------------------------------------------------------|
| `ENCRYPTION_KEY`                          | Stored Three Rivers credentials are encrypted with it. A new key = credentials can't be decrypted (you'd have to re-enter them). |
| `JWT_SECRET`                              | Keeps existing login sessions valid (optional, but avoids re-login) |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`| Same OAuth app; just add a new redirect URI (step 6)           |
| `ALLOWED_EMAILS`                          | Who can log in                                                 |
| `OPENWEATHER_API_KEY`                     | Weather sync                                                   |

Add these new ones:

```bash
MYSQL_PASSWORD=<openssl rand -hex 24>
MYSQL_ROOT_PASSWORD=<openssl rand -hex 24>
TUNNEL_TOKEN=<from step 5>
```

Use hex passwords — `MYSQL_PASSWORD` is embedded in a URL, so special characters would break it.

Notes:
- `DATABASE_URL`, `NODE_ENV` and `PORT` in `.env` are **ignored** — compose sets them. In particular `NODE_ENV` is forced to `production`, because `development` turns on the mock-admin auth bypass.
- `MOCK` is not used by the server; it can be dropped.
- `.env` is gitignored. Keep a copy somewhere safe (password manager) — losing `ENCRYPTION_KEY` means re-entering the Three Rivers credentials.

## 3. Dump the Railway database

There is **no existing dump** of this database — take one before anything else.

In Railway, open the MySQL service → *Variables* → `MYSQL_PUBLIC_URL` (enable public networking / TCP proxy if it isn't on). It looks like `mysql://root:PASS@HOST.proxy.rlwy.net:PORT/railway`.

From the server (no local MySQL client needed):

```bash
mkdir -p backups
docker run --rm mysql:8.4 mysqldump \
  -h HOST.proxy.rlwy.net -P PORT -uroot -p'PASS' \
  --single-transaction --routines --triggers --no-tablespaces --set-gtid-purged=OFF \
  railway | gzip > backups/railway-$(date +%F).sql.gz

# sanity check: should list CREATE TABLE for badge_ins, seasons, etc.
gzip -dc backups/railway-*.sql.gz | grep 'CREATE TABLE'
```

Also copy this dump off the server (NAS / cloud drive) — it's the only copy of the Railway data until the cutover is verified. `backups/` and `*.sql.gz` are gitignored; never commit a dump.

> Timing: the scraper is currently broken (Three Rivers changed their reservation system), so Railway isn't receiving new data. Manual entries are the only writes — don't add any between the dump and the cutover.

## 4. Start MySQL and import

```bash
docker compose up -d mysql
docker compose ps            # wait until mysql shows "healthy"

gzip -dc backups/railway-YYYY-MM-DD.sql.gz \
  | docker compose exec -T mysql sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" tracker'
```

The dump includes the schema and Drizzle's migration table, so no separate migration step is needed.

Compare row counts against Railway:

```bash
docker compose exec mysql sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" tracker -e "
  SELECT \"badge_ins\" t, COUNT(*) FROM badge_ins UNION ALL
  SELECT \"seasons\", COUNT(*) FROM seasons UNION ALL
  SELECT \"users\", COUNT(*) FROM users UNION ALL
  SELECT \"admin_credentials\", COUNT(*) FROM admin_credentials UNION ALL
  SELECT \"weather_cache\", COUNT(*) FROM weather_cache;"'
```

## 5. Start the app (local test)

```bash
docker compose up -d --build app
docker compose logs -f app
```

It's bound to `127.0.0.1:3000` on the server. Google login won't work over a bare IP, so just confirm it starts cleanly and connects to the DB (no `[Database]` errors in the logs). To check it from another machine: `ssh -L 3000:localhost:3000 <server>` then open http://localhost:3000.

The app connects to MySQL with TLS (`ssl: { rejectUnauthorized: false }` in `server/db.ts`). MySQL 8.4 auto-generates a self-signed cert, so this works without changes.

## 6. Public HTTPS via Cloudflare Tunnel

No router port-forwarding needed; Cloudflare handles the certificate.

1. Cloudflare dashboard → *Zero Trust* → *Networks* → *Tunnels* → **Create a tunnel** (type: Cloudflared). Name it e.g. `badge-tracker`.
2. Copy the token from the install command into `.env` as `TUNNEL_TOKEN`.
3. Add a **public hostname**: e.g. `badges.yourdomain.com` → Service `HTTP` → URL `app:3000`.
4. Start it:
   ```bash
   docker compose --profile tunnel up -d
   ```
5. **Google Cloud Console** → *APIs & Services* → *Credentials* → the OAuth client → add authorized redirect URI:
   `https://badges.yourdomain.com/api/oauth/callback`
   (Keep the Railway one until cutover is done.)

The app already sets `trust proxy` and builds the callback URL from the request host/protocol, so no code change is needed.

Alternative if it should never be public: skip the tunnel and use Tailscale (`tailscale serve` for HTTPS on the tailnet). Downside: public Rewind share links won't be possible.

## 7. Backups

Nightly cron on the server (`crontab -e`):

```cron
30 3 * * * cd /path/to/carter_badge_tracker && scripts/backup-db.sh >> backups/backup.log 2>&1
```

Then get them **off the server** — e.g. a second cron line that rsyncs `backups/` to a NAS or uses `rclone copy` to a cloud drive. A backup on the same disk as the database doesn't protect against disk failure.

Test a restore once (into a scratch container) so you know the dumps are good:

```bash
docker run -d --name restore-test -e MYSQL_ROOT_PASSWORD=x -e MYSQL_DATABASE=t mysql:8.4
sleep 30
gzip -dc "$(ls -t backups/tracker-*.sql.gz | head -1)" | docker exec -i restore-test mysql -uroot -px t
docker exec restore-test mysql -uroot -px t -e 'SELECT COUNT(*) FROM badge_ins'
docker rm -f restore-test
```

## 8. Deploys

Railway deploys on push to `main`; that stops once Railway is gone. On the server:

```bash
scripts/deploy.sh
```

(`git pull --ff-only`, rebuild, restart, prune old images.) Can be automated later with a GitHub Action → registry → Watchtower, but manual is fine for a hobby app.

## 9. Cutover checklist

- [ ] Railway dump taken and copied off-server
- [ ] Import done, row counts match Railway
- [ ] Log in via the tunnel URL with Google
- [ ] Dashboard shows last season's totals; Rewind loads
- [ ] Admin page shows the stored Three Rivers credentials (proves `ENCRYPTION_KEY` matches)
- [ ] Weather sync works
- [ ] Nightly backup ran and was copied off-server
- [ ] Run both in parallel a few days, then delete the Railway service and remove its redirect URI from Google Cloud Console
- [ ] Update the "Production" section of `README.md`

## Later: scheduled scraping

Today scrapes only happen when an admin opens the app (`triggerAutoSync`) or clicks the manual button. On the home server a cron job can drive a daily scrape instead — worth adding once the scraper is updated for the new Three Rivers reservation system.
