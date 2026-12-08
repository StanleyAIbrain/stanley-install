#!/usr/bin/env python3
"""covenant_guard.py - zero-deletion covenant pre-flight (refuse-to-boot), Windows port.

Python port of update/reliability/covenant-guard.sh so the same guard runs on any OS.
Called by run-brain.ps1 AFTER the launcher exports its env, BEFORE the server starts.
Asserts every covenant flag equals its safe value. On drift it does NOT start the
server: prints a loud error, fires a Telegram alert (1h dedupe) if credentials exist,
logs the refusal, and exits 78 (EX_CONFIG).

The guard NEVER fixes flags itself. Refuse and alert only - a human decides.
Flags (verified at code level in Handoff 3, July 3 2026):
  MCP_FORGETTING_ENABLED=false    (upstream default TRUE - deletion gate)
  MCP_COMPRESSION_ENABLED=false   (upstream default TRUE - compression phase gate)
  MCP_ASSOCIATIONS_ENABLED=false  (associations ON compounds ~870 memories/run)
  MCP_CONSOLIDATION_ENABLED=true  (scoring heartbeat must stay on)
"""
import hashlib
import os
import sys
import time
import urllib.parse
import urllib.request

COVENANT = (
    ("MCP_FORGETTING_ENABLED", "false"),
    ("MCP_COMPRESSION_ENABLED", "false"),
    ("MCP_ASSOCIATIONS_ENABLED", "false"),
    ("MCP_CONSOLIDATION_ENABLED", "true"),
)

HOME = os.path.expanduser("~")
VAULT = os.environ.get("COVENANT_VAULT") or os.path.join(HOME, "stanley-ai", ".vault", ".env")
STATE_DIR = os.environ.get("COVENANT_STATE_DIR") or os.path.join(HOME, ".stanley-covenant-guard")
INSTANCE = os.environ.get("COVENANT_INSTANCE") or "brain"


def drift():
    out = []
    for flag, want in COVENANT:
        have = (os.environ.get(flag) or "").strip().lower()
        if have != want:
            out.append("%s=%s (required: %s)" % (flag, have or "UNSET", want))
    return out


def read_vault(name):
    try:
        with open(VAULT, encoding="utf-8") as f:
            for line in f:
                if line.startswith(name + "="):
                    return line.split("=", 1)[1].strip().strip('"')
    except OSError:
        pass
    return ""


def alert(msg, signature):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        stamp = os.path.join(STATE_DIR, "alert_%s_%s" % (INSTANCE.replace(":", "_"), signature))
        now = int(time.time())
        try:
            with open(stamp, encoding="utf-8") as f:
                last = int(f.read().strip() or 0)
        except (OSError, ValueError):
            last = 0
        if now - last < 3600:
            return
        token, chat = read_vault("TELEGRAM_BOT_TOKEN"), read_vault("TELEGRAM_CHAT_ID")
        if not (token and chat):
            return
        data = urllib.parse.urlencode({"chat_id": chat, "text": msg}).encode()
        urllib.request.urlopen("https://api.telegram.org/bot%s/sendMessage" % token, data=data, timeout=10)
        with open(stamp, "w", encoding="utf-8") as f:
            f.write(str(now))
    except Exception:
        pass  # alerting is best-effort; the refusal itself never depends on it


def main():
    d = drift()
    if not d:
        return 0
    text = "; ".join(d) + "; "
    msg = ("BRAIN REFUSED TO BOOT [%s] - covenant flag drift: %sServer NOT started. "
           "Fix the launcher env and restart. (covenant_guard.py)" % (INSTANCE, text))
    bar = "=" * 66
    sys.stderr.write("%s\nCOVENANT GUARD: REFUSING TO START THE MEMORY SERVER\n%s\n%s\n" % (bar, msg, bar))
    alert(msg, hashlib.sha1(text.encode()).hexdigest()[:12])
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(os.path.join(STATE_DIR, "refusals.log"), "a", encoding="utf-8") as f:
            f.write("%s REFUSED [%s]: %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), INSTANCE, text))
    except OSError:
        pass
    return 78


if __name__ == "__main__":
    sys.exit(main())
