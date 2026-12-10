#Requires -Version 5.1
# ============================================================================
# stanley-install for Windows - the Stanley appliance installer (Windows 10/11, x64)
#
# Windows counterpart of ../install.sh (v1.6.0). Same brain, same pinned
# packages, same security hardening, same reliability layer, same verify gates.
# Differences are only where Windows differs from macOS:
#   Homebrew  -> python.org Python 3.13 (winget if missing) + cloudflared.exe download
#   launchd   -> Task Scheduler. Run from an ADMIN PowerShell and Brain starts at
#                boot with nobody logged in (survives Windows Update restarts).
#                Run as a normal user and it starts when you log in (like the Mac).
#   chmod 600 -> file ACL: only your Windows account can read the key
#
# Run (PowerShell, from the repo folder):
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\install.ps1
#
# OVERRIDES (env vars; all optional) - same names as the Mac installer where shared:
#   INSTALL_DIR        default: %USERPROFILE%\stanley-ai
#   PORT               default: 8765
#   BASE_DOMAIN        prompted if unset (production)
#   BRAIN_HOSTNAME     default: brain.<BASE_DOMAIN>
#   TUNNEL_NAME        default: stanley-brain
#   SANDBOX            default: 0  (1 = throwaway quick tunnel, no Cloudflare login/DNS)
#   ASSUME_YES         default: 0  (1 = non-interactive)
#   STANLEY_RUN_AS     default: auto (startup if admin, else logon) | startup | logon
#   STANLEY_TASK_BRAIN default: StanleyAI Memory Server
#   STANLEY_TASK_TUNNEL default: StanleyAI Memory Tunnel
#   STANLEY_PYTHON     path to a Python 3.13 x64 python.exe to use
#   STANLEY_NEW_KEY    default: 0  (1 = mint a new API key even if one exists)
#   SKIP_POWER         default: 0  (1 = do not change sleep settings)
#   SANDBOX_PUBLIC     default: 1  (sandbox only: 0 = skip the quick tunnel; "public" checks run
#                      against localhost. Cloudflare rate-limits quick tunnels, so CI uses this
#                      for its reinstall pass.)
#
# -LibraryOnly: define the functions and read config, then stop (used by windows\tests\ci-extras.ps1).
#
# ASCII only on purpose: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.
# ============================================================================
param([switch]$LibraryOnly)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is 10x slower with the progress bar

function Get-EnvOr([string]$Name, [string]$Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}
function Ok([string]$m)   { Write-Host "  [ok] $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "  $m" -ForegroundColor Cyan }
function Warn([string]$m) { Write-Host "  [!] $m" -ForegroundColor Yellow }
function Die([string]$m)  { Write-Host "  [X] $m" -ForegroundColor Red; exit 1 }
function Step([string]$m) { Write-Host ""; Write-Host "> $m" -ForegroundColor White }

# Run a native program without PowerShell 5.1 turning its stderr into a terminating error.
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Exe @Arguments | Out-Host } finally { $ErrorActionPreference = $old }
    return $LASTEXITCODE
}
# Same, but capture stdout as text.
function Get-NativeOutput {
    param([string]$Exe, [string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @Arguments 2>$null } finally { $ErrorActionPreference = $old }
    if ($null -eq $out) { return '' }
    return (($out | ForEach-Object { "$_" }) -join "`n").Trim()
}
function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}
# chmod 600 equivalent: remove inherited access, grant only the current Windows account.
function Protect-File([string]$Path) {
    # Write a brand-new permission list holding only this account, instead of editing the
    # inherited one with icacls: on Windows Server 2025, "icacls /inheritance:r" left the
    # folder's three default entries behind as explicit copies (CI run 5).
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            $me, [System.Security.AccessControl.FileSystemRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)))
        [IO.File]::SetAccessControl($Path, $acl)
    } catch {
        Die ("could not restrict permissions on {0} ({1}). The Mac install aborts here too." -f $Path, $_.Exception.Message)
    }
    Assert-PrivateFile $Path
}
# Verify, don't assume: exactly one access rule, for this account, with inheritance cut.
function Assert-PrivateFile([string]$Path) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $acl = Get-Acl -LiteralPath $Path
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (-not $acl.AreAccessRulesProtected -or $rules.Count -ne 1 -or $rules[0].IdentityReference.Value -ne $sid) {
        $detail = ($rules | ForEach-Object {
            $inh = ''
            if ($_.IsInherited) { $inh = ' (inherited)' }
            '{0}:{1}{2}' -f $_.IdentityReference.Value, $_.FileSystemRights, $inh
        }) -join '; '
        Die ("permissions on {0} are not private (protected={1}; {2})" -f $Path, $acl.AreAccessRulesProtected, $detail)
    }
}
# A folder outside the user profile (e.g. C:\something) inherits "Authenticated Users: Modify",
# which would let any local user edit scripts the boot-time task runs. Lock it to this account,
# SYSTEM and Administrators.
function Protect-Dir([string]$Path) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $trusted = @($sid, 'S-1-5-18', 'S-1-5-32-544')
    # Drop any explicit grants someone else put on a pre-created folder, then lock it down.
    $null = Get-NativeOutput 'icacls.exe' @($Path, '/reset')
    $null = Get-NativeOutput 'icacls.exe' @($Path, '/inheritance:r', '/grant:r',
        ('*{0}:(OI)(CI)F' -f $sid), '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
    if ($LASTEXITCODE -ne 0) { Die "could not restrict permissions on $Path" }
    $null = Get-NativeOutput 'icacls.exe' @($Path, '/setowner', ('*{0}' -f $sid))
    # Verify: the owner can always rewrite permissions, so a foreign owner is a hard stop.
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($trusted -notcontains $owner) { Die "$Path is owned by another account ($owner). Use a different INSTALL_DIR." }
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($trusted -notcontains $r.IdentityReference.Value) { Die "$Path still grants access to $($r.IdentityReference.Value). Use a different INSTALL_DIR." }
    }
}
# HTTP status code via the curl.exe that ships with Windows 10/11 (same checks as the Mac).
# Anything carrying the API key goes through a private curl config file (-K), never the command
# line: Windows process auditing, Sysmon and EDR tools record full command lines.
function Get-HttpCode {
    param([string]$Url, [string]$Method = 'GET', [string[]]$Headers = @(), [string]$BodyFile = '', [int]$MaxTime = 30,
          [string[]]$SecretHeaders = @(), [switch]$SecretUrl, [string]$Resolve = '')
    $a = @('-s', '-o', 'NUL', '-w', '%{http_code}', '--max-time', "$MaxTime", '-X', $Method)
    if ($Resolve) { $a += @('--resolve', $Resolve) }
    foreach ($h in $Headers) { $a += @('-H', $h) }
    if ($BodyFile) { $a += @('--data-binary', "@$BodyFile") }
    $cfg = $null
    if ($SecretHeaders.Count -gt 0 -or $SecretUrl) {
        $cfg = Join-Path $InstallDir ('curl-' + [guid]::NewGuid().ToString('N') + '.cfg')
        Write-Utf8NoBom $cfg ''
        Protect-File $cfg
        $lines = @()
        foreach ($h in $SecretHeaders) { $lines += ('header = "{0}"' -f $h) }
        if ($SecretUrl) { $lines += ('url = "{0}"' -f $Url) }
        Write-Utf8NoBom $cfg (($lines -join "`n") + "`n")
        $a += @('-K', $cfg)
    }
    if (-not $SecretUrl) { $a += $Url }
    try { $code = Get-NativeOutput 'curl.exe' $a }
    finally { if ($cfg) { Remove-Item -Force -LiteralPath $cfg -ErrorAction SilentlyContinue } }
    if (-not $code) { return '000' }
    return $code
}
# Poll until HTTP 200. When this PC cannot resolve the host (curl exit 6), e.g. a brand-new
# tunnel hostname its DNS cache still remembers as "no such host", ask Cloudflare's resolver for
# $PinHost again on every try and check through that address.
function Wait-Http200([string]$Url, [int]$Seconds, [string]$PinHost = '') {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $script:LastResult = 'no answer'
    while ((Get-Date) -lt $deadline) {
        $code = Get-HttpCode -Url $Url -MaxTime 10
        $rc = $LASTEXITCODE
        if ($rc -eq 6 -and $PinHost) {
            $ip = Get-CloudflareA $PinHost
            if ($ip) {
                $script:CfIp = $ip
                $pinTo = '{0}:443:{1}' -f $PinHost, $ip
                $code = Get-HttpCode -Url $Url -MaxTime 10 -Resolve $pinTo
                $rc = $LASTEXITCODE
                if ($code -eq '200') { $script:Pin = $pinTo }
            }
        }
        $script:LastResult = "HTTP $code, curl exit $rc"
        if ($code -eq '200') { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}
# A record for a name from Cloudflare's resolver (1.1.1.1), bypassing this PC's DNS cache.
# Returns '' while the name does not exist yet; $null when 1.1.1.1 cannot be reached at all.
function Get-CloudflareA([string]$Name) {
    try {
        $r = Resolve-DnsName -Name $Name -Type A -Server 1.1.1.1 -DnsOnly -QuickTimeout -ErrorAction Stop |
            Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
        if ($r) { return $r.IPAddress }
        return ''
    } catch {
        # 9003 = name does not exist, 9501 = no records: keep waiting. Anything else: unreachable.
        if ((@(9003, 9501) -contains $_.Exception.NativeErrorCode) -or
            ($_.FullyQualifiedErrorId -match 'DNS_ERROR_RCODE_NAME_ERROR|DNS_INFO_NO_RECORDS')) { return '' }
        return $null
    }
}
function Show-LogTail([string]$Path) {
    if (Test-Path $Path) {
        Write-Host "  --- last lines of $Path ---" -ForegroundColor DarkGray
        Get-Content -Path $Path -Tail 40 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    }
}
function Stop-FromPidFile([string]$PidFile, [string[]]$ExpectedPaths) {
    if (Test-Path $PidFile) {
        $p = (Get-Content -Raw $PidFile).Trim()
        if ($p -match '^\d+$') {
            # Only kill if that PID is still our exact program: after a reboot a stale PID can
            # belong to anything, including some other python.
            $pr = Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue
            if ($pr -and $pr.Path -and ($ExpectedPaths -contains $pr.Path)) {
                $null = Get-NativeOutput 'taskkill.exe' @('/PID', $p, '/T', '/F')
            }
        }
        Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
    }
}
# Can ordinary local users change files in this folder? (Code the boot task runs must not be.)
function Test-WritableByUsers([string]$Dir) {
    try { $acl = Get-Acl -LiteralPath $Dir } catch { return $false }
    foreach ($r in $acl.Access) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        if ($r.IdentityReference.Value -notmatch '(Authenticated Users|\\Users|^Everyone)$') { continue }
        if ($r.FileSystemRights.ToString() -match 'Write|Modify|FullControl|AppendData|CreateFiles|268435456|-536805376|1073741824') { return $true }
    }
    return $false
}

# ---- Python discovery ----
function Test-Python313([string]$Exe) {
    if (-not $Exe) { return $false }
    if (-not (Test-Path -LiteralPath $Exe)) { return $false }
    if ($Exe -like '*\WindowsApps\*') { return $false }   # Store stub/Store Python: sandboxed AppData breaks services
    # No double quotes inside native args: Windows PowerShell 5.1 strips them.
    $probe = Get-NativeOutput $Exe @('-c', "import sys,struct,platform;print('%d.%d %d %s' % (sys.version_info[0], sys.version_info[1], struct.calcsize('P')*8, platform.machine()))")
    return ($probe -eq '3.13 64 AMD64')
}
function Find-Python313 {
    $c = New-Object System.Collections.Generic.List[string]
    $o = Get-EnvOr 'STANLEY_PYTHON' ''
    if ($o) { $c.Add($o) }
    $c.Add((Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe'))
    $c.Add((Join-Path $env:ProgramFiles 'Python313\python.exe'))
    if (Get-Command py.exe -ErrorAction SilentlyContinue) {
        $p = Get-NativeOutput 'py.exe' @('-3.13', '-c', 'import sys;print(sys.executable)')
        if ($p) { $c.Add($p) }
    }
    foreach ($n in @('python3.13.exe', 'python.exe', 'python3.exe')) {
        Get-Command $n -All -ErrorAction SilentlyContinue | ForEach-Object { $c.Add($_.Source) }
    }
    foreach ($x in $c) { if (Test-Python313 $x) { return $x } }
    return $null
}
function Install-PythonWithWinget {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { return }
    Info 'Python 3.13 not found; installing it for this user with winget...'
    $wc = Invoke-Native 'winget.exe' @('install', '-e', '--id', 'Python.Python.3.13', '--scope', 'user', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($wc -ne 0) { Warn "winget exited with code $wc" }
}

# ---- cloudflared ----
# Always our own verified copy inside the locked install folder: a cloudflared found on PATH may
# be a package-manager shim (not Cloudflare-signed) or sit in a folder other users can change.
# CI confirmed (Dec 9 2026) the official Windows build is Authenticode-signed by Cloudflare, Inc.
function Test-CloudflareSigned([string]$Path) {
    $s = Get-AuthenticodeSignature -FilePath $Path
    return ($s.Status -eq 'Valid' -and $s.SignerCertificate.Subject -match '(^|,\s*)O="?Cloudflare, Inc\.')
}

# ---- background tasks + tunnel config (use $InstallDir, $Port, $RunAs, $BrainHostname, $Cf) ----
function Register-BrainTask([string]$Name, [string]$ScriptPath) {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $ScriptPath
    $action = New-ScheduledTaskAction -Execute $ps -Argument $argLine -WorkingDirectory $InstallDir
    # ExecutionTimeLimit 0 = no limit (the default 72h would kill Brain on day 3).
    # Priority 4 = normal; the task default (7) runs Brain and its children below normal CPU and I/O.
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew `
        -Priority 4
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    # Watchdog: also try every 5 minutes. IgnoreNew makes it a no-op while Brain runs; if the
    # supervisor itself ever dies, or a Fast Startup power-on skips the boot trigger (Windows 10/11
    # "Shut down" is really hibernation), Brain is back within 5 minutes.
    $watchdog = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $script:RegisteredAs = $RunAs
    if ($RunAs -eq 'startup') {
        try {
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
            $trigger = New-ScheduledTaskTrigger -AtStartup
            Register-ScheduledTask -TaskName $Name -Action $action -Trigger @($trigger, $watchdog) -Settings $settings -Principal $principal -Force | Out-Null
            return
        } catch {
            Warn ("start-at-boot registration failed ({0}); falling back to start-at-login." -f $_.Exception.Message)
            $script:RegisteredAs = 'logon'
        }
    }
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    Register-ScheduledTask -TaskName $Name -Action $action -Trigger @($trigger, $watchdog) -Settings $settings -Principal $principal -Force | Out-Null
}

# Named-tunnel config (production path; CI also runs it against a dummy tunnel).
function Write-TunnelConfig([string]$TunnelId, [string]$CredsPath) {
    # YAML single-quoted string: a literal apostrophe in the path is written as two.
    $credsYaml = $CredsPath.Replace('\', '/').Replace("'", "''")
    $cfg = "tunnel: $TunnelId`ncredentials-file: '$credsYaml'`ningress:`n  - hostname: $BrainHostname`n    service: http://127.0.0.1:$Port`n  - service: http_status:404`n"
    $file = Join-Path $InstallDir 'config-memory.yml'
    Write-Utf8NoBom $file $cfg
    if ((Invoke-Native $Cf @('tunnel', '--config', $file, 'ingress', 'validate')) -ne 0) { Die 'cloudflared rejected the tunnel config.' }
    Ok 'tunnel config written and validated'
}

# Start a task and confirm it is actually running. A boot-time (S4U) task can register fine and
# still fail to log on (domain policy, some Microsoft/Azure AD accounts): then fall back to logon.
function Start-BrainTask([string]$Name, [string]$ScriptPath) {
    Start-ScheduledTask -TaskName $Name
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Seconds 1
        if ((Get-ScheduledTask -TaskName $Name).State -eq 'Running') { return }
    }
    $last = (Get-ScheduledTaskInfo -TaskName $Name).LastTaskResult
    if ($script:RegisteredAs -eq 'startup') {
        Warn ("start-at-boot task did not start (result {0}); falling back to start-at-login." -f $last)
        # Stop a slow-starting S4U instance first, or two supervisors could fight over the port.
        Stop-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
        $script:RunAs = 'logon'
        Register-BrainTask $Name $ScriptPath
        Start-ScheduledTask -TaskName $Name
        Start-Sleep -Seconds 5
        if ((Get-ScheduledTask -TaskName $Name).State -eq 'Running') { return }
        $last = (Get-ScheduledTaskInfo -TaskName $Name).LastTaskResult
    }
    Die ("task '{0}' will not start (last result {1}). Open Task Scheduler to see why." -f $Name, $last)
}


# ---- locate the package (shared files live in the repo root next to install.sh) ----
$WinDir = $PSScriptRoot
$RepoRoot = Split-Path -Parent $WinDir

# ---- config (defaults = production) ----
$InstallDir   = Get-EnvOr 'INSTALL_DIR' (Join-Path $env:USERPROFILE 'stanley-ai')
$Port         = [int](Get-EnvOr 'PORT' '8765')
$TunnelName   = Get-EnvOr 'TUNNEL_NAME' 'stanley-brain'
$Sandbox      = (Get-EnvOr 'SANDBOX' '0') -eq '1'
# SANDBOX_PUBLIC=0 (sandbox only) skips the throwaway quick tunnel; see the header.
$SandboxLocalOnly = $Sandbox -and ((Get-EnvOr 'SANDBOX_PUBLIC' '1') -eq '0')
$AssumeYes    = (Get-EnvOr 'ASSUME_YES' '0') -eq '1'
$RunAs        = (Get-EnvOr 'STANLEY_RUN_AS' 'auto').ToLower()
$TaskBrain    = Get-EnvOr 'STANLEY_TASK_BRAIN' 'StanleyAI Memory Server'
$TaskTunnel   = Get-EnvOr 'STANLEY_TASK_TUNNEL' 'StanleyAI Memory Tunnel'
$NewKey       = (Get-EnvOr 'STANLEY_NEW_KEY' '0') -eq '1'
$SkipPower    = (Get-EnvOr 'SKIP_POWER' '0') -eq '1'
$BaseDomain   = Get-EnvOr 'BASE_DOMAIN' ''
$BrainHostname = Get-EnvOr 'BRAIN_HOSTNAME' ''
$InstallDir   = [IO.Path]::GetFullPath($InstallDir)
$BinDir       = Join-Path $InstallDir 'bin'
$KeyFile      = Join-Path $InstallDir 'memory-server-api-key.txt'
$env:PYTHONUTF8 = '1'          # the hardening tool reads UTF-8 sources with open()
$env:PYTHONIOENCODING = 'utf-8'

if ($TunnelName -notmatch '^[A-Za-z0-9._-]+$') { Die "TUNNEL_NAME may only use letters, digits, dot, dash, underscore." }
if ($TaskBrain -notmatch '^[A-Za-z0-9 ._-]+$' -or $TaskTunnel -notmatch '^[A-Za-z0-9 ._-]+$') { Die 'Task names may only use letters, digits, spaces, dot, dash, underscore.' }

# Dot-sourced by windows\tests\ci-extras.ps1 for its functions and config only: stop here.
if ($LibraryOnly) { return }

# ============================================================================
Step '1. Preflight'
$arch = $env:PROCESSOR_ARCHITECTURE
if ($env:PROCESSOR_ARCHITEW6432) { $arch = $env:PROCESSOR_ARCHITEW6432 }
if ($arch -eq 'ARM64') { Die 'Windows on ARM is not supported yet (one pinned package has no ARM build). Use an x64 PC or a Mac.' }
if ($arch -ne 'AMD64') { Die "64-bit Windows (x64) required; this PC reports $arch." }
if ([Environment]::OSVersion.Version.Major -lt 10) { Die 'Windows 10 or 11 required.' }
if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { Die 'curl.exe not found (ships with Windows 10 1803+). Update Windows.' }
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Ok ("Windows {0} x64, PowerShell {1}, admin: {2}" -f [Environment]::OSVersion.Version, $PSVersionTable.PSVersion, $IsAdmin)

$Py = Find-Python313
if (-not $Py) {
    Install-PythonWithWinget
    $Py = Find-Python313
}
if (-not $Py) { Die 'Python 3.13 (64-bit) required. Install it from https://www.python.org/downloads/windows/ then rerun.' }
$sqliteOk = Get-NativeOutput $Py @('-c', "import sqlite3;c=sqlite3.connect(':memory:');c.enable_load_extension(True);print('ok')")
if ($sqliteOk -ne 'ok') { Die "This Python cannot load SQLite extensions (needed for vector search): $Py" }
Ok "Python 3.13 x64 with SQLite extensions ($Py)"
if (Get-Command claude -ErrorAction SilentlyContinue) { Ok 'Claude Code present' } else { Warn 'Claude Code not found (needed later only for the optional plugin step)' }

$longPaths = 0
try { $longPaths = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -ErrorAction Stop).LongPathsEnabled } catch { }
if ($longPaths -ne 1 -and $InstallDir.Length -gt 60) {
    Warn "Install path is long ($($InstallDir.Length) chars) and Windows long paths are off; torch may fail to unpack. Use a shorter INSTALL_DIR if pip fails."
}

# SAFETY GUARD: never clobber a running brain (protects a live install from an accidental rerun).
$existing = Get-ScheduledTask -TaskName $TaskBrain -ErrorAction SilentlyContinue
if ($existing -and $existing.State -eq 'Running') {
    Die "Scheduled task '$TaskBrain' is already running. Refusing to clobber a running brain.
     Stop it first (windows\uninstall.ps1), or use distinct STANLEY_TASK_BRAIN / INSTALL_DIR / PORT."
}
$listening = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
if ($listening) { Die "Port $Port is already in use on this PC. Pick another with PORT=..." }

# How Brain starts in the background.
if ($RunAs -eq 'auto') { if ($IsAdmin) { $RunAs = 'startup' } else { $RunAs = 'logon' } }
if ($RunAs -ne 'startup' -and $RunAs -ne 'logon') { Die "STANLEY_RUN_AS must be auto, startup or logon (got '$RunAs')." }
if ($RunAs -eq 'startup' -and -not $IsAdmin) { Die 'STANLEY_RUN_AS=startup needs PowerShell opened with "Run as administrator".' }
if ($RunAs -eq 'startup') { Ok 'Brain will start at boot, even with nobody logged in' }
else { Warn 'Not an admin PowerShell: Brain will start when you log in. After a restart (including Windows Update) it stays off until someone logs in. Rerun as administrator to start at boot instead.' }

# Everything (task, key, Cloudflare login) belongs to the account running this script. If an
# IT admin opened PowerShell with a different account, Brain ends up under that account.
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$console = $null
try { $console = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName } catch { }
if ($console -and $console -ne $me) {
    Warn "You are installing as $me, but $console is signed in at this PC. Brain, its key and its Cloudflare login will belong to $me."
    if (-not $AssumeYes) {
        $ans = (Read-Host '  Continue anyway? (y/N)').Trim().ToLower()
        if ($ans -ne 'y' -and $ans -ne 'yes') { Die 'Stopped. Open PowerShell as administrator from the account that uses this PC, then rerun.' }
    }
}
# The boot task runs as this account, using the base Python the venv points at. If ordinary
# users can change files in that folder, they could get code run as this account.
if ($RunAs -eq 'startup' -and (Test-WritableByUsers (Split-Path -Parent $Py))) {
    Warn ("Other local users can change files in {0}. Install Python 3.13 per-user from python.org (the default) and rerun, or accept the risk on a single-user PC." -f (Split-Path -Parent $Py))
}

# ============================================================================
Step '2. Domain -> brain hostname'
if ($Sandbox) {
    if (-not $BrainHostname) { $BrainHostname = 'sandbox.local' }
    Info 'SANDBOX mode: skipping domain prompt; public URL comes from a throwaway quick tunnel.'
} else {
    if (-not $BaseDomain) {
        if ($AssumeYes) { Die 'BASE_DOMAIN required in non-interactive mode.' }
        $BaseDomain = (Read-Host '  Enter your base domain (e.g. yourcompany.com)').Trim()
    }
    if (-not $BaseDomain) { Die 'No base domain.' }
    if (-not $BrainHostname) { $BrainHostname = "brain.$BaseDomain" }
    if ($BrainHostname -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$') {
        Die "'$BrainHostname' is not a valid hostname (letters, digits, dots and dashes only)."
    }
    Ok "brain hostname: $BrainHostname"
}

# ============================================================================
Step '3. Install dir + Python venv + pinned deps'
foreach ($d in @($InstallDir, (Join-Path $InstallDir 'logs'), (Join-Path $InstallDir 'data'), (Join-Path $InstallDir 'data\backups'), $BinDir)) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}
$ProfileRoot = [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\') + '\'
if (-not $InstallDir.StartsWith($ProfileRoot, [StringComparison]::OrdinalIgnoreCase)) {
    Protect-Dir $InstallDir
    Ok "install folder is outside your profile; locked to you, SYSTEM and Administrators"
}
$Venv = Join-Path $InstallDir 'memory-venv'
$VPy = Join-Path $Venv 'Scripts\python.exe'
if (-not (Test-Path $VPy)) {
    if ((Invoke-Native $Py @('-m', 'venv', $Venv)) -ne 0) { Die 'could not create the Python virtual environment.' }
}
Info 'pip install -r requirements.txt (pinned, ~85 pkgs; first run downloads torch - slow)...'
$null = Invoke-Native $VPy @('-m', 'pip', 'install', '--quiet', '--disable-pip-version-check', '--upgrade', 'pip')
$req = Join-Path $RepoRoot 'requirements.txt'
$reqWin = Join-Path $WinDir 'requirements-windows.txt'
if ((Invoke-Native $VPy @('-m', 'pip', 'install', '--quiet', '--disable-pip-version-check', '--only-binary=:all:', '-r', $req, '-r', $reqWin)) -ne 0) {
    Die 'pip install failed (see above). Nothing was launched.'
}
# torch needs the Microsoft Visual C++ runtime; a clean PC may not have it, and the engine would
# then fail at startup with only a health timeout to show for it. Catch it here instead.
if ((Invoke-Native $VPy @('-c', 'import torch, sqlite_vec, sentence_transformers')) -ne 0) {
    Die 'the AI libraries installed but will not load. Install the Microsoft Visual C++ runtime (winget install Microsoft.VCRedist.2015+.x64), then rerun.'
}
$mv = Get-NativeOutput (Join-Path $Venv 'Scripts\memory.exe') @('--version')
Ok "mcp-memory-service $mv installed in $Venv"

# ----------------------------------------------------------------------------
Step '3b. Apply security hardening (app-layer, portable - no edge dependency)'
# FIX1 (mandatory): documents router behind the API key. FIX3: header-only key on /api/*.
# FIX4: no public OpenAPI schema/docs. Same tool as the Mac; exits non-zero on drift.
if ((Invoke-Native $VPy @((Join-Path $RepoRoot 'update\tools\apply_security_hardening.py'))) -ne 0) {
    Die 'security hardening patch failed (FIX1 mandatory). Install aborted; nothing was launched.'
}
Ok 'security hardening applied to the installed package'

# ============================================================================
Step '4. API key'
$key = ''
if ((Test-Path $KeyFile) -and -not $NewKey) {
    $key = (Get-Content -Raw $KeyFile).Trim()
    if ($key -notmatch '^[0-9a-f]{64}$') { $key = '' }
}
if ($key) {
    Ok "reusing the existing key in $KeyFile (connectors keep working; STANLEY_NEW_KEY=1 to rotate)"
} else {
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $key = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    # Lock the empty file first, then write the key: it is never readable by anyone else, even briefly.
    Write-Utf8NoBom $KeyFile ''
    Protect-File $KeyFile
    Write-Utf8NoBom $KeyFile ($key + "`n")
    Ok "new key written to $KeyFile"
}
Protect-File $KeyFile
Ok 'key file readable only by this Windows account'

# ============================================================================
Step '4b. Install reliability layer (covenant guard + shims)'
$Rel = Join-Path $InstallDir 'reliability'
# File-by-file copies so a rerun refreshes the shims in place instead of nesting folders.
foreach ($shim in @('log-redact', 'tag-governance')) {
    $dst = Join-Path $Rel $shim
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    $src = Join-Path (Join-Path (Join-Path $RepoRoot 'update\reliability') $shim) 'sitecustomize.py'
    Copy-Item -Force -LiteralPath $src -Destination $dst
    if (-not (Test-Path -LiteralPath (Join-Path $dst 'sitecustomize.py'))) { Die "reliability shim $shim was not installed." }
}
Copy-Item -Force -LiteralPath (Join-Path $WinDir 'reliability\covenant_guard.py') -Destination $Rel
if (-not (Test-Path -LiteralPath (Join-Path $Rel 'covenant_guard.py'))) { Die 'covenant guard was not installed.' }
Ok 'reliability layer staged (guard + log-redact + tag-governance)'

# ============================================================================
Step '5. cloudflared'
$Cf = Join-Path $BinDir 'cloudflared.exe'
if ((Test-Path $Cf) -and -not (Test-CloudflareSigned $Cf)) {
    Warn 'existing cloudflared copy failed the signature check; replacing it'
    Move-Item -Force -LiteralPath $Cf -Destination ($Cf + '.rejected')
}
if (-not (Test-Path $Cf)) {
    Info 'downloading cloudflared (official Cloudflare release on GitHub)...'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe' -OutFile $Cf
}
if (-not (Test-CloudflareSigned $Cf)) {
    Die ("downloaded cloudflared is not validly signed by Cloudflare (status: {0}). Not running it." -f (Get-AuthenticodeSignature -FilePath $Cf).Status)
}
Ok 'cloudflared signature verified (Cloudflare, Inc.)'
Ok ('cloudflared: ' + (Get-NativeOutput $Cf @('--version')))

# ============================================================================
Step '6. Write settings + launchers, register the background task, start Brain'
$settingsObj = [ordered]@{ Port = $Port; BrainHostname = $BrainHostname; TunnelName = $TunnelName; Cloudflared = $Cf; RunAs = $RunAs;
    TaskBrain = $TaskBrain; TaskTunnel = $TaskTunnel }
Write-Utf8NoBom (Join-Path $InstallDir 'brain-settings.json') ($settingsObj | ConvertTo-Json)
Copy-Item -Force (Join-Path $WinDir 'run-brain.ps1') $InstallDir
Copy-Item -Force (Join-Path $WinDir 'run-tunnel.ps1') $InstallDir
Copy-Item -Force (Join-Path $WinDir 'uninstall.ps1') $InstallDir
Get-ChildItem -Path $InstallDir -Filter '*.ps1' | Unblock-File -ErrorAction SilentlyContinue

$MemExe = Join-Path $Venv 'Scripts\memory.exe'
Stop-FromPidFile (Join-Path $InstallDir 'memory-server.pid') @($MemExe)
Register-BrainTask $TaskBrain (Join-Path $InstallDir 'run-brain.ps1')
Start-BrainTask $TaskBrain (Join-Path $InstallDir 'run-brain.ps1')
$RunAs = $script:RegisteredAs
if ($settingsObj.RunAs -ne $RunAs) {
    # Start-at-boot fell back to start-at-login: record what is really registered.
    $settingsObj.RunAs = $RunAs
    $sf = Join-Path $InstallDir 'brain-settings.json'
    Write-Utf8NoBom ($sf + '.new') ($settingsObj | ConvertTo-Json)
    [IO.File]::Replace(($sf + '.new'), $sf, $null)   # atomic swap; run-brain.ps1 reads this file at start
}
Ok "task '$TaskBrain' registered ($RunAs) and running"

# ============================================================================
Step '7. VERIFY brain locally (fresh empty DB)'
$Local = "http://127.0.0.1:$Port"
if (-not (Wait-Http200 "$Local/api/health" 300)) {
    Show-LogTail (Join-Path $InstallDir 'logs\supervisor.log')
    Show-LogTail (Join-Path $InstallDir 'logs\memory-server.err.log')
    Die "brain did not answer /api/health within 5 minutes ($script:LastResult)."
}
Ok '/api/health -> 200'
$Init = Join-Path $InstallDir 'mcp-init.json'
Write-Utf8NoBom $Init '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"stanley-install","version":"1.0"}}}'
$Accept = 'Accept: application/json, text/event-stream'
$Json = 'Content-Type: application/json'
$nk = Get-HttpCode -Url "$Local/mcp" -Method POST -Headers @($Json, $Accept) -BodyFile $Init
$wk = Get-HttpCode -Url "$Local/mcp" -Method POST -Headers @($Json, $Accept) -SecretHeaders @("Authorization: Bearer $key") -BodyFile $Init
Info "no-key /mcp -> $nk (expect 401)   with-key /mcp -> $wk (expect 200)"
if ($nk -ne '401') { Die "local no-key check expected 401, got $nk" }
if ($wk -ne '200') { Die "local with-key check expected 200, got $wk" }
Ok 'brain is key-gated locally'
# FIX5 - the documents door must be SHUT: 401/403 = blocked; 2xx/422 = the request reached the app.
$dnk = Get-HttpCode -Url "$Local/api/documents/upload" -Method POST -MaxTime 15
$dwk = Get-HttpCode -Url "$Local/api/documents/upload" -Method POST -SecretHeaders @("X-API-Key: $key") -MaxTime 15
Info "no-key /api/documents/upload -> $dnk (expect 401/403)   with-key -> $dwk (expect 422)"
if ($dnk -ne '401' -and $dnk -ne '403') {
    Die "SECURITY: documents endpoint is OPEN (no-key POST returned $dnk). Hardening did not take - refusing to complete the install."
}
Ok 'documents endpoint is SHUT to unauthenticated callers'

# ============================================================================
if ($Sandbox) {
    Step '8-10 (SANDBOX). Throwaway quick tunnel (no Cloudflare account, nothing registered)'
    $PublicUrl = ''
    if ($SandboxLocalOnly) {
        $PublicUrl = $Local
        Info 'SANDBOX_PUBLIC=0: no quick tunnel this run; the "public" checks run against localhost.'
    }
    $QPid = Join-Path $InstallDir 'quick-tunnel.pid'
    # Cloudflare rate-limits quick tunnels from one IP; back off between attempts instead of
    # retrying instantly (CI run 2: three attempts inside 4 seconds all failed).
    $backoff = @(0, 10, 30, 60)
    for ($attempt = 1; $attempt -le $backoff.Count -and -not $PublicUrl; $attempt++) {
        if ($backoff[$attempt - 1] -gt 0) { Start-Sleep -Seconds $backoff[$attempt - 1] }
        Stop-FromPidFile $QPid @($Cf)
        # A fresh log per attempt: reopening the last one right after a kill can hit a file lock.
        $QLog = Join-Path $InstallDir ("logs\quick-tunnel-{0}.err.log" -f $attempt)
        $QOut = Join-Path $InstallDir ("logs\quick-tunnel-{0}.out.log" -f $attempt)
        $q = Start-Process -FilePath $Cf -ArgumentList ("tunnel --no-autoupdate --url http://127.0.0.1:{0}" -f $Port) -NoNewWindow -PassThru `
            -RedirectStandardOutput $QOut -RedirectStandardError $QLog
        Set-Content -Path $QPid -Value $q.Id -Encoding ASCII
        for ($i = 0; $i -lt 40 -and -not $PublicUrl; $i++) {
            Start-Sleep -Seconds 1
            if (Test-Path $QLog) {
                # Skip api.trycloudflare.com: it appears in cloudflared's own error lines.
                $m = Select-String -Path $QLog -Pattern 'https://(?!api\.)[a-z0-9-]+\.trycloudflare\.com' | Select-Object -First 1
                if ($m) { $PublicUrl = $m.Matches[0].Value }
            }
            if ($q.HasExited) { break }
        }
        if (-not $PublicUrl) {
            $why = ''
            if (Test-Path $QLog) {
                $last = Select-String -Path $QLog -Pattern 'ERR|error|429|Too Many' | Select-Object -Last 1
                if ($last) { $why = ': ' + $last.Line.Trim() }
            }
            Warn ("quick tunnel attempt {0} got no URL{1}" -f $attempt, $why)
        }
    }
    if (-not $PublicUrl) {
        Show-LogTail $QLog
        Stop-FromPidFile $QPid @($Cf)
        Die ('quick tunnel URL not obtained after {0} attempts (Cloudflare rate-limits quick tunnels; the production path is unaffected).' -f $backoff.Count)
    }
    if (-not $SandboxLocalOnly) { Ok "quick tunnel: $PublicUrl" }
} else {
    Step '8. cloudflared tunnel login (one browser click)'
    $Cert = Join-Path $env:USERPROFILE '.cloudflared\cert.pem'
    if (Test-Path $Cert) {
        Ok "already logged in to Cloudflare ($Cert); reusing it"
    } else {
        if ((Invoke-Native $Cf @('tunnel', 'login')) -ne 0) { Die 'cloudflared tunnel login failed.' }
    }
    Step '9. Create named tunnel'
    $null = Invoke-Native $Cf @('tunnel', 'create', $TunnelName)
    $tl = Get-NativeOutput $Cf @('tunnel', 'list', '--output', 'json')
    $TunnelUuid = ''
    try { $TunnelUuid = (($tl | ConvertFrom-Json) | Where-Object { $_.name -eq $TunnelName } | Select-Object -First 1).id } catch { }
    if (-not $TunnelUuid) { Die "could not resolve the tunnel ID for $TunnelName" }
    $Creds = Join-Path $env:USERPROFILE ".cloudflared\$TunnelUuid.json"
    if (-not (Test-Path $Creds)) {
        Die "Tunnel '$TunnelName' already exists in this Cloudflare account, but its credentials file is not on this PC ($Creds).
     Another machine may be running it: do NOT delete it. Rerun with a new name, e.g. set TUNNEL_NAME=stanley-brain-2
     (and if $BrainHostname is already used by another Brain, also pick a new BRAIN_HOSTNAME)."
    }
    Ok "tunnel $TunnelName = $TunnelUuid"
    Step '10. Tunnel config + DNS + background task'
    Write-TunnelConfig $TunnelUuid $Creds
    # Check what route dns did: a hostname that already points elsewhere, or a Cloudflare login
    # (cert.pem) for a different domain, otherwise surfaces minutes later as a vague public failure.
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $rdOut = ((& $Cf tunnel route dns $TunnelName $BrainHostname 2>&1) | ForEach-Object { "$_" }) -join "`n"; $rdCode = $LASTEXITCODE }
    finally { $ErrorActionPreference = $old }
    ($rdOut -split "`n" | Select-Object -Last 3) | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    $hostRe = [regex]::Escape($BrainHostname)
    if ($rdCode -ne 0 -and $rdOut -match 'already exists') {
        Die "$BrainHostname already has a DNS record that points somewhere else.
     If it belongs to an old, unused tunnel, delete that record in Cloudflare (DNS) and rerun.
     If another Brain uses it, rerun with a different BRAIN_HOSTNAME."
    } elseif ($rdOut -match ($hostRe + '\.[A-Za-z]')) {
        Die "Cloudflare created the record inside a different domain (see above): this PC's Cloudflare login
     ($env:USERPROFILE\.cloudflared\cert.pem) belongs to another domain. Move that file aside and rerun to log in to the right one."
    } elseif ($rdCode -ne 0) {
        Warn "cloudflared could not confirm the DNS record for $BrainHostname (above); the public check below will tell."
    }
    # Stop an old tunnel supervisor first, or it keeps running with old settings (IgnoreNew).
    Stop-ScheduledTask -TaskName $TaskTunnel -ErrorAction SilentlyContinue
    Stop-FromPidFile (Join-Path $InstallDir 'memory-tunnel.pid') @($Cf)
    Register-BrainTask $TaskTunnel (Join-Path $InstallDir 'run-tunnel.ps1')
    Start-BrainTask $TaskTunnel (Join-Path $InstallDir 'run-tunnel.ps1')
    $PublicUrl = "https://$BrainHostname"
    Ok "tunnel task '$TaskTunnel' running; public base $PublicUrl"
}

# ============================================================================
Step '11. VERIFY public'
# The public hostname is brand new. If this PC asks for it a moment before Cloudflare serves it,
# Windows (and the router) can cache "no such host" for many minutes and this check would fail
# although the tunnel works (claude.ai resolves it from elsewhere). So first wait until
# Cloudflare's own resolver has the name; if this PC still cannot resolve it, check through
# the address Cloudflare returned.
$Pin = ''
$PinHost = ''
$CfIp = ''
if ($PublicUrl -like 'https://*') {
    $PublicHost = $PublicUrl.Substring(8)
    $PinHost = $PublicHost
    $unreachable = $false
    for ($i = 0; $i -lt 30; $i++) {
        $CfIp = Get-CloudflareA $PublicHost
        if ($null -eq $CfIp) { $CfIp = ''; $unreachable = $true; break }   # 1.1.1.1 unreachable from this network
        if ($CfIp) { break }
        Start-Sleep -Seconds 2
    }
    if ($CfIp) { Info "Cloudflare's resolver has $PublicHost ($CfIp)" }
    elseif ($unreachable) { Info "Cloudflare's resolver (1.1.1.1) is not reachable from here; checking directly" }
    else { Info "Cloudflare's resolver has no record for $PublicHost yet; checking anyway" }
}
if (-not (Wait-Http200 "$PublicUrl/api/health" 180 $PinHost)) {
    Show-LogTail (Join-Path $InstallDir 'logs\memory-tunnel.err.log')
    $hint = ''
    if (-not $Sandbox -and -not $CfIp) {
        $hint = "`n     Cloudflare's DNS has no record for $BrainHostname`: check it exists in the Cloudflare dashboard (DNS) for the right domain.`n     If this PC logged in to Cloudflare for another domain, move $env:USERPROFILE\.cloudflared\cert.pem aside and rerun."
    }
    Die (("public /api/health did not return 200 at {0} ({1}; Cloudflare resolver: {2})" -f $PublicUrl, $script:LastResult, $(if ($CfIp) { $CfIp } else { 'no address' })) + $hint)
}
Ok 'public /api/health -> 200'
if ($Pin) { Info "(this PC's DNS has not picked up $PublicHost yet; checked through Cloudflare's address. claude.ai is unaffected.)" }
$pnk = Get-HttpCode -Url "$PublicUrl/mcp" -Method POST -Headers @($Json, $Accept) -BodyFile $Init -Resolve $Pin
$pwk = Get-HttpCode -Url "$PublicUrl/mcp?api_key=$key" -Method POST -Headers @($Json, $Accept) -BodyFile $Init -SecretUrl -Resolve $Pin
Info "public no-key /mcp -> $pnk (expect 401)   public ?api_key= -> $pwk (expect 200)"
if ($pnk -ne '401') { Die "public no-key check expected 401, got $pnk" }
if ($pwk -ne '200') { Die "public with-key check expected 200, got $pwk" }
Ok 'brain reachable publicly and key-gated'
Write-Utf8NoBom (Join-Path $InstallDir 'public-url.txt') ($PublicUrl + "`n")

# ============================================================================
Step '12. Keep this PC awake'
$doPower = -not $SkipPower
if ($doPower -and -not $AssumeYes) {
    $ans = (Read-Host '  Turn off sleep and hibernate while plugged in, so Brain stays reachable? (Y/n)').Trim().ToLower()
    if ($ans -eq 'n' -or $ans -eq 'no') { $doPower = $false }
}
if (-not $doPower) {
    Info 'sleep settings left alone. Brain is unreachable whenever this PC sleeps.'
} else {
    $p1 = Invoke-Native 'powercfg.exe' @('/change', 'standby-timeout-ac', '0')
    $p2 = Invoke-Native 'powercfg.exe' @('/change', 'hibernate-timeout-ac', '0')
    if ($p1 -eq 0 -and $p2 -eq 0) { Ok 'sleep and hibernate turned off while plugged in' }
    else { Warn 'could not change sleep settings. Set Settings > System > Power > Sleep to Never (plugged in).' }
}

# ============================================================================
Step '13. Connector + plugin + test'
$ConnectorUrl = "$PublicUrl/mcp?api_key=$key"
$ConnectorFile = Join-Path $InstallDir 'connector-url.txt'
# Lock the empty file first, then write: it holds the key.
Write-Utf8NoBom $ConnectorFile ''
Protect-File $ConnectorFile
Write-Utf8NoBom $ConnectorFile ($ConnectorUrl + "`n")
# Clipboard is opt-in: Windows clipboard history (Win+V) and cloud clipboard keep copies.
$copied = $false
if (-not $AssumeYes) {
    $ans = (Read-Host '  Copy the connector URL (it contains your key) to the clipboard now? (y/N)').Trim().ToLower()
    if ($ans -eq 'y' -or $ans -eq 'yes') { try { Set-Clipboard -Value $ConnectorUrl; $copied = $true } catch { } }
}
Write-Host ''
Write-Host 'INSTALL COMPLETE' -ForegroundColor Green
Write-Host ''
Write-Host '  CONNECTOR URL (claude.ai -> Settings -> Connectors -> Add custom connector):'
if ($copied) { Write-Host '    copied to your clipboard - paste it into claude.ai, then copy something else over it' -ForegroundColor Green }
else { Write-Host "    open this file and copy the one line in it: notepad `"$ConnectorFile`"" }
Write-Host "    saved (private to you) at: $ConnectorFile"
Write-Host "    looks like: $PublicUrl/mcp?api_key=<your key>"
Write-Host ''
Write-Host '  CLAUDE CODE PLUGIN (optional; run these in Claude Code separately):'
Write-Host '    /plugin marketplace add StanleyAIbrain/brain'
Write-Host '    /plugin install stanleyai-brain'
Write-Host ''
Write-Host '  FINAL TEST:'
Write-Host '    1. Add the connector above in claude.ai.'
Write-Host '    2. In a chat: "store a memory: my appliance works" -> then ask it to retrieve.'
Write-Host '    3. Confirm the round-trip succeeds.'
Write-Host ''
if ($RunAs -eq 'startup') { Write-Host '  Brain starts at boot, even with nobody logged in.' }
else { Write-Host '  Brain starts when you log in. After a restart, log in once to bring it back.' }
Write-Host "  Your API key lives at: $KeyFile"
# Final re-check: nothing during the install loosened the key or connector file.
Assert-PrivateFile $KeyFile
Assert-PrivateFile $ConnectorFile
Write-Host "  To stop and remove the background tasks (your memories are kept): $InstallDir\uninstall.ps1"
exit 0
