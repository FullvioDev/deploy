#!/usr/bin/env bash
# ============================================================================
# curipet -- drive the Curipet test instance from inside the agent container.
#
# Everything runs as unprivileged processes here: postgres 16 on 5432, the Java
# API on 8080, the Node app on 5000, a mail sink on 8025. No Docker socket, no
# sudo. Start it, break it, reset it -- the host cannot be reached.
#
#   curipet up          database + API + app, waits for both to answer /api/health
#   curipet down        stop API + app (database and mail keep running)
#   curipet restart     take the shared stack over with the code in your checkout
#   curipet status      what is running, whose code it is serving
#
#   curipet check       tsc + client unit tests. ~30s, no database. Fast loop.
#   curipet test        full vitest suite (needs `up`)
#   curipet smoke       health + a real login through the running stack
#   curipet build       production build of both apps
#
#   curipet logs api|app|db|mail [-f|N]
#   curipet db psql|reset|start|stop|status
#   curipet warm        pre-download npm + maven deps
#   curipet env         show resolved configuration
# ============================================================================
set -uo pipefail

RUN=/var/run/curipet
LOG=/var/log/curipet
OWNER=$RUN/owner
APP_PORT=5000
API_PORT=8080
SHARED_APP=${CURIPET_SHARED_APP:-/projects/Curipet-1}
SHARED_API=${CURIPET_SHARED_API:-/projects/CuripetAPI}

mkdir -p "$RUN" "$LOG" 2>/dev/null || true

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_yel() { printf '\033[33m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_dim() { printf '\033[2m%s\033[0m\n'  "$*"; }
die()   { c_red "curipet: $*" >&2; exit 1; }

# --- which checkouts am I working on? ----------------------------------------
# An automation run clones each configured repo into its OWN subdirectory of the
# run's workspace (the SDK does `dest = workspace / <RepoName>`), and the agent
# may be standing either in one of them or at the workspace root. /projects is
# only the shared fallback, not the normal case.
_is_app() { [ -f "$1/package.json" ] && \
            grep -q '"name"[[:space:]]*:[[:space:]]*"curipet"' "$1/package.json" 2>/dev/null; }
_is_api() { [ -f "$1/pom.xml" ] && grep -qi 'curipet' "$1/pom.xml" 2>/dev/null; }

_scan_in() { # dir, predicate -> echoes first matching immediate subdirectory
  local base=$1 pred=$2 d
  for d in "$base"/*/; do
    [ -d "$d" ] || continue
    if "$pred" "${d%/}"; then (cd "${d%/}" && pwd); return 0; fi
  done
  return 1
}

detect_dirs() {
  APP=""; API=""; APP_SRC=""; API_SRC=""
  local top; top=$(git rev-parse --show-toplevel 2>/dev/null)

  # 1. explicit override
  if [ -n "${CURIPET_APP:-}" ] && _is_app "${CURIPET_APP}"; then APP=$CURIPET_APP; APP_SRC=override; fi
  if [ -n "${CURIPET_API:-}" ] && _is_api "${CURIPET_API}"; then API=$CURIPET_API; API_SRC=override; fi

  # 2. the repo I am standing in -- either of the two
  if [ -z "$APP" ] && [ -n "$top" ] && _is_app "$top"; then APP=$top; APP_SRC="this checkout"; fi
  if [ -z "$API" ] && [ -n "$top" ] && _is_api "$top"; then API=$top; API_SRC="this checkout"; fi

  # 3. its partner, cloned beside it. Works in both directions: an issue may be
  #    worked from either repo, and the Java one must not silently fall back to
  #    the shared checkout just because the agent happened to cd into it.
  if [ -z "$API" ] && [ -n "$APP" ]; then
    API=$(_scan_in "$(dirname "$APP")" _is_api) && API_SRC="beside the app" || API=""
  fi
  if [ -z "$APP" ] && [ -n "$API" ]; then
    APP=$(_scan_in "$(dirname "$API")" _is_app) && APP_SRC="beside the api" || APP=""
  fi

  # 4. a subdirectory of where I stand (the workspace root of an automation run)
  if [ -z "$APP" ]; then APP=$(_scan_in . _is_app) && APP_SRC="workspace" || APP=""; fi
  if [ -z "$API" ]; then API=$(_scan_in . _is_api) && API_SRC="workspace" || API=""; fi
  if [ -z "$API" ] && [ -n "$APP" ]; then
    API=$(_scan_in "$(dirname "$APP")" _is_api) && API_SRC="beside the app" || API=""
  fi

  # 5. the shared checkout
  [ -z "$APP" ] && { APP=$SHARED_APP; APP_SRC="shared fallback"; }
  [ -z "$API" ] && { API=$SHARED_API; API_SRC="shared fallback"; }
  [ -d "$APP" ] || die "cannot find the Node app (looked in $APP)"
}

# --- configuration ----------------------------------------------------------
load_env() {
  detect_dirs
  # A fresh clone has no .env. Seed it from the shared one, which curipet-init
  # generated at container start. It is gitignored, so this cannot be committed.
  if [ ! -r "$APP/.env" ] && [ -r "$SHARED_APP/.env" ]; then
    cp "$SHARED_APP/.env" "$APP/.env" && chmod 0600 "$APP/.env" \
      && c_dim "seeded $APP/.env from the shared configuration"
  fi
  [ -r "$APP/.env" ] || die "no $APP/.env and none to copy from $SHARED_APP"

  set -a; . "$APP/.env"; set +a

  # Two variables in .env are correct for a DEPLOYED release stack and wrong
  # for everything this script does, so neither may be inherited:
  #
  #   PORT=5000       Spring reads server.port=${PORT:8080} from the SAME
  #                   variable, so leaving it exported starts the Java API on
  #                   5000, colliding with the app.
  #   NODE_ENV=production
  #                   React's production build refuses act(), so the whole
  #                   client test suite fails with an error that looks like a
  #                   test bug rather than a configuration one.
  #
  # Each command sets what it actually needs at launch. Note that Node's
  # --env-file does NOT override an already-set variable, so an exported value
  # silently wins over the file -- which is exactly how this went wrong.
  unset PORT NODE_ENV

  PGU=${POSTGRES_USER:-curipet}; PGDB=${POSTGRES_DB:-curipet}
  export DB_URL="jdbc:postgresql://127.0.0.1:5432/${PGDB}"
  export DB_USER="$PGU"
  export DB_PASSWORD="${POSTGRES_PASSWORD:-}"
  export SPRING_PROFILES_ACTIVE="${SPRING_PROFILES_ACTIVE:-dev}"
  export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--XX:+UseSerialGC -Xss512k}"
  export PGPASSWORD="${POSTGRES_PASSWORD:-}"
}

# --- process control --------------------------------------------------------
# `echo $$` before `exec` records the PID of the process that will actually hold
# the port -- exec preserves the PID. Recording setsid's own PID is wrong: it
# may fork, and you end up killing a pid that never owned 8080.
start_svc() { # name, workdir, command...
  local name=$1 dir=$2; shift 2
  if svc_pid "$name" >/dev/null; then c_dim "$name already running"; return 0; fi
  CURIPET_PIDFILE="$RUN/$name.pid" CURIPET_DIR="$dir" \
  setsid bash -c 'cd "$CURIPET_DIR" || exit 1; echo $$ > "$CURIPET_PIDFILE"; exec "$@"' \
    _ "$@" > "$LOG/$name.log" 2>&1 &
  sleep 2
  if svc_pid "$name" >/dev/null; then
    c_dim "$name started (pid $(cat "$RUN/$name.pid"))"
  else
    c_red "$name failed to start; last lines of $LOG/$name.log:"; tail -20 "$LOG/$name.log"; return 1
  fi
}

svc_pid() {
  local p="$RUN/$1.pid" pid
  [ -f "$p" ] || return 1
  pid=$(cat "$p" 2>/dev/null)
  [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null && { echo "$pid"; return 0; }
  rm -f "$p"; return 1
}

stop_svc() {
  local name=$1 pid
  if pid=$(svc_pid "$name"); then
    # Negative pid = the whole process group. setsid made the service a session
    # leader precisely so this reaches mvn's forked JVM, not just the wrapper.
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -KILL -- "-$pid" 2>/dev/null
    rm -f "$RUN/$name.pid"; c_dim "$name stopped"
  else
    c_dim "$name not running"
  fi
  # Last resort: a JVM or tsx surviving an earlier run holds the port, and the
  # next `up` fails with a clash that reads like an unrelated bug.
  case "$name" in
    api) pkill -f 'spring-boot:run' 2>/dev/null ;;
    app) pkill -f 'tsx .*server/index.ts' 2>/dev/null ;;
  esac
  return 0
}

healthy() { curl -sf -o /dev/null --max-time 3 "http://127.0.0.1:$1/api/health"; }

wait_health() { # port, seconds, label
  local i=0
  while [ "$i" -lt "$2" ]; do
    healthy "$1" && { c_grn "$3 healthy"; return 0; }
    i=$((i+1)); sleep 1
  done
  c_red "$3 did not become healthy in $2s"; return 1
}

db_running() { pg_ctl -D "$PGDATA" status >/dev/null 2>&1; }

# --- commands ---------------------------------------------------------------
cmd_db() {
  load_env
  case "${1:-status}" in
    start) pg_ctl -D "$PGDATA" -l "$LOG/postgres.log" -w -t 30 \
             -o "-c listen_addresses=127.0.0.1 -p 5432 -c unix_socket_directories=/tmp" start ;;
    stop)  pg_ctl -D "$PGDATA" -m fast stop ;;
    status) db_running && c_grn "postgres up" || c_red "postgres down" ;;
    psql)  shift; psql -h 127.0.0.1 -U "$PGU" -d "$PGDB" "$@" ;;
    reset)
      db_running || die "postgres is not running"
      stop_svc api
      psql -h /tmp -U postgres -c \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='${PGDB}' AND pid<>pg_backend_pid()" >/dev/null
      psql -h /tmp -U postgres -c "DROP DATABASE IF EXISTS \"${PGDB}\"" >/dev/null \
        && psql -h /tmp -U postgres -c "CREATE DATABASE \"${PGDB}\" OWNER \"${PGU}\"" >/dev/null \
        && c_grn "database reset -- 'curipet up' will let Flyway rebuild the schema" ;;
    *) die "db: start|stop|status|psql|reset" ;;
  esac
}

# The stack is a shared singleton: one database, one API, one app. If another
# automation run already has it up, it is serving THAT run's code, and a green
# result here would be meaningless for yours. Say so rather than pretend.
check_owner() {
  local cur; cur=$(cat "$OWNER" 2>/dev/null)
  if [ -n "$cur" ] && [ "$cur" != "$APP" ] && healthy "$APP_PORT"; then
    c_yel "NOTE: the shared stack is serving code from:"
    c_yel "        $cur"
    c_yel "      not your checkout ($APP). Results would not be about your change."
    c_yel "      'curipet restart' takes it over; coordinate if another run is active."
    return 1
  fi
  return 0
}

cmd_up() {
  load_env
  db_running || cmd_db start
  check_owner || return 1

  # API first, always. It owns the schema through Flyway and the app expects it
  # to be there; starting the app first fails in a way that points at the wrong
  # service. PORT is passed explicitly -- see the note in load_env.
  start_svc api "$API" env PORT="$API_PORT" mvn -B spring-boot:run || return 1
  wait_health "$API_PORT" 300 "API (:$API_PORT)" || {
    c_red "API log tail:"; tail -40 "$LOG/api.log"; return 1; }

  start_svc app "$APP" env PORT="$APP_PORT" npm run dev || return 1
  wait_health "$APP_PORT" 120 "app (:$APP_PORT)" || {
    c_red "app log tail:"; tail -40 "$LOG/app.log"; return 1; }

  echo "$APP" > "$OWNER"
  echo
  c_grn "test instance is up, serving $APP"
  c_dim "  app   http://127.0.0.1:$APP_PORT   (published for Traefik)"
  c_dim "  api   http://127.0.0.1:$API_PORT   (in-container only)"
  c_dim "  mail  http://127.0.0.1:8025"
}

cmd_down() { stop_svc app; stop_svc api; rm -f "$OWNER"; }

cmd_status() {
  load_env
  local owner; owner=$(cat "$OWNER" 2>/dev/null)
  printf '%-9s %-9s %s\n' SERVICE STATE HEALTH
  if db_running; then
    printf '%-9s %-9s %s\n' postgres running \
      "$(psql -h 127.0.0.1 -U "$PGU" -d "$PGDB" -tAc 'select 1' 2>/dev/null | grep -q 1 && echo ok || echo 'no answer')"
  else printf '%-9s %-9s %s\n' postgres stopped -; fi
  local s port
  for s in api app; do
    port=$API_PORT; [ "$s" = app ] && port=$APP_PORT
    if svc_pid "$s" >/dev/null; then
      healthy "$port" && printf '%-9s %-9s %s\n' "$s" running ok \
                      || printf '%-9s %-9s %s\n' "$s" running 'not healthy'
    else printf '%-9s %-9s %s\n' "$s" stopped -; fi
  done
  pgrep -x mailpit >/dev/null && printf '%-9s %-9s %s\n' mailpit running ok \
                              || printf '%-9s %-9s %s\n' mailpit stopped -
  echo
  echo "app checkout  : $APP   [$APP_SRC]"
  echo "api checkout  : $API   [$API_SRC]"
  echo "stack serving : ${owner:-nothing}"
  [ -n "$owner" ] && [ "$owner" != "$APP" ] && c_yel "these differ -- see 'curipet up'"
  return 0
}

cmd_logs() {
  local s=${1:-}; shift || true
  case "$s" in
    api|app|mailpit) : ;;
    mail) s=mailpit ;;
    db|postgres) s=postgres ;;
    *) die "logs: api|app|db|mail [-f|N]" ;;
  esac
  [ -f "$LOG/$s.log" ] || die "no log yet at $LOG/$s.log"
  if [ "${1:-}" = "-f" ]; then tail -f "$LOG/$s.log"; else tail -n "${1:-80}" "$LOG/$s.log"; fi
}

cmd_check() {
  load_env; cd "$APP" || die "no $APP"
  c_dim "tsc ..."; env NODE_ENV=test npm run check || return 1
  c_dim "vitest client ..."; env NODE_ENV=test npx vitest run --project client
}

cmd_test() {
  load_env; cd "$APP" || die "no $APP"
  healthy "$APP_PORT" || c_yel "note: app is not healthy; run 'curipet up' first."
  env NODE_ENV=test npx vitest run
}

cmd_build() {
  load_env
  c_dim "building Node app ..."; ( cd "$APP" && env NODE_ENV=production npm run build ) || return 1
  c_dim "building Java API ..."; ( cd "$API" && mvn -B -DskipTests package ) || return 1
  c_grn "both built"
}

cmd_smoke() {
  load_env
  healthy "$APP_PORT" || die "app not healthy -- run 'curipet up'"
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    -d '{"email":"owner1@test.curipet.com","password":"Test1234!"}' \
    "http://127.0.0.1:$APP_PORT/api/auth/login")
  # 409 is the one-live-session lock firing: the credentials resolved and the
  # auth path worked, which is what this checks.
  case "$code" in
    200|409) c_grn "smoke OK (login returned $code)" ;;
    *) c_red "smoke FAILED (login returned $code)"; return 1 ;;
  esac
}

cmd_warm() {
  load_env
  c_dim "npm deps ...";   ( cd "$APP" && npm install --no-audit --no-fund )
  c_dim "maven deps ..."; ( cd "$API" && mvn -B -q dependency:go-offline )
  c_grn "warm"
}

cmd_env() {
  load_env
  echo "app checkout  $APP   [$APP_SRC]"
  echo "api checkout  $API   [$API_SRC]"
  if [ "$API_SRC" = "shared fallback" ] && [ "$APP_SRC" != "shared fallback" ]; then
    c_yel "  NOTE: the Java API is the SHARED checkout, not yours. Java changes you"
    c_yel "        make will not be what runs. Check CuripetAPI was cloned for this run."
  fi
  if [ "$APP_SRC" = "shared fallback" ] && [ "$API_SRC" != "shared fallback" ]; then
    c_yel "  NOTE: the Node app is the SHARED checkout, not yours. Node changes you"
    c_yel "        make will not be what runs."
  fi
  echo "stack serving $(cat "$OWNER" 2>/dev/null || echo nothing)"
  echo "database      ${DB_URL}  (user ${DB_USER})"
  echo "api url       ${CURIPET_API_URL:-unset}"
  echo "public url    ${APP_URL:-unset}"
  echo "smtp          ${SMTP_HOST:-unset}:${SMTP_PORT:-unset}"
  echo "uploads       ${UPLOADS_DIR:-unset}"
  echo "logs          $LOG"
}

# This is the Curipack box: Curipet's app and API must never run here. They used
# to take :5000 after every image update and hide Curipack.
case "${1:-help}" in
  up|restart) die "refuse: Curipet does not run on this box. Use /projects/curipack-ensure-up.sh (see /projects/AGENTS.md)" ;;
esac

case "${1:-help}" in
  up)      shift; cmd_up "$@" ;;
  down)    shift; cmd_down "$@" ;;
  restart) shift; cmd_down; cmd_up "$@" ;;
  status)  shift; cmd_status "$@" ;;
  logs)    shift; cmd_logs "$@" ;;
  db)      shift; cmd_db "$@" ;;
  check)   shift; cmd_check "$@" ;;
  test)    shift; cmd_test "$@" ;;
  build)   shift; cmd_build "$@" ;;
  smoke)   shift; cmd_smoke "$@" ;;
  warm)    shift; cmd_warm "$@" ;;
  env)     shift; cmd_env "$@" ;;
  help|-h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command '$1' -- try 'curipet help'" ;;
esac
