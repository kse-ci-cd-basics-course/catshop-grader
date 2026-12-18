#!/usr/bin/env bash
#
# verify.sh — grade ONE section of lab 5. Everything is in this file.
#
#   ./verify.sh --section files        --path lab-05
#   ./verify.sh --section environments --path lab-05
#   ./verify.sh --section live         --path lab-05
#
#   files         the three roots and the pipeline, judged from the text.
#                 Touches nothing: no server, no token, no API.
#   environments  GitHub's own answer: the two environments, the rule on prod,
#                 and the deployments that were recorded.
#   live          the two public URLs, from the internet, with no certificate.
#
# `live` needs no credential at all, which is the pleasant consequence of the
# stack being published through Caddy: the grader is just a visitor. It reads
# the base URL from the repository owner, because that IS the path prefix.
#
# Flags: --path DIR · --base URL · --repo owner/name · --json · --bonus
# Exit 0 = nothing failed. A WARN is a judgement call for the pull request.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECTION=""; WORKDIR=""; JSON="${JSON:-0}"; BONUS=0
LIVE_BASE="${LIVE_BASE:-}"; REPO="${GITHUB_REPOSITORY:-}"
LIB="${LAB05_LIB:-0}"          # 1 = only define the functions, for tests

if [ "$LIB" = 0 ]; then
while [ $# -gt 0 ]; do
  case "$1" in
    --section) SECTION="${2:?--section needs a value}"; shift 2 ;;
    --path)    WORKDIR="${2:?--path needs a value}";    shift 2 ;;
    --base)    LIVE_BASE="${2:?--base needs a value}";  shift 2 ;;
    --repo)    REPO="${2:?--repo needs a value}";       shift 2 ;;
    --json)    JSON=1; shift ;;
    --bonus)   BONUS=1; shift ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done
case "$SECTION" in
  files|environments|live) : ;;
  "") echo "--section is required: files | environments | live" >&2; exit 2 ;;
  *)  echo "unknown section '$SECTION'" >&2; exit 2 ;;
esac
fi

export JSON
# shellcheck source=../common/lib.sh
. "$HERE/../common/lib.sh"

LAB="${WORKDIR:-lab-05}"            # read as a path from the repository root
EDGE="$LAB/edge"
ENVS="integration prod"
WF=".github/workflows/lab-05.yml"

# ── little readers ───────────────────────────────────────────────────────────
# Nothing here evaluates HCL. A check asks whether the text says a thing, which
# is enough for "is there a backend block" and deliberately not enough for "is
# this configuration correct" — that question is answered by `live`, against a
# stack that is really running.
tfcat() {  # tfcat <dir> — every .tf in one root, comments stripped
  local d="$1"
  [ -d "$d" ] || return 0
  cat "$d"/*.tf 2>/dev/null | sed 's/#.*//; s|//.*||'
}
has()  { grep -qE "$2" <<<"$1"; }
hit()  { curl -sS -m 10 -H 'Connection: close' "$@" 2>/dev/null; }
code() { curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Connection: close' "$1" 2>/dev/null; }
jfield() { python3 -c 'import json,sys;print(json.loads(sys.stdin.read() or "{}").get(sys.argv[1],""))' "$1" 2>/dev/null; }

gh_api() {  # gh_api <path> — authenticated when a token exists, anonymous otherwise
  local url="https://api.github.com/$1"
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl -sS -m 20 -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H "Accept: application/vnd.github+json" "$url" 2>/dev/null
  else
    curl -sS -m 20 -H "Accept: application/vnd.github+json" "$url" 2>/dev/null
  fi
}

# ── section · files ──────────────────────────────────────────────────────────
section_files() {
  sect "three roots, and one of them is not an environment"

  local e root
  [ -f "$LAB/app/Dockerfile" ] && ok "app:dockerfile" "lab-05/app/Dockerfile is there" \
    || bad "app:dockerfile" "no lab-05/app/Dockerfile — nothing builds the image"

  if [ -n "$(tfcat "$EDGE")" ]; then
    ok "root:edge" "lab-05/edge is a Terraform root"
  else
    bad "root:edge" "no Terraform in lab-05/edge — the front door owns the one published port and needs its own state"
  fi
  for e in $ENVS; do
    if [ -n "$(tfcat "$LAB/envs/$e")" ]; then
      ok "root:$e" "lab-05/envs/$e is a Terraform root"
    else
      bad "root:$e" "no Terraform in lab-05/envs/$e"
    fi
  done

  # One shape, called twice. Two roots that happen to contain the same text are
  # two roots that will drift apart, and the lab says so.
  local shared=0
  for e in $ENVS; do
    has "$(tfcat "$LAB/envs/$e")" 'module[[:space:]]+"' && shared=$((shared+1))
  done
  if [ "$shared" = 2 ]; then
    ok "envs:module" "both environments call a module, so an environment is defined once"
  else
    bad "envs:module" "$shared of 2 environment roots call a module — the two roots must share the shape they have in common, not a copy of it"
  fi

  sect "state: remote, locked, and no address in the file"
  for root in "$EDGE" "$LAB/envs/integration" "$LAB/envs/prod"; do
    local t; t="$(tfcat "$root")"
    [ -n "$t" ] || continue
    local name; name=$(basename "$root")
    if has "$t" 'backend[[:space:]]+"http"'; then
      ok "state:http:$name" 'backend "http" is declared'
    else
      bad "state:http:$name" "$root has no http backend — its state is on the runner, and the runner is deleted"
    fi
    if has "$t" 'lock_method' && has "$t" 'unlock_method'; then
      ok "state:verbs:$name" "lock_method and unlock_method, as this backend requires"
    else
      bad "state:verbs:$name" "$root is missing lock_method/unlock_method — the backend's defaults are the LOCK and UNLOCK verbs, which the server answers 405 to"
    fi
    # An address, and only an address: `address = "ghcr.io"` in a provider's
    # registry_auth is a different thing with the same attribute name, so the
    # test is the URL rather than the word.
    # `"http` and not `"https?://`: tfcat strips // comments, and the // in
    # https:// is the first thing it eats. Found by running this against the
    # broken fixture, where the check passed on a file with an address in it.
    if has "$t" 'address[[:space:]]*=[[:space:]]*"http'; then
      bad "state:partial:$name" "$root writes an address into the file; the pipeline supplies it at init, and a file with one address can only ever serve one state"
    else
      ok "state:partial:$name" "no address in the file — partial configuration, so one block serves three states"
    fi
  done

  sect "one published port, and it belongs to the front door"
  if has "$(tfcat "$EDGE")" 'ports[[:space:]]*\{'; then
    ok "port:edge" "the front door publishes a port"
  else
    bad "port:edge" "nothing in lab-05/edge publishes a port — then nothing in your space is reachable"
  fi
  local leaked=0
  for e in $ENVS; do
    has "$(tfcat "$LAB/envs/$e")" 'ports[[:space:]]*\{' && leaked=$((leaked+1))
  done
  # The module is where an environment is described, so look there too.
  local mod; mod=$(cat "$LAB"/modules/*/*.tf 2>/dev/null | sed 's/#.*//')
  has "${mod:-}" 'ports[[:space:]]*\{' && leaked=$((leaked+1))
  if [ "$leaked" = 0 ]; then
    ok "port:one" "no environment publishes a port of its own"
  else
    bad "port:one" "$leaked place(s) outside the front door publish a port. One port was issued to this space, and a second front door is one nobody is watching"
  fi
  if has "$(tfcat "$EDGE")" 'ip[[:space:]]*=' ; then
    ok "port:loopback" "the published port is bound to an address you chose, not to 0.0.0.0"
  else
    warn "port:loopback" "the ports block sets no ip — on the course box this must be 127.0.0.1, because Caddy is the only thing allowed to face the internet"
  fi

  sect "two copies, from one resource"
  if has "${mod:-}$(tfcat "$LAB/envs/integration")" 'count[[:space:]]*=|for_each[[:space:]]*='; then
    ok "copies:generated" "the copies come from count or for_each, not from two blocks that look alike"
  else
    bad "copies:generated" "no count or for_each describes the application copies — then the proxy's upstream list is typed, and it will disagree with reality"
  fi
  if grep -qE '%\{[[:space:]]*for' "$LAB"/modules/*/*.tftpl 2>/dev/null; then
    ok "copies:upstream" "the proxy configuration is generated from the copies"
  else
    warn "copies:upstream" "no loop in the environment's nginx template — raising the number of copies will not reach the proxy"
  fi

  sect "the image is pinned by digest"
  local alltf; alltf="$(tfcat "$LAB/envs/integration")$(tfcat "$LAB/envs/prod")${mod:-}"
  if has "$alltf" 'sha256'; then
    ok "image:digest" "a digest is required somewhere in the configuration"
  else
    warn "image:digest" "nothing in the Terraform insists on a digest — a validation block on the image variable is the cheapest place to make a tag impossible"
  fi

  sect "the front door starts before anything is behind it"
  # Comments out. The file's own explanation of why it needs a resolver
  # contains the word `resolver`, so a template with the directive deleted and
  # the comment left behind passed this check — measured on the broken fixture.
  # `.tftpl` AND `.conf`. The handout asks for `lab-05/edge/**` and never names
  # an extension, and a front door whose upstream names are literal has nothing
  # to interpolate -- so a plain `nginx.conf` is a correct answer, and this used
  # to read nothing at all for it. Found 2026-12-17: Anna-Yevtushenko wrote
  # `edge/nginx.conf` with `resolver`, `rewrite` and both routes in it, and every
  # check in this section failed while `section · live` passed 14 of 14 against
  # the same running front door. A files check that contradicts a live check is
  # wrong by construction.
  local etpl; etpl=$(cat "$EDGE"/*.tftpl "$EDGE"/*.conf 2>/dev/null | sed 's/^[[:space:]]*#.*//')
  if has "${etpl:-}" 'resolver'; then
    ok "edge:resolver" "a resolver is configured, so the upstream is looked up per request"
  else
    bad "edge:resolver" "no resolver in the front door's nginx. A literal upstream name is resolved once at startup and nginx refuses to start if it does not resolve — and this root is applied before either environment exists"
  fi
  if has "${etpl:-}" 'rewrite'; then
    ok "edge:rewrite" "the environment prefix is stripped before the request goes behind"
  else
    bad "edge:rewrite" "no rewrite in the front door's nginx. proxy_pass with a variable ignores the trailing-slash form, so /integration/health arrives at your application as /integration/health and something else answers it"
  fi

  sect "the pipeline"
  if [ -f "$WF" ]; then
    ok "wf:present" "$WF is there"
    local w; w=$(cat "$WF")
    local ws; ws=$(sed 's/#.*//' "$WF")
    for e in $ENVS; do
      if has "$ws" "name:[[:space:]]*$e|environment:[[:space:]]*$e"; then
        ok "wf:env:$e" "a job declares environment: $e"
      else
        bad "wf:env:$e" "no job declares environment: $e — then that environment's secrets are not readable and no deployment is recorded"
      fi
    done
    if has "$ws" 'needs:.*integration'; then
      ok "wf:promotion" "something waits for integration — prod is downstream of it"
    else
      bad "wf:promotion" "no job needs integration. prod must not start until integration deployed and answered"
    fi
    if has "$ws" 'id-token:[[:space:]]*write'; then
      ok "wf:oidc" "id-token: write is granted, so a certificate and a state token can be minted"
    else
      bad "wf:oidc" "no 'id-token: write' — without it there is no certificate, no state credential, and nothing deploys"
    fi
    if has "$ws" 'catshop-cert'; then
      ok "wf:cert" "the certificate action is used"
    else
      bad "wf:cert" "nothing mints a certificate; the deploy cannot reach your engine"
    fi
    if has "$ws" 'catshop-state'; then
      ok "wf:state" "the state action is used"
    else
      warn "wf:state" "catshop-state is not used — fine if you mint the state token yourself, as long as the address comes from the token and not from a file"
    fi
    # One build, and it is not in a deploy job. Counting is the honest check:
    # the grader cannot know which job is which, but it can know there is one.
    # `docker build ` with the space, so `docker buildx imagetools inspect` —
    # which resolves a digest and builds nothing — is not counted as a build.
    local builds; builds=$(grep -cE 'build-push-action|docker build[[:space:]]' "$WF" || true)
    if [ "${builds:-0}" -le 1 ]; then
      ok "wf:one-build" "the image is built in at most one place ($builds)"
    else
      bad "wf:one-build" "$builds places build an image. The bytes in prod must be the bytes integration ran, and a rebuild of the same commit is not the same bytes"
    fi
    if has "$ws" 'imagetools|outputs.digest|@sha256|\.digest'; then
      ok "wf:digest" "a digest is resolved and handed on"
    else
      bad "wf:digest" "nothing in the pipeline resolves a digest; a tag is a pointer somebody can move"
    fi
    if has "$ws" 'concurrency:'; then
      ok "wf:concurrency" "two runs of this workflow cannot race for one port and three locks"
    else
      warn "wf:concurrency" "no concurrency group — two runs on the same ref will fight over the state lock"
    fi
    if has "$w" '\$\{\{[[:space:]]*secrets\.'; then
      ok "wf:secrets" "secrets arrive through the secrets context"
    else
      warn "wf:secrets" "no secrets referenced — where does the database password come from?"
    fi
  else
    bad "wf:present" "no $WF — this file is the lab"
  fi

  sect "hygiene"
  if git ls-files "$LAB" 2>/dev/null | grep -qE '\.terraform/|\.tfstate$|\.tfstate\.backup$'; then
    bad "hygiene:state" "Terraform state or .terraform/ is committed. State is a credential store: it holds the generated passwords in plain text"
  else
    ok "hygiene:state" "no state and no provider cache in git"
  fi
  if git ls-files 2>/dev/null | grep -qxE "$LAB/\.env|\.env"; then
    bad "hygiene:env" "a .env file is committed"
  else
    ok "hygiene:env" "no committed .env"
  fi
  if grep -rniE '(password|secret|token)[[:space:]]*=[[:space:]]*"[^"$]{8,}"' "$LAB" --include='*.tf' 2>/dev/null | grep -vi 'description' | head -1 | grep -q .; then
    bad "hygiene:literal" "a literal-looking credential is assigned in a .tf file; values come from the environment, which is what sensitive variables are for"
  else
    ok "hygiene:literal" "no literal credential in the Terraform"
  fi

  sect "the report"
  if [ -f "$LAB/PROMOTION.md" ]; then
    local p; p=$(cat "$LAB/PROMOTION.md")
    has "$p" 'sha256:[0-9a-f]{64}' \
      && ok "promotion:digest" "PROMOTION.md carries a full digest" \
      || bad "promotion:digest" "PROMOTION.md has no sha256 digest in it — a tag does not say which bytes"
    local urls; urls=$(grep -coE 'https?://[^ )]+' "$LAB/PROMOTION.md" || true)
    [ "${urls:-0}" -ge 2 ] \
      && ok "promotion:urls" "$urls links — the deployments can be found" \
      || warn "promotion:urls" "fewer than two links; the two deployment entries from the Environments page belong here"
  else
    bad "promotion:present" "no $LAB/PROMOTION.md"
  fi
}

# ── section · environments ───────────────────────────────────────────────────
section_environments() {
  sect "what GitHub says about your environments"

  if [ -z "$REPO" ]; then
    warn "api:repo" "no repository known (--repo owner/name); skipping the API checks"
    return
  fi
  local body; body=$(gh_api "repos/$REPO/environments")
  local names; names=$(python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "{}")
except Exception: d={}
print(" ".join(e.get("name","") for e in (d.get("environments") or [])))' <<<"$body")

  if [ -z "$names" ]; then
    warn "api:list" "GitHub returned no environments. On a private repository this endpoint needs more than this token has, so this is a warning and not a failure — the live section is what proves the two environments exist"
    return
  fi
  ok "api:list" "environments: $names"

  local e
  for e in $ENVS; do
    if grep -qw "$e" <<<"$names"; then
      ok "env:$e" "the $e environment exists"
    else
      bad "env:$e" "there is no environment called $e — a folder with that name is not an environment"
    fi
  done

  local prod; prod=$(gh_api "repos/$REPO/environments/prod")
  local rules; rules=$(python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "{}")
except Exception: d={}
print(",".join(r.get("type","") for r in (d.get("protection_rules") or [])) or "none")' <<<"$prod")
  if [ "$rules" != none ] && [ -n "$rules" ]; then
    ok "prod:gate" "prod carries a protection rule: $rules"
  else
    warn "prod:gate" "prod has no protection rule. Free on a public repository and paid on a private one — if yours is private, one line in the pull request costs you nothing"
  fi
  local branch; branch=$(python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "{}")
except Exception: d={}
p=d.get("deployment_branch_policy")
print("none" if not p else ("protected" if p.get("protected_branches") else "custom"))' <<<"$prod")
  if [ "$branch" != none ]; then
    ok "prod:branch" "prod restricts which branch may deploy to it ($branch)"
  else
    warn "prod:branch" "any branch can deploy to prod. 'only from main' is a setting on the environment, not a line in your workflow"
  fi

  for e in $ENVS; do
    local n; n=$(gh_api "repos/$REPO/deployments?environment=$e&per_page=5" | python3 -c '
import json,sys
try: d=json.loads(sys.stdin.read() or "[]")
except Exception: d=[]
print(len(d) if isinstance(d,list) else 0)')
    if [ "${n:-0}" -ge 1 ]; then
      ok "deploy:$e" "$n deployment(s) recorded against $e"
    else
      bad "deploy:$e" "no deployment recorded against $e. A job with 'environment: {name, url}' records one; a job that only names a folder does not"
    fi
  done
}

# ── section · live ───────────────────────────────────────────────────────────
section_live() {
  local base="$LIVE_BASE"
  if [ -z "$base" ]; then
    local owner="${REPO%%/*}"
    [ -n "$owner" ] || owner="${GITHUB_REPOSITORY_OWNER:-}"
    [ -n "$owner" ] || { warn "live:base" "no base URL and no repository owner; skipping"; return; }
    base="https://grizik.tech/$owner"
  fi
  base="${base%/}"
  sect "the two environments, from the internet: $base"

  local c; c=$(code "$base/health")
  if [ "$c" = 200 ]; then
    ok "live:edge" "the front door answers /health"
  else
    bad "live:edge" "$base/health answered $c. Nothing is serving your port — re-run your pipeline; the space is collected after 48 idle hours"
  fi

  local e ready_i ready_p
  for e in $ENVS; do
    c=$(code "$base/$e/health")
    if [ "$c" = 200 ]; then
      ok "live:$e:health" "/$e/health answers"
    else
      bad "live:$e:health" "/$e/health answered $c. 502 means the route exists and the environment behind it does not — apply that environment"
      continue
    fi

    # Two copies, with patience. A copy that was still starting when the first
    # request arrived is benched by max_fails for fail_timeout, so a single
    # burst can land entirely on one copy. Measured, not theoretical.
    local seen=0 try
    for try in 1 2 3 4 5 6 7 8; do
      seen=$(for _ in 1 2 3 4 5 6 7 8; do hit "$base/$e/whoami"; echo; done \
             | python3 -c '
import json,sys
s=set()
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try: s.add(json.loads(line).get("instance"))
    except Exception: pass
print(len(s))')
      [ "${seen:-0}" -ge 2 ] && break
      sleep 3
    done
    if [ "${seen:-0}" -ge 2 ]; then
      ok "live:$e:copies" "$seen distinct copies answer /$e/whoami"
    else
      bad "live:$e:copies" "only $seen copy answers in $e. Two copies, from one resource, behind your proxy"
    fi

    local r; r=$(hit "$base/$e/ready")
    local cfg; cfg=$(jfield config <<<"$r")
    if [ -n "$cfg" ]; then
      ok "live:$e:ready" "/$e/ready reports configuration $cfg"
    else
      bad "live:$e:ready" "/$e/ready did not answer with a configuration hash"
    fi
    [ "$e" = integration ] && ready_i="$r" || ready_p="$r"
  done

  sect "two environments, or one wearing two names"
  if [ -n "${ready_i:-}" ] && [ -n "${ready_p:-}" ]; then
    local ci cp si sp gi gp
    ci=$(jfield config <<<"$ready_i"); cp=$(jfield config <<<"$ready_p")
    si=$(jfield secret <<<"$ready_i"); sp=$(jfield secret <<<"$ready_p")
    gi=$(jfield greeting <<<"$ready_i"); gp=$(jfield greeting <<<"$ready_p")
    if [ -n "$ci" ] && [ "$ci" != "$cp" ]; then
      ok "differ:config" "the configuration hashes differ ($ci vs $cp)"
    else
      bad "differ:config" "both environments report the configuration hash $ci. Every value they were given is identical, so this is one environment deployed twice"
    fi
    if [ -n "$si" ] && [ "$si" != "$sp" ] && [ "$si" != unset ] && [ "$sp" != unset ]; then
      ok "differ:secret" "the secret fingerprints differ ($si vs $sp)"
    elif [ "$si" = unset ] || [ "$sp" = unset ]; then
      bad "differ:secret" "an environment has no APP_SECRET at all (fingerprint: $si / $sp). A repository secret of the same name is NOT read by a job in an environment"
    else
      bad "differ:secret" "both environments hold the same secret value (fingerprint $si). Same name, two values — that is the mechanism"
    fi
    if [ -n "$gi" ] && [ "$gi" != "$gp" ]; then
      ok "differ:variable" "the environment variable differs ($gi vs $gp)"
    else
      bad "differ:variable" "CAT_GREETING is the same in both environments ($gi). The variable is the half of this that is not secret, and it still has to differ"
    fi
  fi

  sect "one artifact, in both places"
  local di dp
  di=$(hit "$base/integration/version" | jfield digest)
  dp=$(hit "$base/prod/version" | jfield digest)
  if [ -n "$di" ] && [ "$di" = "$dp" ]; then
    ok "promote:same" "both environments run $di"
  elif [ -z "$di" ] || [ -z "$dp" ]; then
    bad "promote:same" "/version did not report a digest in both environments (integration: ${di:-none}, prod: ${dp:-none})"
  else
    bad "promote:same" "integration runs $di and prod runs $dp. One of them is not what was tested"
  fi
  if grep -qE 'sha256:[0-9a-f]{64}' <<<"${di:-}"; then
    ok "promote:digest" "the running image is identified by digest"
  else
    bad "promote:digest" "the running image is '${di:-unknown}', which is not a digest. A tag is a pointer somebody can move"
  fi

  sect "two databases, and they are not each other's"
  local before after other
  before=$(hit "$base/integration/visits" | jfield visits)
  other=$(hit "$base/prod/visits" | jfield visits)
  hit "$base/integration/visits" >/dev/null
  hit "$base/integration/visits" >/dev/null
  after=$(hit "$base/integration/visits" | jfield visits)
  local other2; other2=$(hit "$base/prod/visits" | jfield visits)
  if [ -n "$before" ] && [ -n "$after" ] && [ "$after" -gt "$before" ] 2>/dev/null; then
    ok "db:writes" "integration's counter moved ($before to $after), so the database is real"
  else
    bad "db:writes" "/integration/visits did not count up (${before:-none} to ${after:-none}); the application is not reaching its database"
  fi
  if [ -n "$other" ] && [ -n "$other2" ] && [ $((other2 - other)) -le 1 ] 2>/dev/null; then
    ok "db:separate" "prod's counter did not follow integration's, so these are two databases"
  else
    warn "db:separate" "prod's counter moved while integration was being driven (${other} to ${other2}); if the two environments share a database, say so in the pull request"
  fi
}

case "$SECTION" in
  files)        section_files ;;
  environments) section_environments ;;
  live)         section_live ;;
esac
emit_report "$SECTION"
[ "${BONUS:-0}" = 1 ] && exit 0
[ "$FAIL" -eq 0 ]
