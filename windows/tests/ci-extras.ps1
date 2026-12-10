#Requires -Version 5.1
# ============================================================================
# CI-only extras for windows\install.ps1. Not part of the product: the installer has no
# test switches; this harness dot-sources it (-LibraryOnly) and calls its real functions.
#
#   -Mode winget : before an install, install Python 3.13 with the installer's own winget
#                  function, so the install that follows runs on the winget-installed Python.
#   -Mode tunnel : after an install, run the production named-tunnel plumbing against a dummy
#                  tunnel: config render + cloudflared validate, tunnel task registration,
#                  run-tunnel.ps1 supervisor. It cannot reach Cloudflare; every local piece is
#                  the real code a production install runs.
#
# Run from an admin PowerShell with the same env vars as the install (INSTALL_DIR, PORT, ...).
# ASCII only on purpose: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.
# ============================================================================
param([Parameter(Mandatory = $true)][ValidateSet('winget', 'tunnel')][string]$Mode)

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1') -LibraryOnly

if ($Mode -eq 'winget') {
    Step 'CI. Python 3.13 through the installer''s winget path'
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { Die 'winget is not on this machine; cannot test the winget path.' }
    Install-PythonWithWinget
    $expected = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe'
    if (-not (Test-Python313 $expected)) { Die "winget did not leave a working Python 3.13 x64 at $expected" }
    $found = Find-Python313
    if ($found -ne $expected) { Die "the installer would pick $found, not the winget Python at $expected" }
    Ok "winget installed Python 3.13 and the installer picks it ($found)"
    exit 0
}

# -Mode tunnel: use exactly what the install recorded.
$settingsFile = Join-Path $InstallDir 'brain-settings.json'
if (-not (Test-Path -LiteralPath $settingsFile)) { Die "no install found at $InstallDir (brain-settings.json missing)" }
$s = Get-Content -Raw -Encoding UTF8 -LiteralPath $settingsFile | ConvertFrom-Json
$Cf = $s.Cloudflared
$RunAs = $s.RunAs
$Port = [int]$s.Port
$BrainHostname = $s.BrainHostname
$TaskTunnel = $s.TaskTunnel

Step 'CI. Named-tunnel plumbing against a dummy tunnel'
$fakeId = [guid]::NewGuid().ToString()
$fakeCreds = Join-Path $InstallDir "test-tunnel-$fakeId.json"
Write-Utf8NoBom $fakeCreds ('{"AccountTag":"00000000000000000000000000000000","TunnelSecret":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","TunnelID":"' + $fakeId + '"}')
Write-TunnelConfig $fakeId $fakeCreds
Stop-ScheduledTask -TaskName $TaskTunnel -ErrorAction SilentlyContinue
Stop-FromPidFile (Join-Path $InstallDir 'memory-tunnel.pid') @($Cf)
Register-BrainTask $TaskTunnel (Join-Path $InstallDir 'run-tunnel.ps1')
Start-BrainTask $TaskTunnel (Join-Path $InstallDir 'run-tunnel.ps1')
Ok ("tunnel task '{0}' registered ({1}) and running (dummy tunnel; it will not connect)" -f $TaskTunnel, $script:RegisteredAs)
exit 0
