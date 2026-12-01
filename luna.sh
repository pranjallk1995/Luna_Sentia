#!/usr/bin/env bash
# Start, stop, or inspect Luna Sentia and the Luna apps that share its network.
#
#   ./luna.sh start [--watch] [--build | --no-pull] [APP...]   start Sentia, then the apps
#   ./luna.sh stop [APP...]                                    stop the apps, then Sentia
#   ./luna.sh status [APP...]                                  show each stack's containers
#   ./luna.sh sonar [APP...]                                   scan the apps' code into SonarQube now
#
# An app with a docker-stack.yaml runs on Docker Swarm instead of Compose: start sets up a swarm on this machine
# (listening on 127.0.0.1 only) and deploys the stack, whose page has a master and a backup copy behind Sentia's
# proxy, so updating the app never takes its page down. The first start with Swarm moves luna_sentia_network to
# an overlay network, which stops every stack once. --watch watches a stack app too: after a change it rebuilds the
# app's images (:dev) and replaces its services the same way, so the page stays up while you code.
#
# start pulls each app's published images from GitHub Container Registry (ghcr.io)
# and recreates containers whose image changed, so it also updates; --build builds
# them from the local source instead, and --no-pull uses the images already here.
# Once a stack is up, the images its new ones replaced are deleted: untagged leftovers and,
# when start pulls the releases, Luna's older releases and :dev builds.
# Each docker-compose.yaml names the release it runs. --build tags its images :dev, so
# local code never takes a release's name; LUNA_IMAGE_TAG=dev ./luna.sh start --no-pull
# starts those builds again without rebuilding them.
# APP is a short name such as visia or vita. Without one, every app cloned beside Luna_Sentia
# (each Luna_<App> folder with a docker-compose.yaml) starts, Unia last. Sentia
# always starts first and must be healthy: the apps join its luna_sentia_network and keep
# their data in its PostgreSQL (luna-sentia-db) and sign people in through its auth service.
#
# A fresh clone needs no .env: every password, token and secret has a localhost default
# (lunasentia-dev, luna<app>-dev, ...), and without Google the owner signs in with one
# click on localhost. A stack whose address is public (https) must set its own secrets;
# start refuses it while it still uses a localhost default.
set -euo pipefail

# Runs from inside Luna_Sentia or from the folder that holds Luna_Sentia and
# the Luna_<App> folders; either way ROOT is that holding folder.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ $(basename "$HERE") == Luna_Sentia ]]; then ROOT="$(dirname "$HERE")"; else ROOT="$HERE"; fi
SENTIA_DIR="$ROOT/Luna_Sentia"
# The usual start order; apps not listed here start after them, alphabetically, and
# Unia (whose home page links to the others) always starts last.
KNOWN_ORDER=(visia vita lumia fiora lexia vibia socia)

usage() {
    # The comment at the top of this file, up to its first line of code.
    awk 'NR > 1 && !/^#/ { exit } NR > 1' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

log() {
    if [[ ${LUNA_TIMESTAMPS:-} ]]; then
        printf '%(%F %T %Z)T \033[1;35m[luna]\033[0m %s\n' -1 "$*"
    else
        printf '\033[1;35m[luna]\033[0m %s\n' "$*"
    fi
}

# Prefix each line of stdin with the local time and a tag, as it arrives.
stamp_lines() {
    local line
    while IFS= read -r line || [[ $line ]]; do
        line=${line%$'\r'}
        [[ ${line//[[:space:]]/} ]] || continue
        printf '%(%F %T %Z)T [%s] %s\n' -1 "$1" "$line"
    done
}

# An app's folder, whatever the case of its name (Luna_Visia, Luna_MyApp, ...).
app_dir() {
    local dir name
    for dir in "$ROOT"/Luna_*; do
        name="${dir##*/Luna_}"
        [[ ${name,,} == "${1,,}" ]] && { echo "$dir"; return; }
    done
    echo "$ROOT/Luna_${1^}"
}

# Every app cloned beside Luna_Sentia: each Luna_<App> folder (letters only) with a docker-compose.yaml,
# in start order. LUNA_APPS="visia vita" overrides the list.
discover_apps() {
    local found=() ordered=() dir name known
    for dir in "$ROOT"/Luna_*/; do
        dir="${dir%/}"
        name="${dir##*/Luna_}"
        name="${name,,}"
        # Only Luna_<App>: a copy such as Luna_Socia-dev (a worktree) is not an app of its own.
        [[ $name =~ ^[a-z]+$ && $name != sentia && -f $dir/docker-compose.yaml ]] && found+=("$name")
    done
    for known in "${KNOWN_ORDER[@]}"; do
        [[ " ${found[*]} " == *" $known "* ]] && ordered+=("$known")
    done
    for name in $(printf '%s\n' "${found[@]}" | sort); do
        [[ $name == unia || " ${KNOWN_ORDER[*]} " == *" $name "* ]] || ordered+=("$name")
    done
    [[ " ${found[*]} " == *" unia "* ]] && ordered+=(unia)
    echo "${ordered[@]}"
}

# Resolve the requested apps (or the defaults) to existing Compose directories.
resolve_apps() {
    local name dir
    local names=("$@")
    ((${#names[@]})) || read -r -a names <<<"${LUNA_APPS:-$(discover_apps)}"
    APPS=()
    for name in "${names[@]}"; do
        name="${name,,}"
        name="${name#luna_}"
        [[ $name == sentia ]] && continue
        dir="$(app_dir "$name")"
        if [[ -f $dir/docker-compose.yaml ]]; then
            APPS+=("$name")
        else
            log "Skipping $name: no docker-compose.yaml in $dir"
        fi
    done
}

compose() {
    local dir="$1"
    shift
    docker compose --project-directory "$dir" -f "$dir/docker-compose.yaml" "$@"
}

# Where images come from: pull the published ones (default), build them, or use local ones.
IMAGES=pull

# Pull or build a stack's images (or the named services'), as IMAGES says. A failed
# pull (offline, or not published yet) is ignored: up then builds the missing image.
images() {
    local dir="$1"
    shift
    case "$IMAGES" in
        pull) compose "$dir" pull --quiet --ignore-pull-failures "$@" ;;
        build) compose "$dir" build "$@" ;;
    esac
}

# After a stack is up, delete the images its new ones replaced: for each image it uses,
# the untagged leftovers of the same repository and, when the releases were pulled, Luna's
# other builds of it: older releases (v1.3.1 once v1.3.2 runs), :dev and :latest. With
# --build, :dev is what runs, so the releases stay. An image a container still uses is kept.
remove_old_images() {
    local dir="$1" image repo tag old
    [[ $IMAGES == local ]] && return 0
    while read -r image; do
        repo="${image%:*}" tag="${image##*:}"
        while read -r old; do
            [[ -n $old ]] || continue
            log "Removing old image $old"
            docker rmi "$old" >/dev/null 2>&1 || log "Kept $old: a container still uses it"
        done < <(docker images "$repo" --format '{{.Tag}} {{.ID}} {{.Repository}}:{{.Tag}}' | awk -v tag="$tag" \
            -v luna="$([[ $repo == ghcr.io/pranjallk1995/luna-* && $IMAGES == pull ]] && echo 1)" '
                $1 == "<none>" { print $2; next }
                luna && $1 != tag && ($1 ~ /^v[0-9]/ || $1 == "dev" || $1 == "latest") { print $3 }')
    done < <(compose "$dir" config --images 2>/dev/null | sort -u)
}

# Refuse a stack that is reachable from outside (an https address or a shared cookie
# domain) while it still uses a localhost default secret.
refuse_public_defaults() {
    local dir="$1" name="$2" resolved
    resolved="$(compose "$dir" config 2>/dev/null)" || return 0
    grep -qE '_PUBLIC_URL: https://|SENTIA_AUTH_COOKIE_DOMAIN: [^[:space:]"]+' <<<"$resolved" || return 0
    if grep -qE 'dev-token-for-localhost-only|lunasentia-dev' <<<"$resolved"; then
        log "Luna ${name^} has a public address but still uses a localhost default password or token."
        log "Set your own in $dir/.env (see .env.example) before starting it."
        return 1
    fi
}

NETWORK=luna_sentia_network

# A one-machine swarm, listening on 127.0.0.1 only, for the apps with a docker-stack.yaml.
ensure_swarm() {
    [[ $(docker info --format '{{.Swarm.LocalNodeState}}') == active ]] && return 0
    log "Starting Docker Swarm on this machine (127.0.0.1 only)"
    docker swarm init --advertise-addr 127.0.0.1 --listen-addr 127.0.0.1:2377 >/dev/null
}

# luna_sentia_network was a bridge network before Swarm; Swarm services need an overlay. Moving it means every
# container leaves it, so every stack stops once, then starts again on the new network.
ensure_overlay_network() {
    local driver
    driver="$(docker network inspect -f '{{.Driver}}' "$NETWORK" 2>/dev/null || true)"
    [[ -z $driver || $driver == overlay ]] && return 0
    log "Moving $NETWORK to an overlay network so Swarm services can join it; every stack stops once"
    local all=() app
    read -ra all <<<"$(discover_apps)"
    for app in "${all[@]}"; do compose "$(app_dir "$app")" --profile host down 2>/dev/null || true; done
    compose "$SENTIA_DIR" --profile '*' down 2>/dev/null || true
    # Compose removes it with Sentia once nothing else is on it.
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
}

# Is this app deployed to Swarm (it has a docker-stack.yaml)?
is_stack() {
    [[ -f "$(app_dir "$1")/docker-stack.yaml" ]]
}

stack_services() {
    docker compose --project-directory "$1" -f "$1/docker-stack.yaml" config --services
}

# The stack's services that docker-compose.yaml has too: their Compose copies give way to the stack. A page's backup
# exists only in the stack, and naming it would make compose rm refuse to remove anything.
compose_copies() {
    comm -12 <(stack_services "$1" | sort) <(compose "$1" config --services 2>/dev/null | sort)
}

# Deploy an app's docker-stack.yaml as the stack luna_<app>, with the images images() pulled or built. Compose
# fills in .env values (docker stack deploy reads no .env) into a private file deleted once deployed. Waits until
# every service runs its new tasks: each replaces itself start-first, and rolls back if the new one is not healthy.
deploy_stack() {
    local dir="$1" app="$2" rendered status=0
    # The Compose copies of these services (from before Swarm, or a manual docker compose up) give way.
    compose "$dir" rm -sf $(compose_copies "$dir") >/dev/null 2>&1 || true
    rendered="$(mktemp)"
    chmod 600 "$rendered"
    docker compose --project-directory "$dir" -f "$dir/docker-stack.yaml" config | sed '/^name:/d' >"$rendered"
    docker stack deploy --detach=false --resolve-image never --prune -c "$rendered" "luna_$app" >/dev/null || status=$?
    rm -f "$rendered"
    return "$status"
}

# Remove an app's stack and wait until its containers are gone.
remove_stack() {
    local app="$1"
    docker stack rm "luna_$app" >/dev/null 2>&1 || return 0
    until [[ -z $(docker ps -aq --filter "label=com.docker.stack.namespace=luna_$app") ]]; do sleep 1; done
}

start_sentia() {
    refuse_public_defaults "$SENTIA_DIR" sentia || exit 1
    ensure_swarm
    ensure_overlay_network
    log "Starting Luna Sentia (PostgreSQL, Ollama, image model, model monitor, sign-on, Adminer, SonarQube, luna_sentia_network)"
    # Only Sentia's own images; Ollama and Adminer update when you pull them yourself.
    images "$SENTIA_DIR" postgres auth monitor imagegen
    compose "$SENTIA_DIR" up -d --wait postgres ollama adminer
    # Every app's role and database must exist before any app starts.
    compose "$SENTIA_DIR" run --rm postgres-init
    # Every app signs people in through Sentia's sign-on service.
    if ! compose "$SENTIA_DIR" up -d --wait auth; then
        log "Sentia's sign-on (auth) did not become healthy; its last log lines:"
        compose "$SENTIA_DIR" logs --no-log-prefix --tail 15 auth >&2 || true
        log "Every app signs in through it, so no app was started."
        exit 1
    fi
    # The apps reach Ollama through the monitor, so it must be up before any app.
    compose "$SENTIA_DIR" up -d --wait monitor
    # The image model; its first start downloads and prepares its weights without holding up the apps.
    compose "$SENTIA_DIR" up -d imagegen
    # The model pulls run in the background; apps start without waiting for them.
    compose "$SENTIA_DIR" up -d ollama-pull
    # SonarQube takes minutes to start, so nothing waits for it; its scanner scans every app each night.
    compose "$SENTIA_DIR" up -d sonarqube sonar-scanner
    # The ports of the apps on Swarm. Their Compose copies, if any still run, give the ports up first.
    local app
    for app in $(discover_apps); do
        if is_stack "$app"; then
            compose "$(app_dir "$app")" rm -sf $(compose_copies "$(app_dir "$app")") >/dev/null 2>&1 || true
        fi
    done
    compose "$SENTIA_DIR" up -d proxy
    remove_old_images "$SENTIA_DIR"
}

start_vibia_speaker_helper() {
    local unit=luna-vibia-speakers.service
    if ! systemctl --user cat "$unit" >/dev/null 2>&1; then
        log "Vibia speaker helper is not installed; see Luna_Vibia/README.md"
        return
    fi
    log "Starting Luna Vibia speaker helper on the WSL host"
    systemctl --user start "$unit"
    systemctl --user is-active --quiet "$unit"
}

# Rows in `docker ps` for what an app uses outside Docker (Vibia's speaker helper, Lumia's PC lights): containers
# in its "host" profile that only check those services. Started without waiting, so a PC that is off shows
# unhealthy instead of failing the start; one whose address is blank exits at once.
start_host_watchers() {
    local dir="$1" app="$2"
    grep -q 'profiles: \["host"\]' "$dir/docker-compose.yaml" 2>/dev/null || return 0
    compose "$dir" --profile host up -d --no-deps $(compose "$dir" --profile host config --services \
        | grep -vxF -f <(compose "$dir" config --services)) >/dev/null 2>&1 \
        || log "Luna ${app^}'s host watchers did not start"
}

start() {
    local watch=false names=() app
    while (($#)); do
        case "$1" in
            --watch) watch=true ;;
            --build) IMAGES=build; export LUNA_IMAGE_TAG=dev ;;
            --no-pull | --no-build) IMAGES=local ;;
            -h | --help) usage ;;
            -*) log "Unknown option: $1"; usage 1 ;;
            *) names+=("$1") ;;
        esac
        shift
    done
    resolve_apps "${names[@]}"
    log "Apps to start after Sentia: ${APPS[*]:-none}"

    start_sentia
    # One app that fails to start does not hold up the others; they are named at the end.
    local failed=()
    for app in "${APPS[@]}"; do
        log "Starting Luna ${app^}"
        if [[ $app == vibia ]] && ! start_vibia_speaker_helper; then
            log "The speaker helper did not start; Vibia plays in the browser only"
        fi
        if is_stack "$app"; then
            if ! { refuse_public_defaults "$(app_dir "$app")" "$app" && images "$(app_dir "$app")" \
                   && deploy_stack "$(app_dir "$app")" "$app" && remove_old_images "$(app_dir "$app")"; }; then
                log "Luna ${app^} did not deploy; see '$0 status ${app}' and 'docker service logs luna_${app}_mcp'"
                failed+=("$app")
                continue
            fi
        elif ! { refuse_public_defaults "$(app_dir "$app")" "$app" && images "$(app_dir "$app")" \
               && compose "$(app_dir "$app")" up -d --wait && remove_old_images "$(app_dir "$app")"; }; then
            log "Luna ${app^} did not start; see '$0 status ${app}' and its containers' logs"
            failed+=("$app")
            continue
        fi
        start_host_watchers "$(app_dir "$app")" "$app"
    done

    if ((${#failed[@]})); then
        log "Started everything except: ${failed[*]}"
        if ! $watch; then
            exit 1
        fi
        # Watch the apps that did start.
        local started=()
        for app in "${APPS[@]}"; do
            [[ " ${failed[*]} " == *" $app "* ]] || started+=("$app")
        done
        APPS=("${started[@]}")
        ((${#APPS[@]})) || exit 1
    elif ! $watch; then
        log "All stacks are up. Run '$0 status' to inspect them."
        return
    fi
    watch_apps
}

# Run one Compose Watch per app in the background, until Ctrl+C. Each line it prints
# carries the time and the app's name.
watch_apps() {
    local app
    LUNA_TIMESTAMPS=1
    WATCHERS=()
    trap stop_watchers INT TERM
    for app in "${APPS[@]}"; do
        if is_stack "$app"; then
            (watch_stack "$app" 2>&1 | stamp_lines "$app") &
        else
            (compose "$(app_dir "$app")" watch --no-up --quiet 2>&1 | stamp_lines "$app") &
        fi
        WATCHERS+=($!)
    done
    log "Watching ${APPS[*]} for source changes. Press Ctrl+C to stop watching."
    wait
}

# The folders an app's images are built from: each build context in its docker-compose.yaml.
build_contexts() {
    compose "$1" config --format json 2>/dev/null | python3 -c '
import json, sys
print("\n".join(sorted({(s.get("build") or {}).get("context") for s in json.load(sys.stdin)["services"].values()} - {None})))'
}

# How many source files there are and when the newest changed: different after any save, new file or deletion.
# What builds and installs create (node_modules, dist, caches) does not count.
source_stamp() {
    find "$@" \( -name node_modules -o -name dist -o -name __pycache__ -o -name .pytest_cache -o -name .git \) -prune \
        -o -type f ! -name '*.pyc' -printf '%T@\n' 2>/dev/null | sort -n | awk '{ n++; last = $1 } END { print n, last }'
}

# Does a stack app run older code than its folder holds: uncommitted changes in what it builds from, a release
# image built from an earlier commit of it (CI labels each image with its commit), or a local build (no label)?
behind_source() {
    local dir="$1" app="$2" image rev
    shift 2
    [[ -n $(git -C "$dir" status --porcelain -- "$@" 2>/dev/null) ]] && return 0
    while read -r image; do
        rev="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image" 2>/dev/null)"
        [[ -n $rev ]] || return 0
        git -C "$dir" diff --quiet "$rev" HEAD -- "$@" 2>/dev/null || return 0
    done < <(docker service ls --filter "label=com.docker.stack.namespace=luna_$app" --format '{{.Image}}' | sort -u)
    return 1
}

# Build a stack app's images from its folder (:dev) and replace its services with them, the backup page serving
# while the master is replaced. A failed build or update leaves what runs alone.
rebuild_stack() {
    local dir="$1" app="$2" build_log="$3"
    if ! compose "$dir" build >"$build_log" 2>&1; then
        echo "the build failed, so what runs stays; its last lines:"
        tail -n 15 "$build_log"
        return 1
    fi
    echo "built: replacing it (the backup page serves meanwhile)"
    if deploy_stack "$dir" "$app"; then
        remove_old_images "$dir" >/dev/null 2>&1 || true
        echo "updated: running your code"
    else
        echo "the update did not become healthy and was rolled back; see 'docker service logs luna_${app}_mcp'"
        return 1
    fi
}

# Compose Watch cannot reach Swarm services, so an app on Swarm is watched here instead. It first catches up with
# your code if what runs is older (see behind_source), then rebuilds it once its sources have been quiet for 2
# seconds after each change.
watch_stack() {
    local app="$1" dir last now settled build_log contexts=()
    dir="$(app_dir "$app")"
    mapfile -t contexts < <(build_contexts "$dir")
    ((${#contexts[@]})) || { echo "nothing to build in $dir, so nothing to watch"; return 0; }
    export LUNA_IMAGE_TAG=dev
    IMAGES=build
    LUNA_TIMESTAMPS=
    build_log="$(mktemp)"
    echo "watching ${contexts[*]#"$dir"/} on Swarm: a change rebuilds it and replaces it without downtime"
    last="$(source_stamp "${contexts[@]}")"
    if behind_source "$dir" "$app" "${contexts[@]}"; then
        echo "what runs is older than your code here: building it now"
        rebuild_stack "$dir" "$app" "$build_log" || true
    fi
    while sleep 2; do
        now="$(source_stamp "${contexts[@]}")"
        [[ $now == "$last" ]] && continue
        # Wait for the saves to stop, so one edit across several files is one update.
        while sleep 2; settled="$(source_stamp "${contexts[@]}")"; [[ $settled != "$now" ]]; do now="$settled"; done
        last="$now"
        echo "changed: building its images"
        rebuild_stack "$dir" "$app" "$build_log" || true
    done
}

stop_watchers() {
    local pid
    log "Stopping watchers; containers keep running."
    for pid in "${WATCHERS[@]}"; do pkill -TERM -P "$pid" 2>/dev/null || true; done
    wait
    exit 0
}

stop() {
    local app i
    local stop_sentia=false
    (($#)) || stop_sentia=true
    for app in "$@"; do [[ ${app,,} == sentia ]] && stop_sentia=true; done
    resolve_apps "$@"
    for ((i = ${#APPS[@]} - 1; i >= 0; i--)); do
        log "Stopping Luna ${APPS[i]^}"
        if is_stack "${APPS[i]}"; then remove_stack "${APPS[i]}"; fi
        compose_down "$(app_dir "${APPS[i]}")" --profile host
    done
    if $stop_sentia; then
        log "Stopping Luna Sentia"
        compose_down "$SENTIA_DIR"
    fi
}

# compose down, skipped when the Compose project has no containers or networks left (a Swarm app's usually has
# none), so Compose neither warns "No resource found to remove" nor spends time loading the project.
compose_down() {
    local dir="$1" project
    shift
    project="$(basename "$dir")"
    project="${project,,}"
    [[ -n $(docker ps -aq --filter "label=com.docker.compose.project=$project") ||
        -n $(docker network ls -q --filter "label=com.docker.compose.project=$project") ]] || return 0
    compose "$dir" "$@" down
}

status() {
    local app
    resolve_apps "$@"
    for app in sentia "${APPS[@]}"; do
        log "Luna ${app^}"
        compose "$(app_dir "$app")" --profile host ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
        if [[ $app != sentia ]] && is_stack "$app"; then
            docker service ls --filter "label=com.docker.stack.namespace=luna_$app" --format 'table {{.Name}}\t{{.Replicas}}\t{{.Image}}'
            docker ps --filter "label=com.docker.stack.namespace=luna_$app" --format 'table {{.Names}}\t{{.Status}}'
        fi
    done
}

# Scan the apps (all of them, or the named ones) into SonarQube now, as its nightly scan does, after measuring
# their tests' coverage (sonar/coverage.sh), which the nightly scan reuses.
sonar() {
    local apps=("$@")
    ((${#apps[@]})) || read -ra apps <<<"sentia $(discover_apps)"
    "$SENTIA_DIR/sonar/coverage.sh" "$ROOT" "${apps[@]}"
    compose "$SENTIA_DIR" up -d sonarqube
    log "Scanning ${*:-every app} into SonarQube; see http://localhost:19003/projects"
    compose "$SENTIA_DIR" run --rm --no-deps sonar-scanner "${@:-all}"
}

case "${1:-}" in
    start | stop | status | sonar) command="$1"; shift; "$command" "$@" ;;
    -h | --help | help | "") usage ;;
    *) log "Unknown command: $1"; usage 1 ;;
esac
