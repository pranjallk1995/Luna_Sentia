#!/usr/bin/env bash
# Measure how much of each Luna app's Python code its tests run, for SonarQube.
#
#   sonar/coverage.sh ROOT APP...
#
# ROOT holds Luna_Sentia and the Luna_<App> folders. For each service an app builds (each Compose service with a
# build context that has a tests folder), its tests run as CI runs them (python -m unittest discover -s tests, in
# the service's own image) under coverage.py, with the service's source mounted so the report names the repo's
# files. Reports go to Luna_Sentia/sonar/reports/<app>/coverage-<service>.xml (ignored by git), where sonar/scan.sh
# finds them. ./luna.sh sonar runs this before each scan; the nightly scan reuses the latest reports.
set -uo pipefail

ROOT="$1"
shift
REPORTS="$ROOT/Luna_Sentia/sonar/reports"

log() { printf '%(%F %T)T [coverage] %s\n' -1 "$*"; }

# A service that talks to Neo4j (neo4j in its requirements) runs its tests beside a throwaway Neo4j 5 Community,
# the image Sentia's graph runs, on a network of its own: TEST_NEO4J_URL and TEST_NEO4J_PASSWORD tell the tests
# where it is (Lexia's tests/test_neo4j.py; without them those tests are skipped). It is removed after the run.
NEO4J_IMAGE="neo4j:5.26.35-community"
NEO4J_PASSWORD="coverage-tests"

# Start the throwaway Neo4j as $1 on network $1 and wait until it answers; 1 if it does not.
start_neo4j() {
    local name="$1" tries
    docker network create "$name" >/dev/null || return 1
    docker run -d --rm --name "$name" --network "$name" -e NEO4J_AUTH="neo4j/$NEO4J_PASSWORD" \
        -e NEO4J_server_memory_heap_max__size=512m -e NEO4J_server_memory_pagecache_size=128m \
        "$NEO4J_IMAGE" >/dev/null || return 1
    for tries in $(seq 60); do
        docker exec "$name" cypher-shell -u neo4j -p "$NEO4J_PASSWORD" "RETURN 1" >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

stop_neo4j() {
    docker rm -f "$1" >/dev/null 2>&1
    docker network rm "$1" >/dev/null 2>&1
    true
}

# Each built service of an app as "context image workdir", one per line (Sentia: monitor, auth, imagegen, ...).
services_of() {
    local dir="$1"
    docker compose --project-directory "$dir" -f "$dir/docker-compose.yaml" config --format json 2>/dev/null | python3 -c '
import json, sys
seen = set()
for name, service in json.load(sys.stdin)["services"].items():
    context = (service.get("build") or {}).get("context")
    if context and service.get("image") and context not in seen:
        seen.add(context)
        print(context, service["image"], service.get("working_dir") or "-")'
}

measure() {
    local app="$1" dir context image workdir svc out neo4j measured graph
    dir="$(ls -d "$ROOT"/Luna_* 2>/dev/null | while read -r d; do [[ ${d##*/Luna_} == "${app^}" || ${d##*/Luna_} == "$app" ]] && echo "$d"; done | head -1)"
    [[ -n $dir ]] || { log "No folder for $app"; return 1; }
    out="$REPORTS/$app"
    rm -rf "$out"
    mkdir -p "$out"
    while read -r context image workdir; do
        [[ -d $context/tests ]] || continue
        svc="${context#"$dir"/}"
        if ! docker image inspect "$image" >/dev/null 2>&1 && ! docker pull -q "$image" >/dev/null 2>&1; then
            log "Luna ${app^} $svc: no image $image to test in; skipped"
            continue
        fi
        [[ $workdir == - ]] && workdir="$(docker image inspect -f '{{.Config.WorkingDir}}' "$image")"
        graph=()
        neo4j="luna-coverage-neo4j-$app-${svc//\//-}"
        if cat "$context"/requirements*.txt 2>/dev/null | grep -qiE '^neo4j\b'; then
            stop_neo4j "$neo4j"
            if start_neo4j "$neo4j"; then
                graph=(--network "$neo4j" -e "TEST_NEO4J_URL=bolt://$neo4j:7687" -e "TEST_NEO4J_PASSWORD=$NEO4J_PASSWORD")
                log "Luna ${app^} $svc: with a throwaway Neo4j for its graph tests"
            else
                log "Luna ${app^} $svc: the throwaway Neo4j did not start; its graph tests are skipped"
                stop_neo4j "$neo4j"
            fi
        fi
        log "Luna ${app^} $svc: running its tests under coverage"
        # Runs as this user, so the report belongs to them; pip installs coverage for this run only.
        docker run --rm "${graph[@]}" --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
            -v "$context:$workdir:ro" -v "$out:/out" -w "$workdir" --entrypoint sh "$image" -c '
                pip install --quiet --disable-pip-version-check --target /tmp/cov coverage >/dev/null 2>&1 || exit 3
                export PYTHONPATH=/tmp/cov${PYTHONPATH:+:$PYTHONPATH}
                python -m coverage run --data-file=/tmp/.coverage --source=. --omit="tests/*" -m unittest discover -s tests >/tmp/tests.log 2>&1
                status=$?
                python -m coverage xml --data-file=/tmp/.coverage -o /tmp/coverage.xml >/dev/null 2>&1 || exit 4
                cp /tmp/coverage.xml "/out/coverage-'"${svc//\//-}"'.xml"
                [ $status -eq 0 ] || { echo "(some tests failed; coverage is still reported)"; tail -n 3 /tmp/tests.log; }'
        measured=$?
        ((${#graph[@]})) && stop_neo4j "$neo4j"
        ((measured == 0)) || { log "Luna ${app^} $svc: could not measure coverage"; continue; }
        # SonarQube matches files by their path in the repo: mcp/app/main.py, not app/main.py.
        python3 - "$out/coverage-${svc//\//-}.xml" "$svc" <<'PY'
import re, sys
path, prefix = sys.argv[1], sys.argv[2].rstrip("/") + "/"
text = open(path).read()
text = re.sub(r"<source>.*?</source>", "<source>.</source>", text)
text = re.sub(r'filename="', 'filename="' + prefix, text)
open(path, "w").write(text)
PY
    done < <(services_of "$dir")
    measure_web "$app" "$dir" "$out"
    measure_folders "$app" "$dir" "$out"
}

# Code outside the app's services whose tests sit beside it (Lumia's Windows bridge, bridge/test_*.py), measured
# with plain Python: those tests need nothing from the services' images.
measure_folders() {
    local app="$1" dir="$2" out="$3" folder name start
    for folder in "$dir"/*/; do
        folder="${folder%/}"
        name="${folder##*/}"
        # Tests beside the code (Lumia's bridge) or in a tests folder (Vibia's host helper).
        if ls "$folder"/test_*.py >/dev/null 2>&1; then start=.
        elif ls "$folder"/tests/test_*.py >/dev/null 2>&1; then start=tests
        else continue
        fi
        [[ -f $folder/Dockerfile ]] && continue
        log "Luna ${app^} $name: running its tests under coverage"
        docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -e START="$start" \
            -v "$folder:/src:ro" -v "$out:/out" -w /src --entrypoint sh python:3.12-slim -c '
                pip install --quiet --disable-pip-version-check --target /tmp/cov coverage >/dev/null 2>&1 || exit 3
                export PYTHONPATH=/tmp/cov
                python -m coverage run --data-file=/tmp/.coverage --source=. --omit="test_*,tests/*" -m unittest discover -s "$START" -p "test_*.py" >/tmp/tests.log 2>&1
                status=$?
                python -m coverage xml --data-file=/tmp/.coverage -o /tmp/coverage.xml >/dev/null 2>&1 || exit 4
                cp /tmp/coverage.xml "/out/coverage-'"$name"'.xml"
                [ $status -eq 0 ] || { echo "(some tests failed; coverage is still reported)"; tail -n 3 /tmp/tests.log; }' \
            || { log "Luna ${app^} $name: could not measure coverage"; continue; }
        python3 - "$out/coverage-$name.xml" "$name" <<'PY'
import re, sys
path, prefix = sys.argv[1], sys.argv[2].rstrip("/") + "/"
text = open(path).read()
text = re.sub(r"<source>.*?</source>", "<source>.</source>", text)
text = re.sub(r'filename="', 'filename="' + prefix, text)
open(path, "w").write(text)
PY
    done
}

# An app's React frontend (ui/web) under its vitest tests, as lcov for SonarQube. Only its TypeScript modules
# (src/**/*.ts) count: React components (.tsx) are left out of coverage (scan.sh's COVERAGE_EXCLUDED). The
# folder is copied without node_modules and installed from its lockfile, so the run matches CI.
measure_web() {
    local app="$1" dir="$2" out="$3" web="$2/ui/web"
    [[ -f $web/package.json ]] && grep -q '"@vitest/coverage-v8"' "$web/package.json" || return 0
    log "Luna ${app^} ui/web: running its vitest tests under coverage"
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_cache=/tmp/npm \
        -v "$web:/src:ro" -v "$out:/out" node:22-slim sh -c '
            mkdir -p /tmp/web && cd /src && tar cf - --exclude=node_modules --exclude=dist --exclude=coverage . | tar xf - -C /tmp/web
            cd /tmp/web && npm ci --silent --no-audit --no-fund >/dev/null 2>&1 || exit 3
            npx vitest run --coverage.enabled --coverage.provider=v8 --coverage.reporter=lcovonly \
                --coverage.reportsDirectory=/tmp/cov --coverage.include="src/**/*.ts" >/tmp/tests.log 2>&1
            status=$?
            [ -f /tmp/cov/lcov.info ] || { tail -n 5 /tmp/tests.log; exit 4; }
            # SonarQube matches files by their path in the repo: ui/web/src/api.ts, not src/api.ts.
            sed -e "s#^SF:/tmp/web/#SF:#" -e "s#^SF:#SF:ui/web/#" /tmp/cov/lcov.info > /out/lcov-ui-web.info
            [ $status -eq 0 ] || { echo "(some tests failed; coverage is still reported)"; tail -n 3 /tmp/tests.log; }' \
        || log "Luna ${app^} ui/web: could not measure coverage"
}

for app in "$@"; do
    measure "${app,,}" || true
done
