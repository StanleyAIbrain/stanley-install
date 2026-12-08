# Stanley Brain for Windows

The same Brain as the Mac installer (`../install.sh`, v1.6.0): same pinned packages, same
security hardening, same zero-deletion covenant guard, same tag governance and log
redaction, same 401/200 verify gates. Only the Windows plumbing is different.

## Needs

- Windows 10 or 11, **64-bit Intel/AMD (x64)**. Windows on ARM (Snapdragon / Surface Pro X)
  is not supported yet: one pinned package has no ARM build.
- A PC that stays on and plugged in.
- Python 3.13 (64-bit). If missing, the installer installs it with winget.
- The Microsoft Visual C++ runtime (most PCs already have it). If the AI libraries will
  not load, the installer stops and tells you the one command that installs it.
- A Cloudflare account with your domain active (same as the Mac).

## Install

Open **PowerShell as administrator** (Start menu, type PowerShell, right-click,
Run as administrator), go to this repo folder, then run:

    powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\install.ps1

It asks for your domain, opens the browser once for the Cloudflare login, and at the end
copies your connector URL to the clipboard. Paste it into claude.ai, then
Settings, Connectors, Add custom connector.

**Admin or not matters:**

| How you run it | When Brain starts | After a restart or Windows Update |
|---|---|---|
| Administrator PowerShell (recommended) | At boot, nobody needs to log in | Comes back on its own |
| Normal PowerShell | When you log in | Off until someone logs in |

## What it sets up

- `%USERPROFILE%\stanley-ai\` holds everything: the Python environment, your memories
  (`data\`), the key (`memory-server-api-key.txt`, readable only by your Windows account),
  logs, and `uninstall.ps1`.
- Two Task Scheduler tasks, **StanleyAI Memory Server** and **StanleyAI Memory Tunnel**.
  Each restarts its program within 10 seconds if it ever stops, has no time limit, and
  keeps running on battery.
- Sleep and hibernate turned off while plugged in.
- Rerunning the installer keeps your existing key, so connectors keep working
  (`STANLEY_NEW_KEY=1` rotates it). It refuses to run over a Brain that is running.

## Stop / remove

    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\stanley-ai\uninstall.ps1"

This stops Brain and removes the two tasks. Your memories are never deleted.

## Proof

`.github/workflows/windows-installer.yml` runs on fresh Windows Server 2022 and 2025
machines under Windows PowerShell 5.1 on every change: installs from scratch, checks
local and public 401/200, the documents door, a real store-and-retrieve through a public
tunnel, tag governance, that the key never reaches the logs, the key file's permissions,
crash recovery, the refuse-to-clobber guard, uninstall keeping the data, and reinstall
keeping the same key and memories.

What a cloud test cannot prove, and the dress rehearsal on a real PC must: the Cloudflare
browser login with a real domain, a real reboot, Defender/SmartScreen prompts, a
non-admin account, and a Microsoft-account login.
