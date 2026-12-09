#!/usr/bin/env bash
#
# lib.sh — the plumbing every section shares: counters, output, and the two ways
# of starting the application (a bare image, or the Compose stack).
#
# Sourced by verify.sh. Nothing here knows about any particular section.

# ── results ──────────────────────────────────────────────────────────────────
PASS=0; FAIL=0; WARN=0; RESULTS=()

# G R Y D B N are the colours. A section that needs a variable must not use a
# single capital letter, or its value lands in the middle of every log line.
if [ -t 1 ] && [ "${JSON:-0}" = 0 ]; then
  G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; D=$'\033[2m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=; R=; Y=; D=; B=; N=
fi

# ── which interpreter can read YAML ──────────────────────────────────────────
# The pinned Python has no PyYAML; the system one does. Pick whichever can.
pick_pyyaml() {
  local c
  for c in python3 /usr/bin/python3 python; do
    command -v "$c" >/dev/null 2>&1 || continue
    "$c" -c 'import yaml' >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }
  done
  return 1
}
# PYYAML="" before sourcing = pretend none can; the tests rely on it.
if [ -z "${PYYAML+set}" ]; then PYYAML="$(pick_pyyaml || true)"; fi

log()  { [ "${JSON:-0}" = 1 ] || printf '%s\n' "$*"; }
sect() { log ""; log "${B}$*${N}"; }
ok()   { PASS=$((PASS+1)); RESULTS+=("PASS|$1|$2"); log "  ${G}PASS${N}  $1  ${D}$2${N}"; }
bad()  { FAIL=$((FAIL+1)); RESULTS+=("FAIL|$1|$2"); log "  ${R}FAIL${N}  $1  $2"; }
warn() { WARN=$((WARN+1)); RESULTS+=("WARN|$1|$2"); log "  ${Y}WARN${N}  $1  $2"; }

need_file() { [ -f "$1" ] && ok "file:$1" "present" || bad "file:$1" "missing"; }

# ── the application under test ───────────────────────────────────────────────
COMPOSE="${COMPOSE:-compose.yaml}"
[ -f "$COMPOSE" ] || [ ! -f compose.yml ] || COMPOSE=compose.yml
PORT="${PORT:-8080}"
BASE="http://localhost:${PORT}"
IMG="catshop-verify-$$"
export COMPOSE_PROJECT_NAME="verify-$$"

cleanup() {
  if [ "${KEEP:-0}" = 1 ]; then
    log "${D}left running — docker compose -p $COMPOSE_PROJECT_NAME down -v${N}"
    return
  fi
  docker rm -f "$IMG" >/dev/null 2>&1 || true
  [ -f "$COMPOSE" ] && docker compose -f "$COMPOSE" down -v >/dev/null 2>&1 || true
  docker image rm -f "$IMG" >/dev/null 2>&1 || true
}

wait_up() {  # wait_up <seconds> — poll /health until it answers
  local n="${1:-60}"
  for _ in $(seq 1 "$n"); do
    curl -sf -m 2 "$BASE/health" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

visits() { curl -sf -m 5 "$BASE/visits" | tr -dc '0-9'; }

store_name() {  # which backend /visits reports: file or postgres
  curl -sf -m 5 "$BASE/visits" | tr -d ' "' | sed -n 's/.*store:\([a-z]*\).*/\1/p'
}

# ── starting it: one image, no Compose ───────────────────────────────────────
# Used by the sections that are about the IMAGE. Returns non-zero if the app
# never came up, so the caller can skip checks that would cascade.
run_image() {
  sect "build and run the image"
  if ! docker build -t "$IMG" . >/tmp/b.$$ 2>&1; then
    bad "run:build" "docker build failed"; tail -15 /tmp/b.$$ >&2; return 1
  fi
  ok "run:build" "the image builds"

  if ! docker run -d --name "$IMG" -p "${PORT}:8080" "$IMG" >/dev/null 2>&1; then
    bad "run:start" "docker run failed"; docker logs "$IMG" 2>&1 | tail -15 >&2; return 1
  fi
  ok "run:start" "the container starts"

  if ! wait_up 60; then
    bad "run:health" "no answer on $BASE/health after 60s"
    docker logs "$IMG" 2>&1 | tail -15 >&2; return 1
  fi
  ok "run:health" "/health answers"
  return 0
}

# ── starting it: the Compose stack ───────────────────────────────────────────
# Used by the sections that are about COMPOSITION.
#
# run_stack [service] — with a service name, ONLY that service is asked for.
# Compose then starts whatever it depends on and nothing else, so asking for the
# app alone is a behavioural test of the dependency graph: if the student never
# declared one, the database simply does not come up.
# ensure_env — give Compose the variables before ANYTHING reads the file.
#
# `.env` is not committed, so a clean checkout has none, and a student who writes
# the safer `${POSTGRES_PASSWORD:?set it in .env}` then fails `compose config`
# rather than the student who hardcodes a default. This ran inside run_stack
# until 2026-12-08, which was after the compose file had already been parsed, so
# fail-fast configuration cost marks. Called by every function that shells out to
# compose, and safe to call twice.
ensure_env() {
  [ -f .env ] && return 0
  cp .env.example .env 2>/dev/null \
    && warn "run:env" "no .env — copied .env.example for this run"
  return 0
}

run_stack() {
  local target="${1:-}"
  sect "build and start the stack"
  ensure_env

  if ! docker compose -f "$COMPOSE" build >/tmp/cb.$$ 2>&1; then
    bad "stack:build" "compose build failed"; tail -15 /tmp/cb.$$ >&2; return 1
  fi
  ok "stack:build" "the stack builds"

  if ! docker compose -f "$COMPOSE" up -d $target >/tmp/cu.$$ 2>&1; then
    bad "stack:up" "compose up ${target:-} failed"; tail -15 /tmp/cu.$$ >&2; return 1
  fi
  ok "stack:up" "${target:+asked for '$target' only; }the stack starts"

  if ! wait_up 90; then
    bad "stack:health" "no answer on $BASE/health after 90s"
    docker compose -f "$COMPOSE" logs --tail 20 >&2; return 1
  fi
  ok "stack:health" "/health answers"
  return 0
}

running_services() { docker compose -f "$COMPOSE" ps --services --status running 2>/dev/null; }

# ── compose file shape · shared by the compose/wiremock/networks sections ────
check_compose_shape() {
  sect "compose, read"
  # a missing file is reported by the section's own need_file call; reporting it
  # here too would duplicate the check id and double-count the failure
  [ -f "$COMPOSE" ] || return
  ensure_env
  docker compose -f "$COMPOSE" config -q >/dev/null 2>&1 \
    && ok "compose:valid" "$COMPOSE parses" \
    || bad "compose:valid" "$COMPOSE does not parse"
}

# ── reporting ────────────────────────────────────────────────────────────────
emit_report() {  # emit_report <section>
  local section="$1" total score r st id msg i first
  total=$((PASS+FAIL)); score=0
  [ "$total" -gt 0 ] && score=$(( PASS * 100 / total ))

  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '## section `%s`%s — %d pass · %d fail · %d warn\n\n' \
        "$section" "$([ "${BONUS:-0}" = 1 ] && printf ' (bonus)')" "$PASS" "$FAIL" "$WARN"
      printf '| | check | detail |\n|---|---|---|\n'
      for r in "${RESULTS[@]}"; do
        IFS='|' read -r st id msg <<<"$r"
        case "$st" in PASS) i='✅' ;; FAIL) i='❌' ;; *) i='⚠️' ;; esac
        printf '| %s | `%s` | %s |\n' "$i" "$id" "$msg"
      done
    } >> "$GITHUB_STEP_SUMMARY"
  fi

  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "pass=$PASS"; echo "fail=$FAIL"; echo "warn=$WARN"; echo "score=$score"; } >> "$GITHUB_OUTPUT"
  fi

  if [ "${JSON:-0}" = 1 ]; then
    printf '{"section":"%s","pass":%d,"fail":%d,"warn":%d,"score":%d,"checks":[' \
      "$section" "$PASS" "$FAIL" "$WARN" "$score"
    first=1
    for r in "${RESULTS[@]}"; do
      IFS='|' read -r st id msg <<<"$r"
      [ $first = 1 ] || printf ','; first=0
      printf '{"status":"%s","id":"%s","msg":"%s"}' \
        "$st" "$id" "$(printf '%s' "$msg" | sed 's/"/\\"/g')"
    done
    printf ']}\n'
  else
    log ""
    log "${B}section $section${N}  ${G}$PASS pass${N}  ${R}$FAIL fail${N}  ${Y}$WARN warn${N}"
    if [ "$FAIL" -gt 0 ] && [ "${BONUS:-0}" = 1 ]; then
      log "${Y}Bonus section.${N} $FAIL check(s) left on the table — nothing here can cost you marks."
    elif [ "$FAIL" -gt 0 ]; then
      log "${R}Not ready.${N} Fix the FAILs; warnings are judgement calls for the pull request."
    else
      log "${G}Section clean.${N}"
    fi
  fi
}
