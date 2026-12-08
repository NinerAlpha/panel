#!/usr/bin/env bash
# Builds the panel image from this checkout, (re)starts the stack, waits for the panel,
# then imports the repository's custom eggs. Run by the GitHub Actions workflow on every
# deploy, and safe to run by hand inside WSL.
#
# The panel container runs "php artisan migrate --seed" each time it starts, which also
# re-imports the stock eggs in database/Seeders/eggs, so edits to those deploy too.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

log "Building the panel image from $REPO_DIR..."
compose build panel

log "Starting the stack..."
compose up -d --remove-orphans
wait_for_panel 600

# Eggs of our own live in eggs/<Nest name>/*.json; the image copies the repository to /app.
if find "$REPO_DIR/eggs" -name '*.json' ! -name '*.smoke.json' -print -quit 2>/dev/null | grep -q .; then
    log "Importing custom eggs from eggs/..."
    artisan p:egg:import /app/eggs
else
    log "No custom eggs in eggs/, skipping import."
fi

if [ -f /etc/systemd/system/wings.service ]; then
    if ! systemctl is-active --quiet wings; then
        warn "Wings is not running; restarting it."
        sudo -n systemctl restart wings || warn "Could not restart Wings (no passwordless sudo?)."
    fi
fi

# Old images pile up quickly when every push builds one.
"${DOCKER[@]}" image prune -f >/dev/null || true

log "Deployed $(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'working tree') to $(panel_url)"
