#!/usr/bin/env bash
#
# verify.sh — grade ONE section of lab 6. Everything is in this file.
#
#   ./verify.sh --section files    --path lab-05
#   ./verify.sh --section live     --login <github login>
#   ./verify.sh --section platform --login <github login>
#   ./verify.sh --section logs     --login <github login>
#
#   files     the instrumentation and the two nginx routes, from the text
#   live      /metrics is refused from the internet, /health is not
#   platform  what the course platform actually holds about this student
#   logs      the container's own stdout, through the run's certificate
#
# Lab 6 does not deploy a stack of its own: it changes what lab 5 deployed. So
# `--path` is **lab-05**, which is where the application and the two nginx
# templates live, and `lab-06/` holds only documents.
#
# `live` and `platform` need no credential — the stack is published through
# Caddy and the platform's API is open. `logs` needs DOCKER_HOST, which the
# calling workflow gets from catshop-cert.
#
# Flags: --path DIR · --login NAME · --base URL · --obs URL · --json · --bonus
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECTION=""; WORKDIR=""; JSON="${JSON:-0}"; BONUS=0
LOGIN="${LOGIN:-${GITHUB_REPOSITORY_OWNER:-}}"
LIVE_BASE="${LIVE_BASE:-}"; OBS="${OBS:-https://grizik.tech/obs}"
LIB="${LAB06_LIB:-0}"

if [ "$LIB" = 0 ]; then
while [ $# -gt 0 ]; do
  case "$1" in
    --section) SECTION="${2:?}"; shift 2 ;;
    --path)    WORKDIR="${2:?}"; shift 2 ;;
    --login)   LOGIN="${2:?}";   shift 2 ;;
    --base)    LIVE_BASE="${2:?}"; shift 2 ;;
    --obs)     OBS="${2:?}";     shift 2 ;;
    --json)    JSON=1; shift ;;
    --bonus)   BONUS=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done
case "$SECTION" in
  files|live|platform|logs) : ;;
  "") echo "--section is required: files | live | platform | logs" >&2; exit 2 ;;
  *)  echo "unknown section '$SECTION'" >&2; exit 2 ;;
esac
fi

export JSON
# shellcheck source=../common/lib.sh
. "$HERE/../common/lib.sh"

LAB="${WORKDIR:-lab-05}"
APP="$LAB/app/app.py"
OBS="${OBS%/}"
ENVS="integration prod"

hit()  { curl -sS -m 15 -H 'Connection: close' "$@" 2>/dev/null; }
code() { curl -s -o /dev/null -w '%{http_code}' -m 15 -H 'Connection: close' "$@" 2>/dev/null; }
has()  { grep -qE "$2" <<<"$1"; }

live_base() {
  if [ -n "$LIVE_BASE" ]; then printf '%s' "${LIVE_BASE%/}"; return; fi
  [ -n "$LOGIN" ] || return 1
  printf 'https://grizik.tech/%s' "$LOGIN"
}

# One PromQL instant query against the course platform. Returns the raw JSON.
#
# Every caller builds the query into a variable first, with SINGLE quotes
# around label values. Not a style choice: `{student="x",env="y"}` written
# inline inside a nested command substitution is a brace expansion with a
# comma in it, so bash turns one argument into two and the query arrives as
# `scrape_samples_scrapedenv="integration"`. Found by reading the trace; the
# version without a comma had been working by luck.
promql() { hit --data-urlencode "query=$1" --get "$OBS/api/v1/query"; }

# How many result rows, and the smallest value among them. Two numbers is all
# any check here needs.
promstat() {  # promstat <json>  ->  "<rows> <min>"
  python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "{}")
except Exception: d={}
r=(d.get("data") or {}).get("result") or []
vals=[]
for s in r:
    v=s.get("value") or [None,None]
    try: vals.append(float(v[1]))
    except Exception: pass
print(len(r), (min(vals) if vals else 0))' <<<"$1"
}

# ── section · files ──────────────────────────────────────────────────────────
section_files() {
  sect "the application says something"

  if [ ! -f "$APP" ]; then
    bad "app:present" "no $APP — lab 6 changes lab 5's application, it does not add a new one"
    return
  fi
  ok "app:present" "$APP is there"
  local a; a=$(cat "$APP")

  has "$a" 'prometheus_client|generate_latest|CollectorRegistry' \
    && ok "app:client" "a metrics library is used" \
    || bad "app:client" "nothing in the application produces Prometheus text format"

  has "$a" '@app\.(get|route)\("/metrics"' \
    && ok "app:route" "/metrics is a route" \
    || bad "app:route" "no /metrics route in the application"

  has "$a" 'Counter\(' \
    && ok "app:counter" "a counter is declared" \
    || bad "app:counter" "no counter; a request count is the first of the four golden signals"

  if has "$a" 'Histogram\('; then
    ok "app:histogram" "a histogram is declared"
    has "$a" 'buckets[[:space:]]*=' \
      && ok "app:buckets" "the bucket boundaries are chosen, not defaulted" \
      || warn "app:buckets" "the histogram uses the default buckets, which start at 5ms and end at 10s — a guess made by somebody who never saw your application"
  else
    bad "app:histogram" "no histogram. A gauge of the last duration, or a sum divided by a count, cannot answer 'how slow is the slow end'"
  fi

  has "$a" 'X-Request-ID' \
    && ok "app:reqid" "an X-Request-ID header is read" \
    || bad "app:reqid" "nothing reads X-Request-ID; then two lines of one request cannot be tied together"

  # A hint, not a verdict. Whether the lines really are JSON is decided by
  # reading the container's stdout — the `logs` section — because a file can
  # import json, use it for something else, and still log plain text. Measured:
  # the broken fixture does exactly that and passed this check.
  has "$a" 'json\.dumps|JSONFormatter|json_lines|jsonlogger' \
    && ok "app:json-hint" "something in the application builds JSON (the `logs` section decides whether the log lines are)" \
    || warn "app:json-hint" "nothing here looks like it formats JSON; the `logs` section reads the real output and will say so"

  # The one that fails on purpose. This reads the LABEL LISTS, not the file, so
  # a request id mentioned in a log call is fine and a request id handed to a
  # metric is not.
  sect "labels that cannot grow without end"
  local verdict
  verdict=$(python3 - "$APP" <<'PY'
import ast, sys
UNBOUNDED = {"request_id", "requestid", "rid", "trace_id", "uuid", "user",
             "user_id", "email", "session", "sku", "id", "ip", "remote_addr",
             "path", "url", "query"}
try:
    tree = ast.parse(open(sys.argv[1]).read())
except Exception as exc:
    print("ERR cannot parse the application: %s" % exc); raise SystemExit
bad, seen = [], []
for node in ast.walk(tree):
    if not isinstance(node, ast.Call):
        continue
    fn = node.func
    name = getattr(fn, "id", None) or getattr(fn, "attr", None)
    if name not in {"Counter", "Gauge", "Histogram", "Summary"}:
        continue
    labels = []
    # positional third argument, or labelnames=
    if len(node.args) >= 3 and isinstance(node.args[2], (ast.List, ast.Tuple)):
        labels = node.args[2].elts
    for kw in node.keywords:
        if kw.arg == "labelnames" and isinstance(kw.value, (ast.List, ast.Tuple)):
            labels = kw.value.elts
    for el in labels:
        if isinstance(el, ast.Constant) and isinstance(el.value, str):
            seen.append(el.value)
            if el.value.lower() in UNBOUNDED:
                bad.append(el.value)
print(("BAD " + ",".join(sorted(set(bad)))) if bad else ("OK " + ",".join(seen)))
PY
)
  case "$verdict" in
    OK*)  ok "labels:bounded" "metric labels: ${verdict#OK }" ;;
    BAD*) bad "labels:bounded" "${verdict#BAD } is a metric label, and its values are unbounded. Every distinct value is a time series kept for the whole retention window; it belongs in the log line, where it costs one string" ;;
    *)    warn "labels:bounded" "${verdict#ERR }" ;;
  esac

  sect "one route per copy, and one rule that closes it"
  # Comments stripped: a template that explains what it should have done, and
  # does not do it, must not pass.
  # `.tftpl` AND `.conf` -- see the note in lab-05/verify.sh. A server config
  # with nothing to interpolate is a plain file, and the handout asks for the
  # folder, not the extension.
  local mtpl; mtpl=$(cat "$LAB"/modules/*/*.tftpl "$LAB"/modules/*/*.conf 2>/dev/null | sed 's/^[[:space:]]*#.*//')
  if has "${mtpl:-}" 'metrics'; then
    ok "nginx:copy-route" "the environment's proxy has a metrics route"
    # The route has to be generated, which means the metrics LOCATION line
    # itself carries a template interpolation. Testing only for `%{ for`
    # anywhere in the file passes on the upstream loop that was already there —
    # measured on the broken fixture, which had one metrics route for the whole
    # environment and passed.
    if grep -qE 'location[^\n]*metrics[^\n]*\$\{' <<<"${mtpl:-}"; then
      ok "nginx:copy-generated" "the metrics route is generated per copy, from the same list the upstream comes from"
    else
      bad "nginx:copy-generated" "the metrics route is not generated per copy — there is one metrics route for the whole environment, so the scrape goes through your load balancer. Two copies counting in two processes behind one address is a counter that appears to go backwards, and every rate built on it is wrong"
    fi
  else
    bad "nginx:copy-route" "no metrics route in the environment's proxy template"
  fi

  local etpl; etpl=$(cat "$LAB"/edge/*.tftpl "$LAB"/edge/*.conf 2>/dev/null | sed 's/^[[:space:]]*#.*//')
  # The VARIABLE, not the header name: every proxy_pass block sets
  # `proxy_set_header X-Forwarded-For`, so matching the name passes on a file
  # with no guard in it at all. Measured on the broken fixture.
  if has "${etpl:-}" '\$http_x_forwarded_for'; then
    ok "nginx:guard" "the front door reads \$http_x_forwarded_for, which is what distinguishes the scraper from the internet"
  else
    bad "nginx:guard" "nothing in the front door TESTS \$http_x_forwarded_for. Caddy sets that header on everything from outside and the scraper's loopback fetch does not — reading it is the only thing that tells the two callers apart"
  fi
  if has "${etpl:-}" 'return[[:space:]]+(403|404)'; then
    ok "nginx:refused" "something is refused outright"
  else
    bad "nginx:refused" "no 403 or 404 anywhere in the front door — then /metrics is public"
  fi
  # Order matters: nginx tries regex locations in the order they appear, so a
  # general environment route written first swallows /metrics.
  local firstm firstg
  firstm=$(grep -nE 'location[^;]*metrics' <<<"${etpl:-}" | head -1 | cut -d: -f1)
  firstg=$(grep -nE 'location[[:space:]]*~[^;]*\$' <<<"${etpl:-}" | grep -v metrics | head -1 | cut -d: -f1)
  if [ -n "$firstm" ] && [ -n "$firstg" ]; then
    if [ "$firstm" -lt "$firstg" ]; then
      ok "nginx:order" "the metrics location is written above the general environment route"
    else
      bad "nginx:order" "the general environment route (line $firstg) comes before the metrics location (line $firstm). nginx tries regex locations in order, so the general one answers /metrics and your rule never runs"
    fi
  fi

  sect "the report"
  if [ -f lab-06/QUERIES.md ]; then
    local q; q=$(cat lab-06/QUERIES.md)
    ok "queries:present" "lab-06/QUERIES.md is there"
    has "$q" 'histogram_quantile' \
      && ok "queries:p95" "a quantile is read out of the histogram" \
      || bad "queries:p95" "no histogram_quantile in QUERIES.md"
    has "$q" 'rate\(' \
      && ok "queries:rate" "a rate is taken, not a raw counter" \
      || bad "queries:rate" "no rate() — a counter's value is meaningless without one"
    has "$q" 'sum[[:space:]]*by|sum[[:space:]]*\(' \
      && ok "queries:aggregate" "the queries aggregate, which they must: there are two copies per environment" \
      || bad "queries:aggregate" "nothing aggregates over copy. rate(app_requests_total{env=\"prod\"}[5m]) returns two answers and neither is your request rate"
    local n; n=$(grep -c '```' lab-06/QUERIES.md || true)
    [ "${n:-0}" -ge 6 ] \
      && ok "queries:three" "three or more queries with their answers" \
      || warn "queries:three" "fewer than three query blocks with answers beside them"
  else
    bad "queries:present" "no lab-06/QUERIES.md"
  fi
}

# ── section · live ───────────────────────────────────────────────────────────
section_live() {
  local base; base=$(live_base) || { warn "live:base" "no login and no --base; skipping"; return; }
  sect "from the internet: $base"

  local e c
  for e in $ENVS; do
    c=$(code "$base/$e/health")
    [ "$c" = 200 ] \
      && ok "live:$e:health" "/$e/health answers 200 to anybody, as it should" \
      || bad "live:$e:health" "/$e/health answered $c — re-run your pipeline before reading anything else"
  done

  # The whole of section 2, from the outside: this request went through Caddy,
  # so it carries X-Forwarded-For, so the rule must refuse it. 404 counts —
  # refusing to admit the route exists is a defensible answer.
  # Is there a proxy in front of this base at all? On the course server the
  # public URL is https://grizik.tech/<login>/ and Caddy sets X-Forwarded-For on
  # everything it forwards, so a bare request from outside ALWAYS carries it.
  # Against http://127.0.0.1:port there is no Caddy, a bare request carries no
  # header, and it is then indistinguishable from the scraper's own loopback
  # fetch — which the rule is supposed to admit. Demanding a refusal there asks
  # the student to break the scrape, so the bare leg is only judged when the
  # base really is fronted.
  local fronted=no
  case "$base" in https://*) fronted=yes ;; esac
  for e in $ENVS; do
    local paths p okd=0 want=0 seen="" bare_open=no
    paths="/$e/metrics /$e/metrics/0"
    for p in $paths; do
      # Plain, as a visitor: behind Caddy this request arrives with
      # X-Forwarded-For already set, so the rule must refuse it.
      c=$(code "$base$p"); seen="$seen $p=$c"
      case "$c" in
        403|404|401) [ "$fronted" = yes ] && { okd=$((okd+1)); want=$((want+1)); } ;;
        *) if [ "$fronted" = yes ]; then want=$((want+1)); else bare_open=yes; fi ;;
      esac
      # And again with the header set here, which is what anything in front of
      # you does. This leg is the guard itself and is judged everywhere.
      c=$(code -H 'X-Forwarded-For: 203.0.113.9' "$base$p"); seen="$seen xff$p=$c"; want=$((want+1))
      case "$c" in 403|404|401) okd=$((okd+1)) ;; esac
    done
    if [ "$okd" = "$want" ] && [ "$fronted" = no ] && [ "$bare_open" = yes ]; then
      warn "live:$e:closed" "the guard refuses a forwarded request:$seen — but $base has no proxy in front of it, so a bare request here looks exactly like the scraper's loopback fetch and cannot be judged. Graded against your public https URL."
    elif [ "$okd" = "$want" ]; then
      ok "live:$e:closed" "metrics refused from the internet:$seen"
    else
      bad "live:$e:closed" "metrics are readable from the internet:$seen — /metrics tells a stranger your traffic, your error rate and your route names"
    fi
  done
}

# ── section · platform ──────────────────────────────────────────────────────
section_platform() {
  [ -n "$LOGIN" ] || { warn "obs:login" "no login known; skipping"; return; }
  sect "what the platform holds about $LOGIN"

  local j rows min q
  q="scrape_samples_scraped{student='$LOGIN'}"
  j=$(promql "$q")
  read -r rows min <<<"$(promstat "$j")"
  if [ "${rows:-0}" = 0 ]; then
    bad "obs:targets" "the platform has no scrape result for student=\"$LOGIN\" at all. Check $OBS/api/v1/targets — and remember the platform hides the most recent thirty seconds of every query, so a stack deployed a minute ago is still arriving"
  else
    ok "obs:targets" "$rows target(s) have a scrape result; the lab expects 4"
  fi
  if [ "${rows:-0}" -ge 4 ] && python3 -c "import sys;sys.exit(0 if float('${min:-0}')>0 else 1)"; then
    ok "obs:samples" "every target delivered metrics; the smallest sample count is $min"
  elif [ "${rows:-0}" -gt 0 ]; then
    bad "obs:samples" "$rows target(s) answered and the smallest sample count is $min. Zero samples with up == 1 is the error this lab warns about: an empty body and a 404 page both parse as a successful scrape containing nothing"
  fi

  # Per environment, so a student with one working environment is told which.
  local e
  for e in $ENVS; do
    q="scrape_samples_scraped{student='$LOGIN',env='$e'}"
    read -r rows min <<<"$(promstat "$(promql "$q")")"
    if [ "${rows:-0}" -ge 2 ] && python3 -c "import sys;sys.exit(0 if float('${min:-0}')>0 else 1)"; then
      ok "obs:$e" "both copies of $e are delivering metrics"
    else
      bad "obs:$e" "$e has $rows copy/copies reporting, smallest sample count $min. The platform asks for /$e/metrics/0 and /$e/metrics/1"
    fi
  done

  sect "and the metrics are the shape the lab asked for"
  q="sum by (env) (app_requests_total{student='$LOGIN'})"
  read -r rows min <<<"$(promstat "$(promql "$q")")"
  [ "${rows:-0}" -ge 1 ] \
    && ok "obs:counter" "a request counter arrived for $rows environment(s)" \
    || bad "obs:counter" "no app_requests_total (or it is named something this check cannot find). The grader looks for app_requests_total, app_errors_total and app_request_seconds_bucket"
  q="count(app_request_seconds_bucket{student='$LOGIN'})"
  read -r rows min <<<"$(promstat "$(promql "$q")")"
  [ "${rows:-0}" -ge 1 ] \
    && ok "obs:histogram" "a histogram arrived: $min bucket series" \
    || bad "obs:histogram" "no app_request_seconds_bucket — a histogram is what makes a p95 possible"
  q="count(app_errors_total{student='$LOGIN'})"
  read -r rows min <<<"$(promstat "$(promql "$q")")"
  [ "${rows:-0}" -ge 1 ] \
    && ok "obs:errors" "an error counter arrived" \
    || warn "obs:errors" "no app_errors_total; an error counter that has never moved still has to exist"

  # Cardinality, measured rather than lectured about.
  sect "cardinality, and the label that must not be there"
  local labels
  local sel="{student='$LOGIN'}"
  labels=$(hit --data-urlencode "match[]=$sel" --get "$OBS/api/v1/series" | python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "{}")
except Exception: d={}
r=d.get("data") or []
ks=set()
for s in r: ks.update(s.keys())
print(len(r), ",".join(sorted(ks)))')
  local nseries; nseries=${labels%% *}
  local keys; keys=${labels#* }
  if grep -qE '(^|,)(request_id|rid|trace_id|session|uuid)(,|$)' <<<"$keys"; then
    bad "obs:no-reqid" "a request id is a label on your series ($keys). This section fails on it deliberately: it is unbounded, and each value is a series kept for ninety days"
  else
    ok "obs:no-reqid" "no unbounded id among the labels: $keys"
  fi
  if [ "${nseries:-0}" -le 400 ]; then
    ok "obs:series" "$nseries series for this student"
  else
    warn "obs:series" "$nseries series for this student, which is a lot for six routes and two environments. Something is labelled with a value that grows"
  fi
}

# ── section · logs ──────────────────────────────────────────────────────────
# The only section that needs the certificate: a log line left the process and
# went nowhere, so the only place to read it is the machine it happened on.
section_logs() {
  sect "the container's own stdout"
  if [ -z "${DOCKER_HOST:-}" ]; then
    warn "logs:host" "no DOCKER_HOST; this section needs the run's certificate (catshop-cert) and was skipped"
    return
  fi
  if ! docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then
    bad "logs:host" "the engine did not answer through this run's certificate"
    return
  fi

  # Every container that is the application, in both environments, and NOT the
  # whole space: a space with another stack in it would otherwise have this
  # check reading somebody else's logs and reporting the id missing. Found
  # exactly that way while testing on a machine running two stacks at once.
  #
  # Naming is the student's business and no handout asks for a particular word,
  # so this cannot match on one. It used to match `app` alone, and on
  # 2026-12-16 thirteen spaces were running a complete lab 5: twelve had called
  # their copies `*-app-N` and one had called them `prod-web-0`,
  # `integration-web-1` -- which is the word lab 4's own handout used. That
  # student would have been told "Nothing is deployed, so there is nothing to
  # read" with nine containers up.
  #
  # So: take everything, and remove the roles we CAN name, because the parts
  # that are not the application are the parts the lab names for you -- a proxy,
  # a front door, a database. What is left is the application, whatever the
  # student called it.
  local names
  names=$(docker ps --format '{{.Names}}' 2>/dev/null \
          | { grep -vEi 'proxy|edge|front|caddy|nginx-lb|(^|[-_])lb([-_]|$)|db|postgres|pgsql|redis|exporter|victoria|grafana|prometheus' || true; } \
          | head -12)
  if [ -z "$names" ]; then
    # Say what was actually there. "Nothing is deployed" is a guess, and it was
    # the wrong guess for the student above.
    local running; running=$(docker ps --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')
    if [ -n "$running" ]; then
      bad "logs:containers" "every running container looks like a proxy, a front door or a database, so there is no application to read: $running"
    else
      bad "logs:containers" "nothing is running, so there is nothing to read"
    fi
    return
  fi
  ok "logs:containers" "$(wc -l <<<"$names" | tr -d ' ') application container(s) running"

  # Drive one request with an id we chose, through the public URL, so there is
  # a line to look for and we know what it should say.
  local base rid
  base=$(live_base) || base=""
  rid="grader-$(date +%s)-$RANDOM"
  if [ -n "$base" ]; then
    # Three requests, because ordinary traffic is load balanced: two copies
    # means the lines for one id can be spread across two containers, and the
    # count below adds them up rather than looking in one place.
    hit -H "X-Request-ID: $rid" "$base/integration/cats" >/dev/null
    hit -H "X-Request-ID: $rid" "$base/integration/cats" >/dev/null
    hit -H "X-Request-ID: $rid" "$base/integration/visits" >/dev/null
    # The line has to be written, flushed, and read back out of the engine.
    # Without this the check raced the log and failed with the id visible in
    # `docker logs` a second later.
    sleep 2
  fi

  local n name json=0 notjson=0 found=0 sample=""
  for name in $names; do
    local out; out=$(docker logs --tail 200 "$name" 2>&1)
    [ -n "$out" ] || continue
    local counts
    counts=$(python3 -c '
import json,sys
j=n=0
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        o=json.loads(line)
        j += 1 if isinstance(o,dict) else 0
    except Exception:
        n += 1
print(j,n)' <<<"$out")
    json=$((json + ${counts%% *}))
    notjson=$((notjson + ${counts##* }))
    if grep -q "$rid" <<<"$out"; then
      found=$((found + $(grep -c "$rid" <<<"$out")))
      [ -n "$sample" ] || sample=$(grep "$rid" <<<"$out" | head -1)
    fi
  done

  if [ "$json" -gt 0 ] && [ "$notjson" = 0 ]; then
    ok "logs:json" "all $json recent lines are JSON objects"
  elif [ "$json" -gt 0 ]; then
    bad "logs:json" "$notjson of $((json+notjson)) recent lines are not JSON. Every line, including the ones the framework and the startup write — a log nobody can parse is a log nobody will query"
  else
    bad "logs:json" "no JSON lines at all in the last 200 lines of any container"
  fi

  if [ "${found:-0}" -ge 2 ]; then
    ok "logs:request-id" "$found lines carry the id this check sent, so one request is one grep"
    log "    ${D}${sample:0:160}${N}"
  elif [ "${found:-0}" = 1 ]; then
    bad "logs:request-id" "only one line carries the request id. The id has to appear on every line that belongs to the request — one line is a log entry, several are a story"
  else
    bad "logs:request-id" "no line carries the X-Request-ID that was sent with the request ($rid). Either the header is not read, or the id is not logged, or the request never reached the application"
  fi
}

case "$SECTION" in
  files)    section_files ;;
  live)     section_live ;;
  platform) section_platform ;;
  logs)     section_logs ;;
esac
emit_report "$SECTION"
[ "${BONUS:-0}" = 1 ] && exit 0
[ "$FAIL" -eq 0 ]
