#!/usr/bin/env bash
# Production deploy for the DigitalOcean droplet. Invoked over SSH by
# .github/workflows/deploy.yml. Safe to re-run. Does not touch untracked files
# such as .env or uploads/, and does not run db:seed.
set -euo pipefail
shopt -s nullglob

DEPLOY_PATH="${DEPLOY_PATH:?DEPLOY_PATH is required}"
DEPLOY_SHA="${DEPLOY_SHA:?DEPLOY_SHA is required}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/pg}"
BACKUP_KEEP="${BACKUP_KEEP:-14}"
HEALTH_RETRIES="${HEALTH_RETRIES:-12}"
HEALTH_DELAY_SECONDS="${HEALTH_DELAY_SECONDS:-3}"
APP_NAME="metropolitan-backend"
LAST_GOOD_FILE=".last-good-sha"
PREV_SHA=""
PM2_WAS_RUNNING=0
LAST_BACKUP_FILE=""

log() {
  printf '[deploy] %s\n' "$*"
}

fail() {
  printf '[deploy] ERROR: %s\n' "$*" >&2
  exit 1
}

is_node_22() {
  local bin="$1"
  local version major minor
  version="$("$bin" -p 'process.versions.node' 2>/dev/null || true)"
  major="${version%%.*}"
  minor="${version#*.}"
  minor="${minor%%.*}"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  if ((major > 22)); then
    return 0
  fi
  ((major == 22 && minor >= 12))
}

resolve_pm2() {
  if [[ -n "${PM2_BIN:-}" && -x "$PM2_BIN" ]]; then
    printf '%s\n' "$PM2_BIN"
    return
  fi
  if command -v pm2 >/dev/null 2>&1; then
    command -v pm2
    return
  fi
  local candidate
  for candidate in \
    "$HOME/.nvm/versions/node/"*/bin/pm2 \
    /usr/local/bin/pm2 \
    /usr/bin/pm2; do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  fail "pm2 was not found. Install PM2 for the deploy user and keep pm2-deploy.service running."
}

load_node_22() {
  # Resolve PM2 before changing PATH: nvm use 22 can hide a PM2 install that
  # lives under the system / Node 20 prefix.
  PM2_BIN="$(resolve_pm2)"
  export PM2_BIN

  if [[ -n "${NODE_BIN:-}" ]]; then
    [[ -x "$NODE_BIN" ]] || fail "NODE_BIN is set but not executable: $NODE_BIN"
    is_node_22 "$NODE_BIN" || fail "NODE_BIN must be Node.js >= 22.12 (got $("$NODE_BIN" -v 2>/dev/null || echo unknown))"
  else
    export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
    if [[ -s "$NVM_DIR/nvm.sh" ]]; then
      # nvm is not compatible with `set -u` while it initializes.
      set +u
      # shellcheck disable=SC1091
      . "$NVM_DIR/nvm.sh"
      nvm use 22 >/dev/null
      set -u
    fi

    if command -v node >/dev/null 2>&1 && is_node_22 "$(command -v node)"; then
      NODE_BIN="$(command -v node)"
    else
      local candidate
      for candidate in "$NVM_DIR/versions/node/"v22.*/bin/node; do
        if [[ -x "$candidate" ]] && is_node_22 "$candidate"; then
          NODE_BIN="$candidate"
        fi
      done
    fi
  fi

  [[ -n "${NODE_BIN:-}" && -x "$NODE_BIN" ]] || fail "Node.js 22 was not found. Install Node 22 with nvm for the deploy user; leave system Node 20 unchanged."
  is_node_22 "$NODE_BIN" || fail "Refusing to deploy with $("$NODE_BIN" -v) at $NODE_BIN; Metropolitan requires Node.js >= 22.12."

  export NODE_BIN
  PATH="$(dirname "$NODE_BIN"):$PATH"
  export PATH
  hash -r

  local npm_bin
  npm_bin="$(dirname "$NODE_BIN")/npm"
  [[ -x "$npm_bin" ]] || fail "npm for Node 22 was not found next to $NODE_BIN"

  log "Using Node $("$NODE_BIN" -v) at $NODE_BIN"
  log "Using npm $("$npm_bin" -v)"
  log "Using PM2 at $PM2_BIN"
}

read_dotenv_value() {
  local key="$1"
  "$NODE_BIN" --input-type=module -e '
    import dotenv from "dotenv";
    const key = process.argv[1];
    const parsed = dotenv.config().parsed ?? {};
    const value = process.env[key] ?? parsed[key] ?? "";
    process.stdout.write(String(value));
  ' "$key"
}

write_last_good_sha() {
  local sha="$1"
  printf '%s\n' "$sha" >"$DEPLOY_PATH/$LAST_GOOD_FILE"
  log "Recorded last known-good SHA $sha in $DEPLOY_PATH/$LAST_GOOD_FILE"
}

record_previous_state() {
  [[ -d "$DEPLOY_PATH" ]] || fail "Deploy path does not exist: $DEPLOY_PATH"
  cd "$DEPLOY_PATH"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "$DEPLOY_PATH is not a git checkout"

  PREV_SHA="$(git rev-parse HEAD)"
  if "$PM2_BIN" describe "$APP_NAME" >/dev/null 2>&1; then
    PM2_WAS_RUNNING=1
  fi
  log "Previously deployed SHA: $PREV_SHA"
  log "PM2 app $APP_NAME was running: $PM2_WAS_RUNNING"
}

sync_code() {
  log "Fetching origin/main"
  git fetch --prune origin main
  git cat-file -e "${DEPLOY_SHA}^{commit}" 2>/dev/null || fail "Commit $DEPLOY_SHA is not available after fetch"
  git merge-base --is-ancestor "$DEPLOY_SHA" origin/main || fail "Commit $DEPLOY_SHA is not on origin/main"

  # Hard reset updates tracked files only. Untracked production files (.env,
  # uploads/, .last-good-sha) stay in place. Do not run git clean.
  git checkout --force -B main "$DEPLOY_SHA"
  git reset --hard "$DEPLOY_SHA"
  log "Checked out $(git rev-parse --short HEAD)"
}

install_and_build() {
  log "Installing dependencies with Node 22"
  npm ci
  log "Building"
  npm run build
}

backup_database() {
  [[ -f .env ]] || fail "Missing $DEPLOY_PATH/.env"

  local database_url dump_url stamp dump_file
  database_url="$(read_dotenv_value DATABASE_URL)"
  [[ -n "$database_url" ]] || fail "DATABASE_URL is not set in .env"

  mkdir -p "$BACKUP_DIR"
  [[ -w "$BACKUP_DIR" ]] || fail "Backup directory is not writable: $BACKUP_DIR"

  # Prisma URLs include query params (schema, connection_limit) that libpq rejects.
  dump_url="${database_url%%\?*}"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  dump_file="${BACKUP_DIR}/metropolitan-backend-${stamp}.dump"

  log "Writing pre-migration backup to $dump_file"
  pg_dump --format=custom --no-owner --file="$dump_file" "$dump_url"
  chmod 600 "$dump_file"
  LAST_BACKUP_FILE="$dump_file"

  # Keep a short rolling window of Metropolitan dumps only.
  mapfile -t old_dumps < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'metropolitan-backend-*.dump' -printf '%T@ %p\n' | sort -nr | awk 'NR>'"$BACKUP_KEEP"' { print $2 }')
  if ((${#old_dumps[@]} > 0)); then
    rm -f "${old_dumps[@]}"
  fi
}

run_migrations() {
  log "Applying Prisma migrations"
  npm run db:deploy
}

reload_pm2() {
  export NODE_BIN
  if "$PM2_BIN" describe "$APP_NAME" >/dev/null 2>&1; then
    log "Reloading PM2 app $APP_NAME"
    "$PM2_BIN" startOrReload ecosystem.config.cjs --only "$APP_NAME" --update-env
  else
    log "Starting PM2 app $APP_NAME"
    "$PM2_BIN" start ecosystem.config.cjs --only "$APP_NAME"
  fi
  "$PM2_BIN" save
}

health_check() {
  local port host url attempt body
  port="$(read_dotenv_value PORT)"
  host="$(read_dotenv_value HOST)"
  port="${port:-5000}"
  if [[ -z "$host" || "$host" == "0.0.0.0" ]]; then
    host="127.0.0.1"
  fi
  url="http://${host}:${port}/api/v1/health"

  log "Checking $url"
  for attempt in $(seq 1 "$HEALTH_RETRIES"); do
    if body="$(curl -fsS --max-time 5 "$url" 2>/dev/null)"; then
      if printf '%s' "$body" | grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"'; then
        log "Health check passed on attempt $attempt"
        return 0
      fi
    fi
    log "Health check attempt $attempt/$HEALTH_RETRIES failed; retrying in ${HEALTH_DELAY_SECONDS}s"
    sleep "$HEALTH_DELAY_SECONDS"
  done

  "$PM2_BIN" describe "$APP_NAME" || true
  "$PM2_BIN" logs "$APP_NAME" --lines 80 --nostream || true
  log "Service did not become healthy at $url"
  return 1
}

rollback_code() {
  log "Rolling back code to previous SHA $PREV_SHA"
  git checkout --force -B main "$PREV_SHA"
  git reset --hard "$PREV_SHA"
  load_node_22
  install_and_build
  reload_pm2
}

finish_failed_deploy() {
  log "Pre-migration Postgres backup: ${LAST_BACKUP_FILE:-none}"
  log "Database dumps are not restored automatically. Restore manually with pg_restore if a migration must be undone."

  if [[ -z "$PREV_SHA" || "$PREV_SHA" == "$DEPLOY_SHA" || "$PM2_WAS_RUNNING" -ne 1 ]]; then
    log "Skipping automatic code rollback (need a different previous SHA and a previously running PM2 app)."
    fail "Deploy failed health check"
  fi

  if rollback_code && health_check; then
    write_last_good_sha "$PREV_SHA"
    log "Automatic code rollback to $PREV_SHA succeeded and the service is healthy."
  else
    log "Automatic code rollback to $PREV_SHA failed."
  fi

  fail "Deploy failed health check"
}

load_node_22
record_previous_state
sync_code
# Re-load Node 22 after checkout in case PATH was altered; PM2_BIN is already set.
load_node_22
install_and_build
backup_database
run_migrations
reload_pm2
if health_check; then
  write_last_good_sha "$DEPLOY_SHA"
  log "Deploy complete"
  exit 0
fi
finish_failed_deploy
