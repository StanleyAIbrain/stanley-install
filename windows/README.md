# Stanley Brain for Windows

The same Brain as the Mac installer (`../install.sh`, v1.6.0): same pinned packages, same
security hardening, same zero-deletion covenant guard, same tag governance and log
redaction, same 401/200 verify gates. Only the Windows plumbing is different.

## Needs

- Windows 10 or 11, **64-bit Intel/AMD (x64)**. Windows on ARM (Snapdragon / Surface Pro X)
  is not supported yet: one pinned package has no ARM build.
- A PC that stays on and plugged in, used by one person or a small trusted team.
- **An unmanaged PC.** Company-managed PCs (Group Policy, AppLocker/WDAC, endpoint security
  tools) may block or flag unsigned scripts and tunnels: clear it with that company's IT first.
- Python 3.13 (64-bit). If missing, the installer installs it with winget.
- The Microsoft Visual C++ runtime (most PCs already have it). If the AI libraries will
  not load, the installer stops and tells you the one command that installs it.
- A Cloudflare account with your domain active (same as the Mac).

## Install

Sign in to Windows as the person who will use Brain, open **PowerShell as administrator**
(Start menu, type PowerShell, right-click, Run as administrator), go to this repo folder,
then run:

    powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\install.ps1

It asks for your domain and opens the browser once for the Cloudflare login. At the end it
saves your connector URL to a private file (and copies it to the clipboard only if you say
yes, since Windows clipboard history keeps copies). Paste it into claude.ai: Settings,
Connectors, Add custom connector.

**Admin or not matters:**

| How you run it | When Brain starts | After a restart, Windows Update or power cut |
|---|---|---|
| Administrator PowerShell (recommended) | At boot, nobody needs to log in | Comes back on its own |
| Normal PowerShell | When you log in | Off until someone logs in |

## What it sets up

- `%USERPROFILE%\stanley-ai\` holds everything: the Python environment, your memories
  (`data\`), the key (`memory-server-api-key.txt`, readable only by your Windows account),
  a Cloudflare-signed `cloudflared.exe`, logs, and `uninstall.ps1`.
- Two Task Scheduler tasks, **StanleyAI Memory Server** and **StanleyAI Memory Tunnel**.
  Each one's supervisor restarts its program within 10 seconds if it stops. A watchdog
  trigger every 5 minutes restarts the supervisor itself if it ever dies, and covers a
  "Shut down" with Fast Startup on, which skips the boot trigger. No time limit, normal
  priority, keeps running on battery.
- Sleep and hibernate turned off while plugged in (it asks first).
- Rerunning the installer keeps your existing key, so connectors keep working
  (`STANLEY_NEW_KEY=1` rotates it). It refuses to run over a Brain that is running.
- The key never appears on a command line: the installer's own checks pass it to curl
  through a private, temporary config file.

## Stop / remove

    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\stanley-ai\uninstall.ps1"

This stops Brain and removes the two tasks. Your memories are never deleted. If Brain was
installed from an administrator PowerShell, run this from one too.

## Proof

`.github/workflows/windows-installer.yml` runs on every change to the Windows installer, on
fresh Windows Server 2022 and 2025 machines under Windows PowerShell 5.1. One leg installs
into the user profile and makes the installer install Python with winget; the other installs
outside the profile, where the folder gets locked down. It checks: local and public 401/200;
the documents door; a real store-and-retrieve through a public tunnel; tag governance; the
model cached inside the install folder; the key absent from logs; the key and connector
files' permissions; boot trigger, watchdog, priority and localhost-only binding; the
named-tunnel plumbing (config, validation, task, supervisor) against a dummy tunnel; crash
recovery; supervisor death recovered by the watchdog; refuse-to-clobber; uninstall keeping
the data; and reinstall keeping the same key and memories.

What a cloud test cannot prove, and the dress rehearsal on a real PC must:

- the Cloudflare browser login and DNS with a real domain (the named tunnel actually connecting);
- a real restart, and a "Shut down" then power-on with Fast Startup, with Brain back before
  anyone logs in;
- a Microsoft-account login with the start-at-boot task;
- Defender/SmartScreen prompts on a downloaded zip;
- a non-admin install, and a PC without the Visual C++ runtime.
