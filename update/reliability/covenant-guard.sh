#!/bin/bash
# covenant-guard.sh — Handoff 4: zero-deletion covenant pre-flight (refuse-to-boot).
#
# Called by the brain launcher AFTER exporting env, BEFORE exec'ing the server.
# Asserts every covenant flag equals its safe value. On drift: DOES NOT start
# the server — prints a loud error, fires a Telegram alert (1h dedupe, since
# launchd KeepAlive retries a failing job every ~10s), exits 78 (EX_CONFIG).
#
# The guard NEVER fixes flags itself. Refuse and alert only — a human decides.
# Flag list verified at code level in Handoff 3 (July 3 2026):
#   MCP_FORGETTING_ENABLED=false    (upstream default TRUE — deletion gate, consolidator.py:337)
#   MCP_COMPRESSION_ENABLED=false   (upstream default TRUE — compression phase gate)
#   MCP_ASSOCIATIONS_ENABLED=false  (assoc-ON is RED: ~870 assoc-memories/run compound)
#   MCP_CONSOLIDATION_ENABLED=true  (scoring heartbeat must stay on)
#
# Usage in launcher:   source covenant-guard.sh   (or)   ./covenant-guard.sh || exit $?
# Instance name for the alert text comes from $COVENANT_INSTANCE (default "brain").

VAULT="${COVENANT_VAULT:-$HOME/stanley-ai/.vault/.env}"
STATE_DIR="${COVENANT_STATE_DIR:-$HOME/.stanley-covenant-guard}"
INSTANCE="${COVENANT_INSTANCE:-brain}"
mkdir -p "$STATE_DIR"

# flag:required-value (lowercase compare)
COVENANT="MCP_FORGETTING_ENABLED:false MCP_COMPRESSION_ENABLED:false MCP_ASSOCIATIONS_ENABLED:false MCP_CONSOLIDATION_ENABLED:true"

_drift=""
for pair in $COVENANT; do
    flag="${pair%%:*}"; want="${pair##*:}"
    have="$(printf '%s' "${!flag}" | tr '[:upper:]' '[:lower:]')"
    if [ "$have" != "$want" ]; then
        _drift="${_drift}${flag}=${have:-UNSET} (required: ${want}); "
    fi
done

if [ -z "$_drift" ]; then
    exit 0
fi

MSG="BRAIN REFUSED TO BOOT [$INSTANCE] — covenant flag drift: ${_drift}Server NOT started. Fix the launcher env and restart. (covenant-guard.sh)"
echo "==================================================================" >&2
echo "COVENANT GUARD: REFUSING TO START THE MEMORY SERVER" >&2
echo "$MSG" >&2
echo "==================================================================" >&2

# Telegram alert, deduped: same drift signature alerts at most once per hour
SIG=$(printf '%s' "$_drift" | /usr/bin/shasum | cut -c1-12)
STAMP_FILE="$STATE_DIR/alert_${INSTANCE}_${SIG}"
NOW=$(date +%s)
LAST=$(cat "$STAMP_FILE" 2>/dev/null || echo 0)
if [ $((NOW - LAST)) -ge 3600 ]; then
    TOKEN=$(grep '^TELEGRAM_BOT_TOKEN=' "$VAULT" 2>/dev/null | cut -d= -f2- | tr -d '"')
    CHAT=$(grep '^TELEGRAM_JASON_CHAT_ID=' "$VAULT" 2>/dev/null | cut -d= -f2- | tr -d '"')
    if [ -n "$TOKEN" ] && [ -n "$CHAT" ]; then
        # token via -K config fd — never on argv/in ps output (same pattern as brain-watchdog)
        curl -sS -m 10 -o /dev/null \
            -K <(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TOKEN") \
            --data-urlencode "chat_id=${CHAT}" --data-urlencode "text=${MSG}" 2>/dev/null
        echo "$NOW" > "$STAMP_FILE"
    fi
fi
echo "$(date '+%F %T') REFUSED [$INSTANCE]: $_drift" >> "$STATE_DIR/refusals.log"
exit 78
