#!/usr/bin/env bash
# Deploy Luna Sentia, or Sentia and one app, with luna.sh as a fresh clone would, then check that it works: every
# port answers its health check, the owner can sign in, a signed-in page knows them, and the MCP servers turn away
# a request without a token. CI runs this on a runner without a GPU (.github/workflows/deploy-sentia.yml and deploy-app.yml).
#
#   ci/run-check.sh ROOT APP
#
# ROOT holds Luna_Sentia and, for an app, Luna_<App>. APP is sentia (Sentia alone) or an app's short name.
# The images are the released ones each docker-compose.yaml names, except for the repository CI runs for
# (UNDER_TEST, its short name): that one runs the images of its commit SHA. The Images workflow publishes
# :<sha> for each service the push changed, so a changed service waits for it (BEFORE is the commit before the
# push); an unchanged one runs :latest, the newest build of main.
set -uo pipefail

ROOT="$(cd "$1" && pwd)"
APP="${2,,}"
UNDER_TEST="${UNDER_TEST:-}"
SHA="${SHA:-}"
BEFORE="${BEFORE:-}"
SENTIA_DIR="$ROOT/Luna_Sentia"
OWNER="ghcr.io/pranjallk1995"
WAIT_MINUTES=40
JAR="$(mktemp)"
failures=()

log() { printf '\033[1;35m[check]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[check] FAILED:\033[0m %s\n' "$*"; failures+=("$*"); }
pass() { printf '\033[1;32m[check] ok:\033[0m %s\n' "$*"; }

app_dir() {
    local dir name
    for dir in "$ROOT"/Luna_*; do
        name="${dir##*/Luna_}"
        [[ ${name,,} == "$1" ]] && { echo "$dir"; return; }
    done
    echo "$ROOT/Luna_${1^}"
}

published() { docker manifest inspect "$1" >/dev/null 2>&1; }

# Did this push change the folder the image $1 is built from (or the Images workflow)?
changed() {
    local dir="$1" folder="$2"
    [[ -n $BEFORE && -n $SHA ]] && git -C "$dir" cat-file -e "$BEFORE^{commit}" 2>/dev/null || return 1
    ! git -C "$dir" diff --quiet "$BEFORE" "$SHA" -- "$folder" .github/workflows/images.yml
}

# Pull the images an app's docker-compose.yaml names (only those of the services listed after the folder, if any);
# for the repository under test, its commit's images, tagged with the names Compose and Swarm look for.
pull_images() {
    local dir="$1" app="$2" image repo folder chosen attempt
    shift 2
    for image in $(docker compose --project-directory "$dir" -f "$dir/docker-compose.yaml" config --images "$@" \
                   2>/dev/null | sort -u); do
        [[ $image == "$OWNER"/luna-* ]] || continue
        chosen="$image"
        if [[ $app == "$UNDER_TEST" && -n $SHA ]]; then
            repo="${image%:*}"
            folder="${repo##*/luna-"$app"-}"
            if published "$repo:$SHA"; then
                chosen="$repo:$SHA"
            elif changed "$dir" "$folder"; then
                log "$repo:$SHA: waiting for the Images workflow to publish this commit's build"
                for attempt in $(seq 1 $((WAIT_MINUTES * 2))); do
                    published "$repo:$SHA" && break
                    sleep 30
                done
                published "$repo:$SHA" || { fail "$repo:$SHA was not published within $WAIT_MINUTES minutes"; return 1; }
                chosen="$repo:$SHA"
            elif published "$repo:latest"; then
                chosen="$repo:latest"
            fi
        fi
        log "Pulling $chosen${chosen:+ }$([[ $chosen != "$image" ]] && echo "(runs as $image)")"
        docker pull --quiet "$chosen" >/dev/null || { fail "could not pull $chosen"; return 1; }
        [[ $chosen == "$image" ]] || docker tag "$chosen" "$image"
    done
}

# GET (or the method in $4) url $2 until its status matches the pattern $3, for up to 3 minutes; with a 5th
# argument "signed-in", as the signed-in owner.
expect_status() {
    local what="$1" url="$2" want="$3" method="${4:-GET}" code="" deadline=$((SECONDS + 180)) cookies=()
    [[ ${5:-} == signed-in ]] && cookies=(-b "$JAR")
    while ((SECONDS < deadline)); do
        code="$(curl -s -o /dev/null -w '%{http_code}' -X "$method" --max-time 10 "${cookies[@]}" "$url")"
        [[ $code =~ ^($want)$ ]] && { pass "$what ($method $url: $code)"; return 0; }
        sleep 3
    done
    fail "$what ($method $url answered ${code:-nothing}, wanted $want)"
}

# The default owner's one-click sign-in (no Google OAuth set up), as a browser on this machine makes it; leaves the
# session cookie in $JAR.
sign_in() {
    local next="$1" form state code
    : >"$JAR"
    form="$(curl -s -c "$JAR" -b "$JAR" "http://localhost:19001/login?next=$(printf %s "$next" | jq -sRr @uri)")"
    state="$(sed -n "s/.*name='state' value='\([^']*\)'.*/\1/p" <<<"$form")"
    [[ -n $state ]] || { fail "the sign-in page offers no one-click owner sign-in"; return 1; }
    code="$(curl -s -o /dev/null -w '%{http_code}' -c "$JAR" -b "$JAR" --data-urlencode "state=$state" \
        http://localhost:19001/login/owner)"
    [[ $code == 303 ]] && grep -q luna_sso "$JAR" \
        && pass "the owner signs in with one click (back to $next)" \
        || fail "the owner's sign-in answered $code without a session"
}

check_sentia() {
    log "Checking Luna Sentia"
    expect_status "sign-on is healthy" http://localhost:19001/health 200
    expect_status "the model monitor is healthy" http://localhost:19002/health 200
    # The apps' way to Ollama: through the monitor, at luna-sentia-ollama on Sentia's network.
    if docker exec luna_sentia-auth-1 python -c "import urllib.request; urllib.request.urlopen('http://luna-sentia-ollama:11434/api/version', timeout=10)" 2>/dev/null; then
        pass "Ollama answers through the monitor"
    else
        fail "Ollama does not answer through the monitor"
    fi
    expect_status "the proxy serves Adminer" http://localhost:19000/ 200
    expect_status "Sentia's MCP server wants a token" http://localhost:18003/mcp 401 POST
    sign_in "http://localhost:19001/"
    if curl -s -b "$JAR" http://localhost:19001/ | grep -q "Signed in to every Luna app"; then
        pass "sign-on knows the signed-in owner"
    else
        fail "sign-on does not know the signed-in owner"
    fi
    local db
    for db in lunaauth lunamonitor lunavisia lunavita lunalumia lunafiora lunavibia lunascientia lunasocia; do
        docker exec luna_sentia-postgres-1 psql -U sentia -d sentia -tAc \
            "SELECT 1 FROM pg_database WHERE datname = '$db'" 2>/dev/null | grep -q 1 \
            || fail "PostgreSQL has no $db database"
    done
    pass "PostgreSQL holds every app's database"
    check_graph_browser
    [[ -n $(docker ps -q --filter name=luna_sentia-sonarqube-1) ]] && check_sonarqube
}

# The owner's session from the cookie jar, as a header: with Host: set, curl would match the jar against that host
# and send nothing.
session_cookie() { echo "Cookie: luna_sso=$(awk '$6 == "luna_sso" { print $7 }' "$JAR")"; }

# Neo4j Browser on a public hostname: only the owner gets through, and the proxy signs their queries in to the graph.
check_graph_browser() {
    local public=(-H "Host: neo4j.luna.test") answer
    : >"$JAR"
    [[ $(curl -s -o /dev/null -w '%{http_code}' "${public[@]}" http://localhost:19004/browser/) == 401 ]] \
        && pass "Neo4j Browser on a public hostname turns away a stranger" || fail "Neo4j Browser let a stranger through"
    sign_in "http://localhost:19001/"
    answer="$(curl -s -o /dev/null -w '%{redirect_url}' "${public[@]}" -H "$(session_cookie)" -H 'Accept: text/html' \
        http://localhost:19004/browser/)"
    [[ $answer == *"connectURL=https://neo4j@neo4j.luna.test"* ]] && pass "Neo4j Browser opens connecting over HTTPS as neo4j" \
        || fail "Neo4j Browser did not open with its connection: ${answer:-no redirect}"
    answer="$(curl -s "${public[@]}" -H "$(session_cookie)" -H 'Content-Type: application/json' \
        -d '{"statement":"RETURN 1 AS one"}' http://localhost:19004/db/neo4j/query/v2)"
    [[ $answer == *'"values":[[1]]'* ]] && pass "the proxy signs the owner's graph queries in, with no password from them" \
        || fail "the owner's graph query was not signed in: ${answer:0:200}"
}

# SonarQube on a public hostname: Sentia's sign-on lets only the owner in, as an administrator; a stranger, or one who
# sends SonarQube's login header themselves, is stopped at the proxy.
check_sonarqube() {
    local public=(-H "Host: sonar.luna.test") deadline=$((SECONDS + 600)) me
    until curl -s --max-time 5 http://localhost:19003/api/system/status | grep -q '"status":"UP"'; do
        ((SECONDS < deadline)) || { fail "SonarQube did not start within 10 minutes"; return; }
        sleep 10
    done
    pass "SonarQube is up behind the proxy"
    : >"$JAR"
    [[ $(curl -s -o /dev/null -w '%{http_code}' "${public[@]}" http://localhost:19003/projects) == 401 ]] \
        && pass "SonarQube on a public hostname turns away a stranger" || fail "SonarQube let a stranger through"
    [[ $(curl -s -o /dev/null -w '%{http_code}' "${public[@]}" -H "X-Forwarded-Login: admin" \
         http://localhost:19003/api/users/current) == 401 ]] \
        && pass "a forged login header does not get past the proxy" || fail "a forged login header got past the proxy"
    sign_in "http://localhost:19001/"
    me="$(curl -s -H "$(session_cookie)" "${public[@]}" http://localhost:19003/api/users/current)"
    if [[ $me == *'"login":"owner"'* && $me == *'"isLoggedIn":true'* && $me == *'"admin"'* ]]; then
        pass "SonarQube signs the owner in from Luna's sign-on, as an administrator"
    else
        fail "SonarQube did not sign the owner in: ${me:0:300}"
    fi
}

# The ports Sentia's proxy serves for the app, as "port kind" lines (kind: ui or mcp), from its Caddyfile.
app_ports() {
    awk -v app="$1" '
        /^:[0-9]+ \{/ { port = substr($1, 2) }
        $1 == "reverse_proxy" && $2 ~ "^luna-" app "-(ui|mcp)[-:]" {
            kind = $2; sub("^luna-" app "-", "", kind); sub(/[-:].*/, "", kind); print port, kind
        }' "$SENTIA_DIR/proxy/Caddyfile" | sort -u
}

check_app() {
    local app="$1" port kind ports=0 session
    log "Checking Luna ${app^}"
    while read -r port kind; do
        ports=$((ports + 1))
        expect_status "${app^} $kind is healthy" "http://localhost:$port/health" 200
        if [[ $kind == mcp ]]; then
            expect_status "${app^}'s MCP server wants a token" "http://localhost:$port/mcp" 401 POST
            continue
        fi
        sign_in "http://localhost:$port/"
        if [[ $app == socia ]]; then
            expect_status "${app^} knows the signed-in owner" "http://localhost:$port/api/owner" 200 GET signed-in
            continue
        fi
        session="$(curl -s "http://localhost:$port/auth/session")"
        [[ $session == *'"signed_out"'* ]] && pass "${app^} sends a stranger to sign in" \
            || fail "${app^} did not report a stranger as signed out: ${session:0:200}"
        session="$(curl -s -b "$JAR" "http://localhost:$port/auth/session")"
        [[ -n $session && $session != *'"signed_out"'* && $session == \{* ]] && pass "${app^} knows the signed-in owner" \
            || fail "${app^} did not know the signed-in owner: ${session:0:200}"
    done < <(app_ports "$app")
    ((ports)) || fail "Sentia's proxy serves no port for Luna ${app^}"
}

# What went wrong, for the log: why a Swarm service has no task running, every container's state and the last
# lines of the unhealthy ones.
report() {
    local service
    for service in $(docker service ls --format '{{.Name}}' 2>/dev/null); do
        log "Tasks of $service:"
        docker service ps --no-trunc --format '{{.CurrentState}}  {{.Error}}' "$service" | head -5 | sed 's/^/    /'
    done
    log "Containers:"
    docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
    local name
    for name in $(docker ps -a --format '{{.Names}}'); do
        [[ $(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$name") \
            == "running healthy" || $(docker inspect -f '{{.State.Status}}{{if .State.Health}}x{{end}}' "$name") \
            == running ]] && continue
        log "The last lines of $name:"
        docker logs --tail 40 "$name" 2>&1 | sed 's/^/    /'
    done
}

main() {
    local dir started
    log "Deploying Luna Sentia${APP:+$([[ $APP != sentia ]] && echo " and Luna ${APP^}")} on this machine"
    pull_images "$SENTIA_DIR" sentia postgres auth monitor || { report; exit 1; }
    if [[ $APP != sentia ]]; then
        dir="$(app_dir "$APP")"
        [[ -f $dir/docker-compose.yaml ]] || { fail "no docker-compose.yaml in $dir"; exit 1; }
        pull_images "$dir" "$APP" || { report; exit 1; }
    fi
    # Only the small embedding model: enough for Ollama to hold a model, without the chat models' gigabytes.
    started=$SECONDS
    # SonarQube only when Sentia is deployed alone: it takes minutes to start, and its sign-in is Sentia's to test.
    if ! LUNA_SONARQUBE="$([[ $APP == sentia ]] && echo on || echo off)" SENTIA_MODELS="${SENTIA_MODELS:-qwen3-embedding:0.6b}" \
        "$SENTIA_DIR/luna.sh" start --no-pull $([[ $APP != sentia ]] && echo "$APP"); then
        fail "luna.sh start did not finish"
    else
        log "luna.sh started everything in $((SECONDS - started))s"
    fi
    check_sentia
    [[ $APP == sentia ]] || check_app "$APP"
    if ((${#failures[@]})); then
        report
        log "${#failures[@]} check(s) failed:"
        printf '  - %s\n' "${failures[@]}"
        exit 1
    fi
    log "Every check passed"
}

main
