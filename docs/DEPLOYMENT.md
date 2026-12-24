# Production deployment (DigitalOcean)

Production runs on a DigitalOcean droplet. Merges into `main` deploy automatically through
[`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) after the same quality gates as CI
(lint, format, typecheck, tests, Prisma drift check, build). Staging stays on Railway from `develop`
(see the README).

The droplet already hosts other Node apps on **system Node 20**. Metropolitan requires **Node 22**
and must use a side-by-side Node 22 binary (nvm under the `deploy` user). Do not change
`/usr/bin/node`.

| Item            | Production value                                    |
| --------------- | --------------------------------------------------- |
| Process manager | PM2 (`pm2-deploy.service`, user `deploy`)           |
| App directory   | `/var/www/prod/metropolitan-backend`                |
| Process name    | `metropolitan-backend` (`ecosystem.config.cjs`)     |
| Bind            | `HOST=127.0.0.1`, `PORT=8401` (Nginx reverse proxy) |
| Database        | local PostgreSQL 16, e.g. `metropolitan_prod`       |
| Rate limiting   | in-memory; **one** PM2 fork instance only           |

GitHub Actions never stores the droplet IP, SSH user, or keys in the repository. Those values live
only in GitHub Secrets.

## GitHub Secrets

Repository → **Settings → Secrets and variables → Actions**:

| Secret               | Required | Purpose                                                                 |
| -------------------- | -------- | ----------------------------------------------------------------------- |
| `DO_SSH_HOST`        | yes      | Droplet hostname or IP                                                  |
| `DO_SSH_USER`        | yes      | SSH user (`deploy`)                                                     |
| `DO_SSH_PORT`        | no       | SSH port; defaults to `22`                                              |
| `DO_SSH_PRIVATE_KEY` | yes      | Dedicated deploy private key (full PEM, including begin/end lines)      |
| `DO_DEPLOY_PATH`     | yes      | App checkout path (`/var/www/prod/metropolitan-backend`)                |
| `DO_SSH_KNOWN_HOSTS` | no       | Pinned `known_hosts` lines; if omitted, the workflow runs `ssh-keyscan` |
| `PROD_HEALTH_URL`    | no       | Public base URL or full `/api/v1/health` URL for a post-deploy check    |

Create a dedicated key pair (do not reuse a personal key):

```bash
ssh-keygen -t ed25519 -f ./metro-do-deploy -C "github-actions-metropolitan-backend" -N ""
```

1. Append `metro-do-deploy.pub` to `~deploy/.ssh/authorized_keys` on the droplet.
2. Store the **private** key in `DO_SSH_PRIVATE_KEY`.
3. Optionally pin the host key:

```bash
ssh-keyscan -p 22 -H "$DROPLET_HOST"
```

Paste the output into `DO_SSH_KNOWN_HOSTS`. Delete the local key files after the secrets are saved.

## One-time droplet setup

Run as `deploy` unless noted. Leave system Node 20 and the other PM2 apps untouched.

### Node 22 (side by side)

```bash
curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
export NVM_DIR="$HOME/.nvm"
. "$NVM_DIR/nvm.sh"
nvm install 22
nvm alias default 22   # optional; the deploy script still calls `nvm use 22`
node -v                # must print v22.12 or newer
```

Confirm `/usr/bin/node -v` is still v20 for the other apps.

### App checkout, database, environment

```bash
sudo mkdir -p /var/www/prod
sudo chown deploy:deploy /var/www/prod
git clone --branch main https://github.com/teamSkyhit/metropolitan-backend.git /var/www/prod/metropolitan-backend
cd /var/www/prod/metropolitan-backend
```

Create a dedicated database role and database (as a Postgres admin):

```sql
CREATE USER metropolitan WITH PASSWORD '...';
CREATE DATABASE metropolitan_prod OWNER metropolitan;
```

PostgreSQL on this droplet has `max_connections=60`. Cap Prisma's pool in `DATABASE_URL`:

```
postgresql://metropolitan:PASSWORD@127.0.0.1:5432/metropolitan_prod?schema=public&connection_limit=10
```

Copy `.env.example` to `.env` and set at least:

| Variable                    | Production value                              |
| --------------------------- | --------------------------------------------- |
| `NODE_ENV`                  | `production`                                  |
| `APP_ENV`                   | `production`                                  |
| `HOST`                      | `127.0.0.1`                                   |
| `PORT`                      | `8401`                                        |
| `TRUST_PROXY`               | `1` (Nginx)                                   |
| `DATABASE_URL`              | local Postgres URL with `connection_limit=10` |
| `JWT_ACCESS_SECRET`         | unique 32+ character secret                   |
| `CORS_ORIGINS`              | exact CRM origin(s), no `*`                   |
| `PUBLIC_CORS_ORIGINS`       | exact website origin(s), no `*`               |
| `CAPTCHA_PROVIDER`          | `turnstile`, `recaptcha`, or `hcaptcha`       |
| `CAPTCHA_SECRET_KEY`        | provider secret                               |
| `CAPTCHA_ALLOWED_HOSTNAMES` | website hostname(s)                           |
| `STORAGE_DRIVER`            | `s3` (recommended) or `local`                 |

`APP_ENV=production` disables Swagger. Keep `.env` untracked (`chmod 600 .env`).

Then, still with Node 22 on `PATH`:

```bash
nvm use 22
npm ci
npm run build
npm run db:deploy
# Fresh database only. Requires SEED_SUPER_ADMIN_EMAIL / SEED_SUPER_ADMIN_PASSWORD.
npm run db:seed
pm2 start ecosystem.config.cjs
pm2 save
```

Remove `SEED_SUPER_ADMIN_PASSWORD` from `.env` after the Super Admin exists. Routine deploys run
`npm run db:deploy` only; they never run `db:seed`.

### Nginx

Proxy the public API hostname to `http://127.0.0.1:8401`. TLS stays on Nginx (Certbot). Example
location block:

```nginx
location / {
  proxy_pass http://127.0.0.1:8401;
  proxy_http_version 1.1;
  proxy_set_header Host $host;
  proxy_set_header X-Real-IP $remote_addr;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $scheme;
}
```

## What a deploy does

On `push` to `main` or **workflow_dispatch** (from `main` only):

1. Re-run lint, format, typecheck, tests, Prisma check, and build. Deploy starts only if they pass.
2. SSH to the droplet with the secrets above (`concurrency: production-deploy`, no overlapping deploys).
3. Load nvm / Node 22. The script refuses to continue on Node 20.
4. Fetch `origin/main` and hard-reset tracked files to the workflow SHA. Untracked files (`.env`,
   `uploads/`) are left alone.
5. `npm ci` and `npm run build`.
6. `pg_dump` into `/var/backups/pg` (owned by `deploy`), then `npm run db:deploy`. A failed backup
   or migration fails the workflow **before** PM2 reload.
7. `pm2 startOrReload ecosystem.config.cjs` for `metropolitan-backend` only.
8. Retry `GET /api/v1/health` on the local `PORT`. If `PROD_HEALTH_URL` is set, check that URL too.
9. On success, write the deployed SHA to untracked `.last-good-sha`. If the health check fails after
   PM2 reload, automatically roll the **code** back to the previous SHA (see below). The workflow
   still fails.

`ecosystem.config.cjs` sets `instances: 1` and `exec_mode: 'fork'` because rate limits are stored
in memory. It also sets PM2 `interpreter` to Node 22 (`NODE_BIN` or the newest nvm v22 install).

## Rollback

Code rollback and database restore are separate. A failed health check or a manual rollback puts
the previous application build back. It does **not** undo Prisma migrations or restore Postgres.

### Automatic code rollback

If `/api/v1/health` fails after `reload_pm2`, and the previous SHA differs from the deploy SHA and
PM2 was already running `metropolitan-backend`, `scripts/deploy-production.sh`:

1. Logs the pre-migration dump path under `/var/backups/pg/`.
2. `git reset --hard` to the previous SHA, then `npm ci`, `npm run build`, and PM2 reload.
3. Re-runs the local health check and logs whether that code rollback succeeded.
4. Exits non-zero so GitHub Actions marks the deploy as failed.

The first deploy on a fresh droplet skips automatic rollback because there is no previously running
PM2 app.

### Manual code rollback (GitHub Actions)

Actions → **Rollback production** → **Run workflow**.

| Input        | Meaning                                                                            |
| ------------ | ---------------------------------------------------------------------------------- |
| `target_ref` | Optional commit SHA or tag on `main`. If empty, the droplet uses `.last-good-sha`. |

The workflow shares the `production-deploy` concurrency group, so it never overlaps a deploy. Over
SSH it loads Node 22, checks out the target, runs `npm ci && npm run build`, reloads PM2, and
retries `/api/v1/health` (plus `PROD_HEALTH_URL` when set). It does not run `db:deploy` or
`db:seed`.

If the bad release applied a migration the previous code cannot run against, code rollback is not
enough. Restore the database from the pre-migration dump.

### Manual database restore

Use this only when a migration itself must be undone. Restoring a dump **overwrites writes that
landed after the dump**.

1. Pick the dump logged by the failed deploy, or list recent files:

```bash
ls -1t /var/backups/pg/metropolitan-backend-*.dump
```

2. Stop the API, restore, and start it again as `deploy` with Node 22 on `PATH`:

```bash
cd /var/www/prod/metropolitan-backend   # or $DO_DEPLOY_PATH
nvm use 22
pm2 stop metropolitan-backend

# DATABASE_URL lives in .env. Strip Prisma query params before pg_restore.
set -a
. ./.env
set +a
DUMP_URL="${DATABASE_URL%%\?*}"
pg_restore --clean --if-exists --no-owner --dbname="$DUMP_URL" \
  /var/backups/pg/metropolitan-backend-YYYYMMDDTHHMMSSZ.dump

pm2 start ecosystem.config.cjs
pm2 save
curl -fsS "http://127.0.0.1:${PORT:-8401}/api/v1/health"
```

3. Confirm the running code SHA matches the schema you restored (`git rev-parse HEAD`). If you
   restored an older dump, also roll the code back to the matching release.

## Protect `main` and release

`main` is production. Do not push to it directly.

1. Land work on `develop` through pull requests (staging / Railway).
2. Open a release PR `develop → main` titled `release: vX.Y.Z`, listing migrations and env changes.
3. Require CI and at least one approving review on `main`. Restrict who can merge.
4. After merge, this workflow deploys that `main` commit. Tag `vX.Y.Z` after a healthy deploy.
5. Hotfixes: branch from `main`, PR into `main`, then merge `main` back into `develop`.

In GitHub: **Settings → Branches → Add rule** for `main` (and `develop`): require a pull request,
require the CI status check, and block force pushes.
