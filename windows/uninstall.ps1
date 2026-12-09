# uninstall.ps1 - stop Stanley Brain and remove its background tasks (Windows)
# Your memories are NEVER deleted (zero-deletion covenant): the data folder, the key
# and the Python environment stay where they are. Delete the folder yourself if you
# truly want them gone.
#
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\stanley-ai\uninstall.ps1"
# If Brain was installed from an administrator PowerShell, run this from one too.
# ASCII only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Continue'
function Get-EnvOr([string]$Name, [string]$Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}
$InstallDir = Get-EnvOr 'INSTALL_DIR' $PSScriptRoot
if (-not (Test-Path (Join-Path $InstallDir 'brain-settings.json'))) {
    $InstallDir = Get-EnvOr 'INSTALL_DIR' (Join-Path $env:USERPROFILE 'stanley-ai')
}
# Task names come from the install's own settings, so custom names are removed too.
$TaskBrain = 'StanleyAI Memory Server'
$TaskTunnel = 'StanleyAI Memory Tunnel'
$Cloudflared = Join-Path $InstallDir 'bin\cloudflared.exe'
$sf = Join-Path $InstallDir 'brain-settings.json'
if (Test-Path $sf) {
    try {
        $s = Get-Content -Raw -Encoding UTF8 -Path $sf | ConvertFrom-Json
        if ($s.TaskBrain) { $TaskBrain = $s.TaskBrain }
        if ($s.TaskTunnel) { $TaskTunnel = $s.TaskTunnel }
        if ($s.Cloudflared) { $Cloudflared = $s.Cloudflared }
    } catch { }
}
$MemExe = Join-Path $InstallDir 'memory-venv\Scripts\memory.exe'
$TaskBrain = Get-EnvOr 'STANLEY_TASK_BRAIN' $TaskBrain
$TaskTunnel = Get-EnvOr 'STANLEY_TASK_TUNNEL' $TaskTunnel

$fail = 0
foreach ($t in @($TaskBrain, $TaskTunnel)) {
    $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
    if ($task) {
        try {
            Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop
            Write-Host "  [ok] removed task '$t'" -ForegroundColor Green
        } catch {
            Write-Host ("  [X] could not remove task '{0}': {1}. Run this from an administrator PowerShell." -f $t, $_.Exception.Message) -ForegroundColor Red
            $fail = 1
        }
    }
}
# Stop anything still running from the PID files (stopping a task can leave its children behind).
# Only kill a PID that is still our exact program: after a reboot a stale PID can belong to anything.
foreach ($f in @('memory-server.pid', 'memory-tunnel.pid', 'quick-tunnel.pid')) {
    $pf = Join-Path $InstallDir $f
    if (Test-Path $pf) {
        $p = (Get-Content -Raw $pf).Trim()
        if ($p -match '^\d+$') {
            $pr = Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue
            if ($pr -and $pr.Path -and (@($MemExe, $Cloudflared) -contains $pr.Path)) {
                & taskkill.exe /PID $p /T /F 2>$null | Out-Null
            }
        }
        Remove-Item -Force $pf -ErrorAction SilentlyContinue
    }
}
if ($fail) {
    Write-Host "  [X] Brain may still be running. Your memories are untouched in $InstallDir\data" -ForegroundColor Red
} else {
    Write-Host "  [ok] Brain stopped. Your memories are still in $InstallDir\data" -ForegroundColor Green
}
exit $fail
