#!/usr/bin/env bash
# Smoke-tests eggs against the local panel and Wings: for each egg file given, it creates
# a server from that egg, waits for the egg's install script to finish in Wings, reports
# pass or fail, then deletes the server.
#
#   deploy/windows/egg-smoke-test.sh eggs/                       # every egg under eggs/
#   deploy/windows/egg-smoke-test.sh eggs/Pine/egg-foo.json      # one egg
#
# The egg must already be in the panel (deploy.sh imports eggs/ and the stock eggs).
# It is matched by the "name" and "author" in its JSON file.
#
# An optional sidecar file next to the egg, <egg>.smoke.json, adjusts the test:
#   { "skip": false, "docker_image": "...", "environment": { "VAR": "value" },
#     "memory": 2048, "disk": 10240, "timeout": 1800 }
# Use "environment" for variables that have no default but are required.
#
# Environment: SMOKE_TIMEOUT (seconds, default 1800), KEEP_SERVERS=1 to leave the test
# servers in place for debugging.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

[ -f "$CI_ENV_FILE" ] || die "$CI_ENV_FILE is missing: run deploy/windows/setup-wsl.sh first."
# shellcheck disable=SC1090
. "$CI_ENV_FILE"
: "${PTERO_PANEL_URL:?}" "${PTERO_API_KEY:?}" "${PTERO_NODE_ID:?}" "${PTERO_USER_ID:?}"

DEFAULT_TIMEOUT="${SMOKE_TIMEOUT:-1800}"
RUN_ID="${GITHUB_RUN_ID:-$(date +%s)}"

api() {
    local method="$1" path="$2"
    shift 2
    curl -sS --fail-with-body -X "$method" \
        -H "Authorization: Bearer $PTERO_API_KEY" \
        -H 'Accept: application/json' -H 'Content-Type: application/json' \
        "$@" "$PTERO_PANEL_URL/api/application$path"
}

# --- Collect egg files ------------------------------------------------------------------
[ $# -gt 0 ] || set -- "$REPO_DIR/eggs"
files=()
for path in "$@"; do
    if [ -d "$path" ]; then
        while IFS= read -r -d '' f; do files+=("$f"); done \
            < <(find "$path" -name '*.json' ! -name '*.smoke.json' -print0 | sort -z)
    elif [ -f "$path" ]; then
        case "$path" in *.smoke.json) path="${path%.smoke.json}.json" ;; esac
        [ -f "$path" ] && files+=("$path")
    else
        warn "Skipping $path: not found (deleted egg?)."
    fi
done
[ ${#files[@]} -gt 0 ] || { log "No egg files to test."; exit 0; }

# --- Load every egg the panel knows, once -----------------------------------------------
log "Loading eggs from the panel..."
eggs_json="$(
    api GET '/nests?per_page=100' | jq -r '.data[].attributes.id' | while read -r nest; do
        api GET "/nests/$nest/eggs?include=variables&per_page=100" | jq -c '.data[].attributes'
    done | jq -s .
)"

free_allocation() {
    local page=1 id
    while :; do
        resp="$(api GET "/nodes/$PTERO_NODE_ID/allocations?per_page=100&page=$page")"
        id="$(jq -r '[.data[].attributes | select(.assigned == false)][0].id // empty' <<<"$resp")"
        [ -n "$id" ] && { echo "$id"; return; }
        [ "$page" -ge "$(jq -r '.meta.pagination.total_pages' <<<"$resp")" ] && return 1
        page=$((page + 1))
    done
}

# --- Test each egg -----------------------------------------------------------------------
pass=0; fail=0; skipped=0
summary="| Egg | Result | Time |"$'\n'"|---|---|---|"$'\n'

for file in "${files[@]}"; do
    name="$(jq -r .name "$file")"
    author="$(jq -r .author "$file")"
    sidecar="${file%.json}.smoke.json"
    [ -f "$sidecar" ] || sidecar=/dev/null
    opts="$(jq -s '.[0] // {}' "$sidecar")"

    if [ "$(jq -r '.skip // false' <<<"$opts")" = "true" ]; then
        log "SKIP $name (skip set in $(basename "$sidecar"))"
        skipped=$((skipped + 1)); summary+="| $name | skipped | |"$'\n'
        continue
    fi

    egg="$(jq -c --arg n "$name" --arg a "$author" '[.[] | select(.name == $n and .author == $a)][0] // empty' <<<"$eggs_json")"
    if [ -z "$egg" ]; then
        warn "FAIL $name: no egg with this name and author is in the panel. Was it imported?"
        fail=$((fail + 1)); summary+="| $name | ❌ not in panel | |"$'\n'
        continue
    fi

    image="$(jq -r --argjson o "$opts" '$o.docker_image // (.docker_images | to_entries[0].value) // .docker_image' <<<"$egg")"
    environment="$(jq -c --argjson o "$opts" \
        '([.relationships.variables.data[].attributes | {(.env_variable): (.default_value // "")}] | add // {}) + ($o.environment // {})' <<<"$egg")"
    timeout="$(jq -r --arg d "$DEFAULT_TIMEOUT" '.timeout // ($d | tonumber)' <<<"$opts")"

    allocation="$(free_allocation)" || { warn "FAIL $name: no free allocation on node $PTERO_NODE_ID."; fail=$((fail + 1)); continue; }

    body="$(jq -n \
        --arg name "smoke-$RUN_ID-$(tr -cs 'A-Za-z0-9' '-' <<<"$name" | cut -c1-40)" \
        --argjson user "$PTERO_USER_ID" --argjson egg_id "$(jq .id <<<"$egg")" \
        --arg image "$image" --arg startup "$(jq -r .startup <<<"$egg")" \
        --argjson env "$environment" --argjson alloc "$allocation" --argjson o "$opts" '{
            name: $name, user: $user, egg: $egg_id, docker_image: $image, startup: $startup,
            environment: $env, start_on_completion: false,
            limits: { memory: ($o.memory // 2048), swap: 0, disk: ($o.disk // 10240), io: 500, cpu: 0 },
            feature_limits: { databases: 0, allocations: 0, backups: 0 },
            allocation: { default: $alloc }
        }')"

    log "TEST $name (egg $(jq .id <<<"$egg"), image $image, timeout ${timeout}s)"
    if ! created="$(api POST /servers --data "$body")"; then
        warn "FAIL $name: the panel refused to create the server:"
        echo "$created" | jq . >&2 2>/dev/null || echo "$created" >&2
        fail=$((fail + 1)); summary+="| $name | ❌ create refused | |"$'\n'
        continue
    fi
    server_id="$(jq -r .attributes.id <<<"$created")"
    uuid="$(jq -r .attributes.uuid <<<"$created")"

    start=$(date +%s); status="installing"
    while [ "$status" = "installing" ]; do
        sleep 10
        status="$(api GET "/servers/$server_id" | jq -r '.attributes.status // "installed"')"
        if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then status="timeout"; fi
    done
    elapsed="$(( $(date +%s) - start ))s"

    if [ "$status" = "installed" ]; then
        log "PASS $name ($elapsed)"
        pass=$((pass + 1)); summary+="| $name | ✅ installed | $elapsed |"$'\n'
    else
        warn "FAIL $name: $status after $elapsed"
        logfile="/var/log/pterodactyl/install/$uuid.log"
        if [ -r "$logfile" ]; then
            echo "::group::Install log for $name"; tail -n 200 "$logfile"; echo "::endgroup::"
        else
            warn "Install log: $logfile (not readable by $USER)"
        fi
        fail=$((fail + 1)); summary+="| $name | ❌ $status | $elapsed |"$'\n'
    fi

    if [ "${KEEP_SERVERS:-0}" != "1" ]; then
        api DELETE "/servers/$server_id/force" >/dev/null || warn "Could not delete test server $server_id."
    fi
done

summary+=$'\n'"**$pass passed, $fail failed, $skipped skipped**"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '## Egg smoke tests\n\n%s\n' "$summary" >>"$GITHUB_STEP_SUMMARY"
printf '\n%s\n' "$summary"
[ "$fail" -eq 0 ]
