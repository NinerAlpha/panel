# Shared helpers for the scripts in deploy/windows. Source this file; don't run it.
# shellcheck shell=bash disable=SC2034,SC1090

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$DEPLOY_DIR/../.." && pwd)"
COMPOSE_FILE="$DEPLOY_DIR/docker-compose.yml"

# Settings and secrets live outside the checkout, so a fresh checkout by the Actions
# runner keeps using the same database and keys.
PTERO_CI_DIR="${PTERO_CI_DIR:-$HOME/.config/ptero-ci}"
COMPOSE_ENV_FILE="$PTERO_CI_DIR/compose.env"
CI_ENV_FILE="$PTERO_CI_DIR/ci.env"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Use docker directly when this user may, otherwise through sudo (e.g. right after
# setup added the user to the docker group, before they logged in again).
if docker info >/dev/null 2>&1; then
    DOCKER=(docker)
else
    DOCKER=(sudo docker)
fi

compose() {
    [ -f "$COMPOSE_ENV_FILE" ] || die "$COMPOSE_ENV_FILE is missing: run deploy/windows/setup-wsl.sh first."
    "${DOCKER[@]}" compose -f "$COMPOSE_FILE" --env-file "$COMPOSE_ENV_FILE" "$@"
}

# Run artisan as the nginx user, the user PHP-FPM runs as, so any log or cache file it
# creates stays writable by the panel.
artisan() {
    compose exec -T -u nginx panel php artisan "$@"
}

load_compose_env() {
    # shellcheck disable=SC1090
    set -a; . "$COMPOSE_ENV_FILE"; set +a
}

panel_url() {
    load_compose_env
    echo "${APP_URL:-http://localhost}"
}

wait_for_panel() {
    local url timeout="${1:-300}" waited=0
    url="$(panel_url)"
    log "Waiting for the panel to answer at $url (migrations run on start)..."
    until curl -fsS -o /dev/null "$url/auth/login"; do
        if [ "$waited" -ge "$timeout" ]; then
            compose logs --tail 100 panel >&2 || true
            die "The panel did not come up within ${timeout}s."
        fi
        sleep 5
        waited=$((waited + 5))
    done
    log "Panel is up."
}
