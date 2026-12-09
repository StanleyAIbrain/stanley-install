# run-brain.ps1 - Stanley Brain launcher + supervisor (Windows)
# Copied into the install folder by windows/install.ps1 and started by Task Scheduler.
# Windows counterpart of templates/memory-server.sh.tmpl + launchd KeepAlive:
#   sets the exact same environment as the Mac launcher, runs the covenant guard,
#   starts the memory server, and restarts it if it ever exits.
# ASCII only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Continue'
$Dir = $PSScriptRoot
# -Encoding UTF8: PS 5.1 otherwise reads as ANSI and garbles non-ASCII profile paths (Jose, Jurgen with accents).
$Settings = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $Dir 'brain-settings.json') | ConvertFrom-Json
$Logs = Join-Path $Dir 'logs'
New-Item -ItemType Directory -Force -Path $Logs | Out-Null

$SupLog = Join-Path $Logs 'supervisor.log'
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

$Data = Join-Path $Dir 'data'

# --- Ports (HTTP on one port, bound to localhost only; the tunnel is the only way in) ---
$env:MCP_HTTP_PORT = [string]$Settings.Port
$env:MCP_SSE_PORT = [string]$Settings.Port
$env:MCP_HTTP_HOST = '127.0.0.1'

# --- Storage: self-contained under the install dir ---
$env:MCP_MEMORY_STORAGE_BACKEND = 'sqlite_vec'
$env:MCP_MEMORY_BASE_DIR = $Data
$env:MCP_MEMORY_SQLITE_PATH = Join-Path $Data 'sqlite_vec.db'
$env:MCP_MEMORY_BACKUPS_PATH = Join-Path $Data 'backups'
# Model cache lives inside the install dir so a boot-time task never depends on a user profile.
# Both are needed: the engine (offline_mode.py) otherwise points SENTENCE_TRANSFORMERS_HOME at
# C:\Users\<USERNAME>\.cache, which sentence-transformers prefers over HF_HOME, and its offline
# fast path looks in HF_HOME\hub, so without this every boot re-downloads the model.
$env:HF_HOME = Join-Path $Dir 'hf-cache'
$env:SENTENCE_TRANSFORMERS_HOME = Join-Path $env:HF_HOME 'hub'
# No LAN advertising (engine default is mDNS on UDP 5353, which also triggers a firewall prompt).
$env:MCP_MDNS_ENABLED = 'false'

# --- Auth: API key only (no anonymous, no OAuth) ---
$env:MCP_CORS_ORIGINS = 'https://claude.ai,https://*.claude.ai'
$env:MCP_OAUTH_ENABLED = 'false'
$env:MCP_ALLOW_ANONYMOUS_ACCESS = 'false'
$env:MCP_API_KEY = (Get-Content -Raw -Path (Join-Path $Dir 'memory-server-api-key.txt')).Trim()

# --- Cognition with the zero-deletion safety config (identical to the Mac launcher) ---
$env:MCP_CONSOLIDATION_ENABLED = 'true'
$env:MCP_ASSOCIATIONS_ENABLED = 'false'   # load-bearing OFF - do not flip
$env:MCP_FORGETTING_ENABLED = 'false'     # load-bearing OFF - zero-deletion covenant
$env:MCP_COMPRESSION_ENABLED = 'false'    # load-bearing OFF - zero-deletion covenant
$env:MCP_CLUSTERING_ENABLED = 'true'
$env:MCP_DECAY_ENABLED = 'true'
$env:MCP_CONSOLIDATION_ARCHIVE_PATH = Join-Path $Data 'consolidation_archive'

# --- Shim chain (tag governance execs log-redact first), same as v1.6.0 ---
$env:PYTHONPATH = Join-Path $Dir 'reliability\tag-governance'
$env:STANLEY_TAG_GOVERNANCE = 'on'
# Windows Python defaults to cp1252 for open(); the shims read UTF-8 sources.
$env:PYTHONUTF8 = '1'
$env:PYTHONIOENCODING = 'utf-8'

$Python = Join-Path $Dir 'memory-venv\Scripts\python.exe'
$Memory = Join-Path $Dir 'memory-venv\Scripts\memory.exe'
$Guard = Join-Path $Dir 'reliability\covenant_guard.py'
$OutLog = Join-Path $Logs 'memory-server.out.log'
$ErrLog = Join-Path $Logs 'memory-server.err.log'
$PidFile = Join-Path $Dir 'memory-server.pid'
$env:COVENANT_INSTANCE = '{0}:{1}' -f $Settings.BrainHostname, $Settings.Port

Write-Log ('supervisor start (pid {0}, user {1})' -f $PID, [Environment]::UserName)

# If a previous supervisor died but its memory server is still running (the 5-minute watchdog
# restarted us), adopt it instead of starting a second server that would fight over the port.
if (Test-Path $PidFile) {
    $old = (Get-Content -Raw $PidFile).Trim()
    if ($old -match '^\d+$') {
        $op = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
        if ($op -and $op.Path -and ($op.Path -eq $Memory)) {
            Write-Log "adopting running memory server (pid $old)"
            $op.WaitForExit()
            Write-Log 'adopted memory server exited; restarting in 10s'
            Start-Sleep -Seconds 10
        }
    }
}

while ($true) {
    # -I: isolated mode, so the shim's PYTHONPATH does not load torch just to check four flags.
    # The guard's refusal text goes to the supervisor log (on the Mac it lands in the plist's error log).
    & $Python -I $Guard 2>&1 | ForEach-Object { Write-Log "guard: $_" }
    $guardCode = $LASTEXITCODE
    if ($guardCode -ne 0) {
        Write-Log "covenant guard refused to boot (exit $guardCode); retrying in 300s"
        Start-Sleep -Seconds 300
        continue
    }
    Move-OldLog $OutLog
    Move-OldLog $ErrLog
    $proc = Start-Process -FilePath $Memory -ArgumentList @('server', '--http') -NoNewWindow -PassThru `
        -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog
    $null = $proc.Handle   # keeps ExitCode readable after exit (PowerShell quirk)
    Set-Content -Path $PidFile -Value $proc.Id -Encoding ASCII
    Write-Log ('memory server started (pid {0})' -f $proc.Id)
    $proc.WaitForExit()
    Write-Log ('memory server exited (code {0}); restarting in 10s' -f $proc.ExitCode)
    Start-Sleep -Seconds 10
}
