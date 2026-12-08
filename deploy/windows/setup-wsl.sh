#!/usr/bin/env bash
# One-time setup of the Pterodactyl test box inside WSL2 (Ubuntu) on Windows.
# Run it from a clone of this repository, as your normal user (it uses sudo):
#
#   deploy/windows/setup-wsl.sh --admin-email you@example.com
#
# Optional, to also register this machine as a GitHub Actions runner:
#   --runner-url https://github.com/OWNER/REPO --runner-token TOKEN
#
# It is safe to run again: every step checks what is already done.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

ADMIN_EMAIL=""
ADMIN_USERNAME="admin"
RUNNER_URL=""
RUNNER_TOKEN=""
RUNNER_LABELS="ptero-windows"
RUNNER_DIR="$HOME/actions-runner"

while [ $# -gt 0 ]; do
    case "$1" in
        --admin-email) ADMIN_EMAIL="$2"; shift 2 ;;
        --admin-username) ADMIN_USERNAME="$2"; shift 2 ;;
        --runner-url) RUNNER_URL="$2"; shift 2 ;;
        --runner-token) RUNNER_TOKEN="$2"; shift 2 ;;
        --runner-labels) RUNNER_LABELS="$2"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done
[ -n "$ADMIN_EMAIL" ] || die "Pass --admin-email (the panel admin account to create)."
[ "$(id -u)" -ne 0 ] || die "Run this as your normal user, not root; it uses sudo where needed."

# --- 1. WSL needs systemd for Docker and Wings to run as services ----------------------
if [ "$(ps -o comm= -p 1)" != "systemd" ]; then
    log "Enabling systemd in /etc/wsl.conf..."
    if ! grep -q '^\[boot\]' /etc/wsl.conf 2>/dev/null; then
        printf '\n[boot]\nsystemd=true\n' | sudo tee -a /etc/wsl.conf >/dev/null
    elif ! grep -q '^systemd=true' /etc/wsl.conf; then
        sudo sed -i '/^\[boot\]/a systemd=true' /etc/wsl.conf
    fi
    cat >&2 <<'EOF'

systemd has been enabled, but WSL has to restart for it to take effect.
In PowerShell on Windows, run:   wsl --shutdown
Then open Ubuntu again and re-run this script.
EOF
    exit 2
fi

# --- 2. Docker Engine (inside WSL, not Docker Desktop) ---------------------------------
if ! command -v docker >/dev/null; then
    log "Installing Docker Engine..."
    curl -fsSL https://get.docker.com | sudo sh
fi
sudo systemctl enable --now docker
if ! id -nG "$USER" | grep -qw docker; then
    log "Adding $USER to the docker group (takes effect at your next login)."
    sudo usermod -aG docker "$USER"
fi
sudo apt-get install -y -qq curl jq git >/dev/null

# --- 3. Settings and secrets, kept outside the checkout --------------------------------
mkdir -p "$PTERO_CI_DIR"
chmod 700 "$PTERO_CI_DIR"
if [ ! -f "$COMPOSE_ENV_FILE" ]; then
    log "Writing $COMPOSE_ENV_FILE with generated passwords..."
    umask 077
    cat >"$COMPOSE_ENV_FILE" <<EOF
APP_URL=http://localhost
APP_TIMEZONE=UTC
APP_SERVICE_AUTHOR=$ADMIN_EMAIL
DB_PASSWORD=$(openssl rand -hex 24)
DB_ROOT_PASSWORD=$(openssl rand -hex 24)
DB_PORT=3306
REDIS_PORT=6379
EOF
    umask 022
fi

# --- 4. Build and start the panel ------------------------------------------------------
"$DEPLOY_DIR/deploy.sh"

# --- 5. Admin user ---------------------------------------------------------------------
admin_exists="$(compose exec -T -u nginx -e EMAIL="$ADMIN_EMAIL" panel php <<'PHP'
<?php
require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
echo Pterodactyl\Models\User::query()->where('email', getenv('EMAIL'))->exists() ? 'yes' : 'no';
PHP
)"
if [ "$admin_exists" = "no" ]; then
    ADMIN_PASSWORD="$(openssl rand -base64 18)"
    log "Creating panel admin $ADMIN_EMAIL..."
    artisan p:user:make --email="$ADMIN_EMAIL" --username="$ADMIN_USERNAME" \
        --name-first=Admin --name-last=User --password="$ADMIN_PASSWORD" --admin=1
    umask 077
    printf 'email: %s\npassword: %s\n' "$ADMIN_EMAIL" "$ADMIN_PASSWORD" >"$PTERO_CI_DIR/admin-login.txt"
    umask 022
    log "Admin login saved to $PTERO_CI_DIR/admin-login.txt"
fi

# --- 6. Location, node, allocations and the smoke-test API key -------------------------
log "Creating the location, node, allocations and API key (if missing)..."
bootstrap_out="$(compose exec -T -u nginx -e ADMIN_EMAIL="$ADMIN_EMAIL" panel php <"$DEPLOY_DIR/bootstrap.php")"
umask 077
{
    printf 'PTERO_PANEL_URL=%s\n' "$(panel_url)"
    printf '%s\n' "$bootstrap_out"
} >"$CI_ENV_FILE"
umask 022
# shellcheck disable=SC1090
. "$CI_ENV_FILE"

# --- 7. Wings --------------------------------------------------------------------------
if [ ! -x /usr/local/bin/wings ]; then
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *) die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
    log "Installing Wings ($arch)..."
    sudo curl -fsSL -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_$arch"
    sudo chmod 755 /usr/local/bin/wings
fi
sudo mkdir -p /etc/pterodactyl /var/lib/pterodactyl /var/log/pterodactyl
log "Writing the Wings configuration for node $PTERO_NODE_ID..."
artisan p:node:configuration "$PTERO_NODE_ID" | sudo tee /etc/pterodactyl/config.yml >/dev/null
sudo chmod 600 /etc/pterodactyl/config.yml

if [ ! -f /etc/systemd/system/wings.service ]; then
    sudo tee /etc/systemd/system/wings.service >/dev/null <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
fi
sudo systemctl enable wings >/dev/null 2>&1
sudo systemctl restart wings

# Let deploy.sh restart Wings without a password (and nothing else).
SUDOERS_FILE=/etc/sudoers.d/ptero-ci
if [ ! -f "$SUDOERS_FILE" ]; then
    echo "$USER ALL=(root) NOPASSWD: /usr/bin/systemctl restart wings" | sudo tee "$SUDOERS_FILE" >/dev/null
    sudo chmod 440 "$SUDOERS_FILE"
fi

log "Waiting for Wings to answer on port 8080..."
for _ in $(seq 1 30); do
    curl -s -o /dev/null http://localhost:8080/api/system && break
    sleep 2
done
curl -s -o /dev/null http://localhost:8080/api/system || warn "Wings is not answering yet; check: sudo journalctl -u wings -n 50"

# --- 8. GitHub Actions runner (optional) -----------------------------------------------
if [ -n "$RUNNER_TOKEN" ]; then
    [ -n "$RUNNER_URL" ] || die "--runner-token needs --runner-url too."
    if [ ! -f "$RUNNER_DIR/.runner" ]; then
        log "Installing the GitHub Actions runner in $RUNNER_DIR..."
        case "$(uname -m)" in x86_64) rarch=x64 ;; aarch64) rarch=arm64 ;; esac
        version="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')"
        mkdir -p "$RUNNER_DIR"
        curl -fsSL "https://github.com/actions/runner/releases/download/v$version/actions-runner-linux-$rarch-$version.tar.gz" | tar -xz -C "$RUNNER_DIR"
        (cd "$RUNNER_DIR" && ./config.sh --unattended --url "$RUNNER_URL" --token "$RUNNER_TOKEN" \
            --name "$(hostname)-wsl" --labels "$RUNNER_LABELS" --replace)
        (cd "$RUNNER_DIR" && sudo ./svc.sh install "$USER" && sudo ./svc.sh start)
    else
        log "A runner is already configured in $RUNNER_DIR; leaving it as is."
    fi
fi

cat >&2 <<EOF

All set.
  Panel:        $(panel_url)   (open it in a browser on Windows)
  Admin login:  $PTERO_CI_DIR/admin-login.txt
  Smoke tests:  deploy/windows/egg-smoke-test.sh eggs/
  Wings logs:   sudo journalctl -u wings -f

If you were just added to the docker group, close and reopen Ubuntu before running
docker yourself.
EOF
