# Windows test box

This runs the panel, Wings and a GitHub Actions runner on one Windows machine, so that
every push to `1.0-develop`:

1. checks the egg files,
2. builds the panel from the pushed code and deploys it,
3. imports our eggs from `eggs/` (and re-seeds the stock eggs), then
4. smoke-tests each egg that changed by installing a real server from it on the local
   Wings node, and reports pass or fail in the workflow run.

## Why WSL2

Neither piece runs natively on Windows: Wings is Linux-only (it drives Docker through
Linux features), and the panel needs PHP's `posix` extension, which Windows PHP lacks.
So everything runs inside **WSL2** (a real Linux kernel managed by Windows), the way it
would on a Linux server:

```
Windows
└─ WSL2: Ubuntu 24.04 (systemd on)
   ├─ Docker Engine
   │  ├─ panel     (built from this repo, host network, port 80)
   │  ├─ mariadb   (127.0.0.1:3306)
   │  ├─ redis     (127.0.0.1:6379)
   │  └─ game server containers, started by Wings
   ├─ Wings        (systemd service, ports 8080 and 2022)
   └─ GitHub Actions runner (systemd service, label "ptero-windows")
```

Docker Engine is installed **inside** Ubuntu; Docker Desktop is neither needed nor
recommended here. If Docker Desktop is installed, turn off its WSL integration for this
distro so the two don't fight over `docker`.

**Requirements:** Windows 10 22H2, Windows 11, or Windows Server 2022/2025; virtualization
enabled in the BIOS (on a VM host, nested virtualization); about 8 GB of RAM and 100 GB of
disk to spare for game servers.

## ⚠️ Before you start: this repository is public

A self-hosted runner on a public repository is dangerous: a workflow file in someone's
pull request could run on it, on your Windows machine. The workflow in
`.github/workflows/windows-test-box.yaml` only runs on pushes and manual runs, but a
pull request can add its own workflow file. Do one of these, best first:

1. **Use a private repository for deploys.** GitHub won't make a fork private, but you can
   create a private repository and push this one to it.
2. Otherwise, in **Settings → Actions → General**, set "Fork pull request workflows from
   outside collaborators" to **Require approval for all external contributors**, and
   never approve a run you haven't read.

Also keep the box off the public internet: the panel runs over plain HTTP.

## Setup

### 1. Windows side (once, as Administrator)

Copy `deploy/windows/windows-host-setup.ps1` to the machine and run, in an elevated
PowerShell:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\windows-host-setup.ps1
```

It installs WSL2 and Ubuntu 24.04. The first time, it stops and asks you to reboot or to
open Ubuntu once to create your Linux user; then run it again. The second run:

- writes `%USERPROFILE%\.wslconfig` (8 GB memory limit and no idle shutdown; change with
  `-Memory 16GB`, add `-Mirrored` on Windows 11 / Server 2025 to make the panel and game
  servers reachable from other machines on your LAN), and
- adds a scheduled task that starts Ubuntu at boot, so everything comes back after a
  reboot without anyone logging in. It asks for your Windows password for that.

### 2. Linux side (once, in Ubuntu)

Get a runner registration token: on GitHub, open the repository, then **Settings →
Actions → Runners → New self-hosted runner**, and copy the token from the `config.sh`
line (it is valid for one hour). Then, in Ubuntu:

```bash
git clone https://github.com/NinerAlpha/panel.git ~/panel
```

```bash
cd ~/panel && deploy/windows/setup-wsl.sh --admin-email you@example.com --runner-url https://github.com/NinerAlpha/panel --runner-token PASTE_TOKEN_HERE
```

(Use your private repository's URL instead if you made one.) The first run turns on
systemd and asks you to run `wsl --shutdown` in PowerShell and then run it again. The
second run takes ~10 minutes and:

- installs Docker Engine,
- generates passwords into `~/.config/ptero-ci/` (kept outside the checkout),
- builds and starts the panel,
- creates the admin user (login saved in `~/.config/ptero-ci/admin-login.txt`),
- creates a `wsl` location and node with allocations, plus an application API key for the
  smoke tests,
- installs Wings and configures it for that node, and
- installs the Actions runner as a service.

Open <http://localhost> in a browser on Windows and sign in. **Admin → Nodes → wsl**
should show a green heart: the panel can reach Wings.

You can run the script again at any time; it skips what is already done.

## Day to day

- **Deploy:** push to `1.0-develop`. To deploy another branch, change `branches:` in
  `.github/workflows/windows-test-box.yaml`.
- **Add or change an egg:** export it from a panel and commit it as
  `eggs/<Nest name>/egg-<name>.json`. See [`eggs/README.md`](../../eggs/README.md),
  including how to give an egg's test required variables or more time.
- **Test eggs by hand:** in the Actions tab, run **Windows test box** with `eggs` set to
  `all`, `none`, or paths such as `eggs/PineHosting Minecraft`.
- **Pull requests** get the static egg checks only (`.github/workflows/eggs.yaml`, on
  GitHub's runners), never a deploy.

What the smoke test proves: the panel accepts a server from the egg and the egg's install
script finishes successfully in Wings. It does not start the server. A failed install
prints the tail of the install log in the workflow output.

## Useful commands (in Ubuntu)

```bash
cd ~/panel && deploy/windows/deploy.sh                     # deploy the checked-out code by hand
```

```bash
cd ~/panel && deploy/windows/egg-smoke-test.sh eggs/       # smoke-test every custom egg
```

```bash
docker compose -p ptero logs -f panel                      # panel logs
```

```bash
sudo journalctl -u wings -f                                # Wings logs
```

```bash
sudo systemctl status 'actions.runner.*'                   # runner status
```

## Troubleshooting

- **The node's heart is red:** check `sudo systemctl status wings`. If you changed
  `APP_URL`, re-run `setup-wsl.sh` to rewrite the Wings config.
- **`localhost` doesn't open from Windows:** run `wsl --shutdown` in PowerShell, then
  open Ubuntu again; check `.wslconfig` doesn't set `localhostForwarding=false`.
- **Port 80 is taken on Windows** (IIS, Skype, etc.): stop that service; the panel's
  nginx listens on 80.
- **Runner offline after reboot:** check the scheduled task "WSL keep-alive (Ubuntu-24.04)"
  ran (Task Scheduler), then `sudo systemctl status 'actions.runner.*'` in Ubuntu.
- **Start over:** `docker compose -p ptero down -v` deletes the database and panel data;
  then delete `~/.config/ptero-ci/ci.env` and run `setup-wsl.sh` again.
