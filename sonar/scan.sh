#!/usr/bin/env bash
# Analyse Luna apps with SonarQube, so its Projects page shows every app's code quality side by side.
#
#   scan.sh all|APP...    scan every Luna_<App> folder under /repos, or the named apps (visia, lumia, sentia, ...)
#   scan.sh --nightly     scan every app at SCAN_AT (03:00 by default), then every day after
#
# Runs in the sonar-scanner container (./luna.sh sonar, and Sentia's nightly sonar-scanner service). The folder that
# holds Luna_Sentia and the Luna_<App> folders is mounted read-only at /repos; each scan works in /tmp.
# Git stays on, so files git ignores (notebooks, results, .env) are never read, and new code is told from old.
#
# Signing in: SonarQube starts with admin/admin. A scan changes that, or the localhost default Luna-sentia-dev1, to
# SONAR_ADMIN_PASSWORD, then makes a token for itself and revokes it when it is done, so no token is stored anywhere.
# Coverage comes from sonar/coverage.sh (./luna.sh sonar runs it first): its reports for each app are mounted at
# /reports/<app>/coverage-<service>.xml; the nightly scan sends the latest ones.
# Every app is held to the quality gate "Luna way": Sonar way with tests covering at least 70% of the code, of new
# code and of the whole app. Each scan creates it if missing and makes it the default (ensure_gate).
set -euo pipefail

HOST="${SONAR_HOST_URL:-http://luna-sentia-sonarqube:9000}"
PASSWORD="${SONAR_ADMIN_PASSWORD:-Luna-sentia-dev1}"
REPOS=/repos
# Not code, or built from code. Tests are analysed as tests, apart from the code they test.
EXCLUDED='**/node_modules/**,**/dist/**,**/docs/**,**/notebooks/**,**/results/**,**/*.min.js,**/package-lock.json'
TESTS='**/tests/**,**/test_*.py,**/*.test.ts,**/*.test.tsx'
# Left out of coverage: React components and plain page scripts, checked by building and by looking at the page
# rather than by unit tests. Their code is still analysed for bugs and smells.
# Also left out: scripts run by hand to evaluate models, and Sentia's common/ (the master copy of the modules every
# app shares, tested inside each app that uses them).
COVERAGE_EXCLUDED='**/*.tsx,**/static/**/*.js,**/model_checks/**,**/model_evaluations/**,common/**'

log() { printf '%(%F %T)T [sonar] %s\n' -1 "$*"; }

json() { python3 -c "import json,sys; print(json.load(sys.stdin)$1)"; }

wait_until_up() {
    local i
    for i in $(seq 1 90); do
        if [[ $(curl -fs "$HOST/api/system/status" 2>/dev/null | json "['status']" 2>/dev/null) == UP ]]; then
            return 0
        fi
        ((i == 1)) && log "Waiting for SonarQube at $HOST to be up (its first start takes a few minutes)"
        sleep 10
    done
    log "SonarQube did not come up at $HOST"
    return 1
}

valid() { curl -fs -u "admin:$1" "$HOST/api/authentication/validate" | grep -q '"valid":true'; }

# SonarQube's admin password becomes SONAR_ADMIN_PASSWORD: from admin/admin the first time, or from the localhost
# default once .env sets its own.
sign_in() {
    local old
    if ! valid "$PASSWORD"; then
        for old in admin Luna-sentia-dev1; do
            [[ $old != "$PASSWORD" ]] && valid "$old" || continue
            log "Setting SonarQube's admin password to SONAR_ADMIN_PASSWORD (it was the default $old)"
            curl -fs -u "admin:$old" -X POST "$HOST/api/users/change_password" \
                --data-urlencode login=admin --data-urlencode "previousPassword=$old" \
                --data-urlencode "password=$PASSWORD" >/dev/null
            break
        done
    fi
    if ! curl -fs -u "admin:$PASSWORD" "$HOST/api/authentication/validate" | grep -q '"valid":true'; then
        log "SonarQube refused admin with SONAR_ADMIN_PASSWORD (LUNASENTIA_SONAR_PASSWORD in Sentia's .env)"
        return 1
    fi
    TOKEN_NAME="luna-scan-$(date +%s)"
    TOKEN=$(curl -fs -u "admin:$PASSWORD" -X POST "$HOST/api/user_tokens/generate" \
        --data-urlencode "name=$TOKEN_NAME" --data-urlencode type=GLOBAL_ANALYSIS_TOKEN | json "['token']")
    trap revoke EXIT
}

# The quality gate every app is held to: Sonar way (built in, and not editable), copied as "Luna way" with tests
# covering at least MIN_COVERAGE percent of the code, both of new code and of the whole app. Made the default.
GATE="Luna way"
MIN_COVERAGE=70

api() { curl -fs -u "admin:$PASSWORD" "$@"; }

ensure_gate() {
    local conditions id metric
    if ! api "$HOST/api/qualitygates/show" --get --data-urlencode "name=$GATE" >/dev/null; then
        log "Creating the quality gate $GATE: Sonar way with at least $MIN_COVERAGE% coverage"
        api -X POST "$HOST/api/qualitygates/copy" --data-urlencode "sourceName=Sonar way" --data-urlencode "name=$GATE" >/dev/null
    fi
    conditions="$(api "$HOST/api/qualitygates/show" --get --data-urlencode "name=$GATE" \
        | json "['conditions']" | python3 -c "import ast,sys; [print(c['id'], c['metric']) for c in ast.literal_eval(sys.stdin.read())]")"
    for metric in new_coverage coverage; do
        id="$(awk -v m="$metric" '$2 == m { print $1 }' <<<"$conditions")"
        if [[ -n $id ]]; then
            api -X POST "$HOST/api/qualitygates/update_condition" --data-urlencode "id=$id" \
                --data-urlencode "metric=$metric" --data-urlencode op=LT --data-urlencode "error=$MIN_COVERAGE" >/dev/null
        else
            api -X POST "$HOST/api/qualitygates/create_condition" --data-urlencode "gateName=$GATE" \
                --data-urlencode "metric=$metric" --data-urlencode op=LT --data-urlencode "error=$MIN_COVERAGE" >/dev/null
        fi
    done
    api -X POST "$HOST/api/qualitygates/set_as_default" --data-urlencode "name=$GATE" >/dev/null
}

revoke() {
    curl -fs -u "admin:$PASSWORD" -X POST "$HOST/api/user_tokens/revoke" --data-urlencode "name=$TOKEN_NAME" >/dev/null || true
}

# Every Luna_<App> folder that is a git repository, as short names (sentia, visia, ...). A wiki clone beside its
# app (Luna_Scientia.wiki) is not an app.
all_apps() {
    local dir
    for dir in "$REPOS"/Luna_*/; do
        [[ -d $dir/.git && $(basename "$dir") != *.* ]] && basename "$dir" | sed 's/^Luna_//' | tr '[:upper:]' '[:lower:]'
    done
}

repo_of() {
    local dir
    for dir in "$REPOS"/Luna_*/; do
        [[ $(basename "$dir" | sed 's/^Luna_//' | tr '[:upper:]' '[:lower:]') == "$1" ]] && { echo "${dir%/}"; return; }
    done
    return 1
}

scan_app() {
    local app="$1" repo name version args=()
    repo="$(repo_of "$app")" || { log "No Luna_${app^} folder in $REPOS"; return 1; }
    name="Luna ${app^}"
    version="$(git -C "$repo" describe --tags --abbrev=0 2>/dev/null || echo unreleased)"
    local reports
    reports="$(ls /reports/"$app"/coverage-*.xml 2>/dev/null | paste -sd, -)"
    [[ -n $reports ]] && args+=("-Dsonar.python.coverage.reportPaths=$reports")
    local lcov
    lcov="$(ls /reports/"$app"/lcov-*.info 2>/dev/null | paste -sd, -)"
    [[ -n $lcov ]] && args+=("-Dsonar.javascript.lcov.reportPaths=$lcov")
    log "Scanning $name ($version)"
    sonar-scanner \
        -Dsonar.host.url="$HOST" \
        -Dsonar.token="$TOKEN" \
        -Dsonar.projectKey="luna-$app" \
        -Dsonar.projectName="$name" \
        -Dsonar.projectVersion="$version" \
        -Dsonar.projectBaseDir="$repo" \
        -Dsonar.working.directory="/tmp/scannerwork/$app" \
        -Dsonar.sources=. \
        -Dsonar.exclusions="$EXCLUDED,$TESTS" \
        -Dsonar.coverage.exclusions="$COVERAGE_EXCLUDED" \
        -Dsonar.tests=. \
        -Dsonar.test.inclusions="$TESTS" \
        -Dsonar.test.exclusions="$EXCLUDED" \
        -Dsonar.python.version=3.12 \
        -Dsonar.qualitygate.wait=false \
        "${args[@]}" >"/tmp/scannerwork/$app.log" 2>&1 \
        && log "$name: done" \
        || { log "$name: the scan failed; its last lines:"; tail -n 15 "/tmp/scannerwork/$app.log"; return 1; }
}

scan() {
    local apps=("$@") app failed=()
    [[ ${apps[*]:-all} == all ]] && mapfile -t apps < <(all_apps)
    # Repositories belong to the host's user; git may only read them when told they are safe.
    git config --global --add safe.directory '*'
    mkdir -p /tmp/scannerwork
    wait_until_up
    sign_in
    ensure_gate || log "Could not set up the quality gate $GATE; scanning against the current default"
    for app in "${apps[@]}"; do
        scan_app "${app,,}" || failed+=("$app")
    done
    revoke
    trap - EXIT
    if ((${#failed[@]})); then
        log "Scanned all but: ${failed[*]}"
        return 1
    fi
    log "Scanned ${apps[*]}: see $HOST/projects (http://localhost:19003 on this machine)"
}

nightly() {
    local at="${SCAN_AT:-03:00}" now next
    while true; do
        now=$(date +%s)
        next=$(date -d "today $at" +%s)
        ((next > now)) || next=$(date -d "tomorrow $at" +%s)
        log "Next scan of every app: $(date -d "@$next" '+%F %R %Z')"
        sleep $((next - now))
        scan || log "The nightly scan did not finish; it runs again tomorrow"
    done
}

if [[ ${1:-} == --nightly ]]; then
    nightly
else
    scan "$@"
fi
