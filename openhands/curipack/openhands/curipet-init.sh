#!/usr/bin/env bash
# ============================================================================
# Container entrypoint: bring up the always-on half of the test instance
# (postgres + mail sink + the app's .env), then hand off to the stock
# OpenHands entrypoint.
#
# EVERY step here is non-fatal on purpose. A database that will not initialise
# must cost you the database, not the agent UI -- otherwise one bad volume
# leaves you with no way in to fix it.
#
# The API and the Node app are deliberately NOT started here. Those are the
# things the agent is meant to rebuild and restart on every issue it works;
# owning their lifecycle is the point. It runs `curipet up` for them.
# ============================================================================
set -u

LOGDIR=/var/log/curipet
ENVSRC=/opt/curipet/env.test
APPENV="${CURIPET_SHARED_APP:-/projects/Curipet-1}/.env"

log() { echo "[curipet-init] $*"; }

mkdir -p "$LOGDIR" /var/run/curipet 2>/dev/null || true

# --- app .env ---------------------------------------------------------------
# Generated rather than injected as container environment: .env.test sets
# PORT=5000 and NODE_ENV, and putting those in this container's environment
# would be inherited by the OpenHands server itself. Writing a file keeps the
# agent runtime's own environment clean.
#
# Overrides vs .env.test: the stack used to be four containers addressed by
# service name (api:8080, mailpit:1025). It is one container now, so those
# become loopback.
if [ -r "$ENVSRC" ]; then
  if [ ! -e "$APPENV" ]; then
    if sed -e 's#^CURIPET_API_URL=.*#CURIPET_API_URL=http://127.0.0.1:8080#' \
           -e 's#^SMTP_HOST=.*#SMTP_HOST=127.0.0.1#' \
           -e 's#^UPLOADS_DIR=.*#UPLOADS_DIR=/data/uploads#' \
           -e "s#^APP_URL=.*#APP_URL=${CURIPET_PUBLIC_URL:-http://localhost:3000}#" \
           "$ENVSRC" > "$APPENV".tmp 2>/dev/null; then
      mv "$APPENV".tmp "$APPENV" && chmod 0600 "$APPENV" \
        && log "wrote $APPENV (gitignored)"
    else
      rm -f "$APPENV".tmp
      log "WARN could not write $APPENV"
    fi
  else
    log "$APPENV exists, left alone"
  fi
else
  log "WARN $ENVSRC not readable -- app env not generated."
  log "     On the host: sudo setfacl -m u:10001:r /srv/curipet-test/ops/.env.test"
fi

# --- postgres ---------------------------------------------------------------
PGU=$(grep -m1 '^POSTGRES_USER=' "$ENVSRC" 2>/dev/null | cut -d= -f2-); PGU=${PGU:-curipet}
PGDB=$(grep -m1 '^POSTGRES_DB=' "$ENVSRC" 2>/dev/null | cut -d= -f2-);  PGDB=${PGDB:-curipet}
PGPW=$(grep -m1 '^POSTGRES_PASSWORD=' "$ENVSRC" 2>/dev/null | cut -d= -f2-)

if [ ! -s "${PGDATA}/PG_VERSION" ]; then
  log "initialising postgres 16 at ${PGDATA}"
  initdb -D "$PGDATA" -U postgres --encoding=UTF8 --locale=C.UTF-8 \
    --auth-local=trust --auth-host=scram-sha-256 \
    > "$LOGDIR/initdb.log" 2>&1 || log "WARN initdb failed, see $LOGDIR/initdb.log"
fi

if [ -s "${PGDATA}/PG_VERSION" ]; then
  # listen_addresses is loopback-only and the port is not published. The only
  # things that can reach this database are processes in this container.
  pg_ctl -D "$PGDATA" -l "$LOGDIR/postgres.log" -w -t 30 \
    -o "-c listen_addresses=127.0.0.1 -p 5432 -c unix_socket_directories=/tmp" \
    start > /dev/null 2>&1 \
    && log "postgres up on 127.0.0.1:5432" \
    || log "postgres not started (already running?) -- see $LOGDIR/postgres.log"

  # Idempotent role + database. Admin work goes over the unix socket in /tmp,
  # where auth is trust; the role itself gets a scram password because the
  # JDBC driver connects over TCP.
  if psql -h /tmp -U postgres -tAc 'SELECT 1' >/dev/null 2>&1; then
    if ! psql -h /tmp -U postgres -tAc \
        "SELECT 1 FROM pg_roles WHERE rolname='${PGU}'" 2>/dev/null | grep -q 1; then
      psql -h /tmp -U postgres -c \
        "CREATE ROLE \"${PGU}\" LOGIN PASSWORD '${PGPW}'" >/dev/null 2>&1 \
        && log "created role ${PGU}"
    fi
    if ! psql -h /tmp -U postgres -tAc \
        "SELECT 1 FROM pg_database WHERE datname='${PGDB}'" 2>/dev/null | grep -q 1; then
      psql -h /tmp -U postgres -c \
        "CREATE DATABASE \"${PGDB}\" OWNER \"${PGU}\"" >/dev/null 2>&1 \
        && log "created database ${PGDB}"
    fi
  else
    log "WARN postgres not answering; role/db not verified"
  fi
fi

# --- mail sink --------------------------------------------------------------
if ! pgrep -x mailpit >/dev/null 2>&1; then
  nohup mailpit --listen 0.0.0.0:8025 --smtp 127.0.0.1:1025 --max 500 \
    > "$LOGDIR/mailpit.log" 2>&1 &
  log "mailpit up (ui :8025, smtp 127.0.0.1:1025)"
fi

# --- Curipack ---------------------------------------------------------------
# This is the Curipack box: Curipet's app and API never run here (see
# /projects/AGENTS.md). Start Curipack on every container start, in the
# background so a failure can never keep the OpenHands UI from coming up.
if [ -r /projects/curipack-ensure-up.sh ]; then
  setsid nohup flock -w 600 /tmp/curipack-ensure-up.lock bash /projects/curipack-ensure-up.sh \
    > "$LOGDIR/curipack-ensure-up.log" 2>&1 < /dev/null &
  log "starting Curipack -- see $LOGDIR/curipack-ensure-up.log"
else
  log "WARN /projects/curipack-ensure-up.sh missing -- Curipack not started"
fi

# --- hand off to OpenHands --------------------------------------------------
exec /opt/agent-canvas/entrypoint.sh "$@"
