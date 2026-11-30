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
    local app="$1" dir context image workdir svc out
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
        log "Luna ${app^} $svc: running its tests under coverage"
        # Runs as this user, so the report belongs to them; pip installs coverage for this run only.
        docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
            -v "$context:$workdir:ro" -v "$out:/out" -w "$workdir" --entrypoint sh "$image" -c '
                pip install --quiet --disable-pip-version-check --target /tmp/cov coverage >/dev/null 2>&1 || exit 3
                export PYTHONPATH=/tmp/cov${PYTHONPATH:+:$PYTHONPATH}
                python -m coverage run --data-file=/tmp/.coverage --source=. --omit="tests/*" -m unittest discover -s tests >/tmp/tests.log 2>&1
                status=$?
                python -m coverage xml --data-file=/tmp/.coverage -o /tmp/coverage.xml >/dev/null 2>&1 || exit 4
                cp /tmp/coverage.xml "/out/coverage-'"${svc//\//-}"'.xml"
                [ $status -eq 0 ] || { echo "(some tests failed; coverage is still reported)"; tail -n 3 /tmp/tests.log; }' \
            || { log "Luna ${app^} $svc: could not measure coverage"; continue; }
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
}

for app in "$@"; do
    measure "${app,,}" || true
done
