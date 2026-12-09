# run-tunnel.ps1 - Cloudflare named-tunnel runner + supervisor (Windows)
# Copied into the install folder by windows/install.ps1 and started by Task Scheduler.
# Windows counterpart of templates/memory-tunnel.sh.tmpl + launchd KeepAlive.
# ASCII only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Continue'
$Dir = $PSScriptRoot
# -Encoding UTF8: PS 5.1 otherwise reads as ANSI and garbles non-ASCII profile paths.
$Settings = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $Dir 'brain-settings.json') | ConvertFrom-Json
$Logs = Join-Path $Dir 'logs'
New-Item -ItemType Directory -Force -Path $Logs | Out-Null
$SupLog = Join-Path $Logs 'tunnel-supervisor.log'

function Write-Log([string]$Message) {
    # Cap the supervisor log at 5 MB (keep one previous copy).
    if ((Test-Path $SupLog) -and (Get-Item $SupLog).Length -gt 5MB) { Move-Item -Force -Path $SupLog -Destination ($SupLog + '.prev') }
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $SupLog -Value $line -Encoding ASCII
}

function Move-OldLog([string]$Path) {
    if (Test-Path $Path) {
        if ((Get-Item $Path).Length -gt 0) { Move-Item -Force -Path $Path -Destination ($Path + '.prev') }
    }
}

$Cloudflared = $Settings.Cloudflared
$Config = Join-Path $Dir 'config-memory.yml'
$OutLog = Join-Path $Logs 'memory-tunnel.out.log'
$ErrLog = Join-Path $Logs 'memory-tunnel.err.log'
$PidFile = Join-Path $Dir 'memory-tunnel.pid'

Write-Log ('tunnel supervisor start (pid {0}, user {1})' -f $PID, [Environment]::UserName)

# If a previous supervisor died but its cloudflared is still running (the 5-minute watchdog
# restarted us), adopt it instead of starting a second copy.
if (Test-Path $PidFile) {
    $old = (Get-Content -Raw $PidFile).Trim()
    if ($old -match '^\d+$') {
        $op = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
        if ($op -and $op.Path -and ($op.Path -eq $Cloudflared)) {
            Write-Log "adopting running cloudflared (pid $old)"
            $op.WaitForExit()
            Write-Log 'adopted cloudflared exited; restarting in 10s'
            Start-Sleep -Seconds 10
        }
    }
}

while ($true) {
    Move-OldLog $OutLog
    Move-OldLog $ErrLog
    # One pre-quoted string: Windows PowerShell 5.1 does not quote array args that contain spaces.
    $argLine = 'tunnel --config "{0}" run {1}' -f $Config, $Settings.TunnelName
    $proc = Start-Process -FilePath $Cloudflared -ArgumentList $argLine `
        -NoNewWindow -PassThru -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog
    $null = $proc.Handle
    Set-Content -Path $PidFile -Value $proc.Id -Encoding ASCII
    Write-Log ('cloudflared started (pid {0})' -f $proc.Id)
    $proc.WaitForExit()
    Write-Log ('cloudflared exited (code {0}); restarting in 10s' -f $proc.ExitCode)
    Start-Sleep -Seconds 10
}
