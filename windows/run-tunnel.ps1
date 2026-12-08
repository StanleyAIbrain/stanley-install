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

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path (Join-Path $Logs 'tunnel-supervisor.log') -Value $line -Encoding ASCII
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
