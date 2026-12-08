#!/usr/bin/env bash
# Static checks on egg JSON files, no panel needed: valid JSON, a format version the panel
# imports, and the fields the importer and Wings rely on. Also checks that every
# {{VARIABLE}} used in the startup command is defined by the egg.
#
#   deploy/windows/validate-eggs.sh [file-or-dir ...]   (default: eggs/ and database/Seeders/eggs/)
set -uo pipefail
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
[ $# -gt 0 ] || set -- "$REPO_DIR/eggs" "$REPO_DIR/database/Seeders/eggs"

files=()
for path in "$@"; do
    if [ -d "$path" ]; then
        while IFS= read -r -d '' f; do files+=("$f"); done \
            < <(find "$path" -name '*.json' ! -name '*.smoke.json' -print0 | sort -z)
    elif [ -f "$path" ]; then
        case "$path" in *.smoke.json) ;; *) files+=("$path") ;; esac
    fi
done

errors=0
for file in "${files[@]}"; do
    if ! jq empty "$file" 2>/dev/null; then
        echo "::error file=$file::not valid JSON: $(jq empty "$file" 2>&1 | head -1)"
        errors=$((errors + 1))
        continue
    fi

    problems="$(jq -r '
        def need(cond; msg): if cond then empty else msg end;
        need(.meta.version == "PTDL_v1" or .meta.version == "PTDL_v2"; "meta.version must be PTDL_v1 or PTDL_v2"),
        need((.name | type) == "string" and (.name | length) > 0; "name is missing"),
        need((.author | type) == "string" and (.author | test("^[^@\\s]+@[^@\\s]+$")); "author must be an email address"),
        need((.startup | type) == "string" and (.startup | length) > 0; "startup is missing"),
        need(((.docker_images // {}) | length) > 0 or ((.images // []) | length) > 0; "no docker_images"),
        need((.config | type) == "object"; "config is missing"),
        need((.scripts.installation.container | type) == "string"; "scripts.installation.container is missing"),
        need((.scripts.installation.entrypoint | type) == "string"; "scripts.installation.entrypoint is missing"),
        need((.variables | type) == "array"; "variables must be an array"),
        ((.variables // [])[] |
            need((.env_variable // "") | test("^[A-Z0-9_]+$"); "variable \(.name // "?"): env_variable must be UPPER_SNAKE_CASE"),
            need((.rules | type) == "string"; "variable \(.env_variable // "?"): rules must be a string")),
        ( [(.variables // [])[].env_variable] as $defined
          | (.startup // "") | [scan("\\{\\{([A-Za-z0-9_.]+)\\}\\}")[0]]
          | map(select(startswith("server.") or startswith("env.") | not))
          | map(select(. as $v | ["SERVER_MEMORY","SERVER_IP","SERVER_PORT","P_SERVER_LOCATION","P_SERVER_UUID","P_SERVER_ALLOCATION_LIMIT"] | index($v) | not))
          | map(select(. as $v | $defined | index($v) | not))
          | .[] | "startup uses {{\(.)}} but the egg defines no such variable")
    ' "$file")"

    if [ -n "$problems" ]; then
        while IFS= read -r p; do echo "::error file=$file::$p"; done <<<"$problems"
        errors=$((errors + $(wc -l <<<"$problems")))
    else
        echo "ok  $file"
    fi
done

echo "${#files[@]} egg file(s) checked, $errors problem(s)."
[ "$errors" -eq 0 ]
