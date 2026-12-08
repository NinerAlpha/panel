<#
.SYNOPSIS
    Prepares a Windows machine to host the Pterodactyl test box in WSL2.

.DESCRIPTION
    Run once, in an elevated PowerShell (Run as Administrator):

        Set-ExecutionPolicy -Scope Process Bypass
        .\windows-host-setup.ps1

    It installs WSL2 with an Ubuntu distro, sets WSL's memory limit and stops WSL from
    shutting the distro down when idle, and adds a scheduled task that starts the distro
    at boot so the panel, Wings and the Actions runner come back after a reboot.

    Works on Windows 10 22H2, Windows 11, and Windows Server 2022/2025.
#>
param(
    [string]$Distro = "Ubuntu-24.04",
    [string]$Memory = "8GB",
    [int]$Processors = 0,
    # Mirrored networking (Windows 11 22H2+ / Server 2025) makes the panel and game
    # servers reachable from other machines on your LAN, not just from this one.
    [switch]$Mirrored
)

$ErrorActionPreference = "Stop"

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this script from an elevated PowerShell (Run as Administrator)."
}

# --- 1. WSL2 and the distro -------------------------------------------------------------
$installed = (wsl.exe --list --quiet 2>$null) -replace "`0", "" | Where-Object { $_.Trim() -eq $Distro }
if (-not $installed) {
    Write-Host "Installing WSL2 and $Distro..." -ForegroundColor Cyan
    wsl.exe --install --distribution $Distro --no-launch
    Write-Host @"

WSL is installed. If Windows asks for a reboot, reboot and run this script again.
Otherwise, open '$Distro' from the Start menu once to create your Linux user,
then run this script again to finish.
"@ -ForegroundColor Yellow
    exit 0
}
wsl.exe --update
wsl.exe --set-default $Distro

# --- 2. .wslconfig ----------------------------------------------------------------------
$wslConfig = Join-Path $env:USERPROFILE ".wslconfig"
$lines = @("[wsl2]", "memory=$Memory", "vmIdleTimeout=-1")
if ($Processors -gt 0) { $lines += "processors=$Processors" }
if ($Mirrored) { $lines += "networkingMode=mirrored" }
if (Test-Path $wslConfig) {
    Copy-Item $wslConfig "$wslConfig.bak" -Force
    Write-Host "Backed up your existing .wslconfig to $wslConfig.bak" -ForegroundColor Yellow
}
Set-Content -Path $wslConfig -Value $lines -Encoding ASCII
Write-Host "Wrote $wslConfig" -ForegroundColor Cyan

# --- 3. Keep the distro running from boot -----------------------------------------------
# WSL stops a distro once nothing holds it open, which would take down Docker, Wings and
# the runner with it. This task starts it at boot and keeps one process alive in it.
$taskName = "WSL keep-alive ($Distro)"
$action = New-ScheduledTaskAction -Execute "wsl.exe" -Argument "--distribution $Distro --exec /bin/sh -c `"exec sleep infinity`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
$user = "$env:USERDOMAIN\$env:USERNAME"
$cred = Get-Credential -UserName $user -Message "Windows password for $user, so the task can run at boot without anyone logged in"
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -User $user -Password $cred.GetNetworkCredential().Password -RunLevel Limited -Force | Out-Null

# Restart WSL so the new .wslconfig applies, then start the distro through the task.
wsl.exe --shutdown
Start-ScheduledTask -TaskName $taskName
Write-Host "Registered and started scheduled task '$taskName'." -ForegroundColor Cyan

# --- 4. Next steps ----------------------------------------------------------------------
Write-Host @"

Windows side done. Next, open '$Distro' and follow deploy/windows/README.md:

    git clone https://github.com/<owner>/<repo>.git ~/panel
    cd ~/panel
    deploy/windows/setup-wsl.sh --admin-email you@example.com
"@ -ForegroundColor Green
