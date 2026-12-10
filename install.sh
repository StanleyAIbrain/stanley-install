#!/bin/bash
# ============================================================================
# stanley-install — the Stanley appliance installer
# Packages Jason's proven, key-gated brain (mcp-memory-service + Cloudflare
# Tunnel + launchd) into a one-run installer.
#
# Same script runs for PRODUCTION and SANDBOX. Defaults are production values;
# sandbox passes overrides via env vars.
#
# OVERRIDES (env vars; all optional):
#   INSTALL_DIR            default: $HOME/stanley-ai
#   PORT                  default: 8765
#   BASE_DOMAIN           prompted if unset (production); ignored in sandbox
#   BRAIN_HOSTNAME        default: brain.$BASE_DOMAIN
#   TUNNEL_NAME           default: stanley-brain
#   LAUNCHD_LABEL_BRAIN   default: com.stanleyai.memory-server
#   LAUNCHD_LABEL_TUNNEL  default: com.stanleyai.memory-tunnel
#   SANDBOX               default: 0   (1 = quick tunnel, no login/DNS, no prompts)
#   ASSUME_YES            default: 0   (1 = non-interactive)
#   STANLEY_PYTHON        path to a Python 3.13 (with SQLite extension support) to use
#   STANLEY_NEW_KEY       default: 0   (1 = mint a new API key even if one exists)
#   SANDBOX_PUBLIC        default: 1   (sandbox only: 0 = no quick tunnel; public checks hit localhost.
#                         Cloudflare rate-limits quick tunnels, so CI uses it for its rerun pass.)
#
# Usage:
#   ./install.sh                         # production, interactive
#   SANDBOX=1 INSTALL_DIR=... PORT=8767 TUNNEL_NAME=... ./install.sh
# ============================================================================
set -euo pipefail

# ---- locate the package (templates live next to this script) ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TPL="$SCRIPT_DIR/templates"

# ---- config (defaults = production) ----
INSTALL_DIR="${INSTALL_DIR:-$HOME/stanley-ai}"
PORT="${PORT:-8765}"
TUNNEL_NAME="${TUNNEL_NAME:-stanley-brain}"
LAUNCHD_LABEL_BRAIN="${LAUNCHD_LABEL_BRAIN:-com.stanleyai.memory-server}"
LAUNCHD_LABEL_TUNNEL="${LAUNCHD_LABEL_TUNNEL:-com.stanleyai.memory-tunnel}"
SANDBOX="${SANDBOX:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
USER_HOME="$HOME"
LA_DIR="$HOME/Library/LaunchAgents"

c_grn(){ printf '\033[32m%s\033[0m\n' "$*"; }
c_red(){ printf '\033[31m%s\033[0m\n' "$*"; }
c_blu(){ printf '\033[34m%s\033[0m\n' "$*"; }
die(){ c_red "✗ $*"; exit 1; }
step(){ printf '\n\033[1m▶ %s\033[0m\n' "$*"; }

MCP_INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"stanley-install","version":"1.0"}}}'
ACCEPT='Accept: application/json, text/event-stream'

# Render a template to a destination, substituting all placeholders.
render(){
  local src="$1" dst="$2"
  sed \
    -e "s|{{USER_HOME}}|$USER_HOME|g" \
    -e "s|{{INSTALL_DIR}}|$INSTALL_DIR|g" \
    -e "s|{{PORT}}|$PORT|g" \
    -e "s|{{BASE_DOMAIN}}|${BASE_DOMAIN:-}|g" \
    -e "s|{{BRAIN_HOSTNAME}}|${BRAIN_HOSTNAME:-}|g" \
    -e "s|{{TUNNEL_NAME}}|$TUNNEL_NAME|g" \
    -e "s|{{TUNNEL_UUID}}|${TUNNEL_UUID:-}|g" \
    -e "s|{{TUNNEL_CREDS_FILE}}|${TUNNEL_CREDS_FILE:-}|g" \
    -e "s|{{LAUNCHD_LABEL_BRAIN}}|$LAUNCHD_LABEL_BRAIN|g" \
    -e "s|{{LAUNCHD_LABEL_TUNNEL}}|$LAUNCHD_LABEL_TUNNEL|g" \
    -e "s|{{API_KEY}}|${API_KEY:-}|g" \
    "$src" > "$dst"
}

# ============================================================================
step "1. Preflight"
[ "$(uname)" = "Darwin" ] || die "macOS only."
# The pinned torch has no Intel-Mac build and the launchers use Homebrew's Apple Silicon paths.
# (uname -m also says x86_64 in a Terminal running under Rosetta.)
[ "$(uname -m)" = "arm64" ] || die "Apple Silicon Mac required (this shell reports $(uname -m)). On an M-series Mac, open Terminal without Rosetta and rerun."
command -v brew >/dev/null || die "Homebrew required: https://brew.sh"
# Brain needs Python 3.13 that can load SQLite extensions (sqlite-vec). Homebrew's python@3.13
# can; the python.org installer's build and some others cannot, and Brain would then crash at
# startup with only a health timeout to show for it (CI, Dec 10 2026). Test, don't assume.
py_ok() {
  [ -n "${1:-}" ] && [ -x "$1" ] && "$1" -c 'import sys,sqlite3
assert sys.version_info[:2] == (3, 13)
c = sqlite3.connect(":memory:"); c.enable_load_extension(True)' >/dev/null 2>&1
}
BREW_PY="$(brew --prefix)/opt/python@3.13/bin/python3.13"
if [ -n "${STANLEY_PYTHON:-}" ] && ! py_ok "$STANLEY_PYTHON"; then
  die "STANLEY_PYTHON=$STANLEY_PYTHON is not a Python 3.13 that can load SQLite extensions."
fi
PY=""
for cand in "${STANLEY_PYTHON:-}" "$BREW_PY" "$(command -v python3.13 || true)" "$(command -v python3 || true)"; do
  if py_ok "$cand"; then PY="$cand"; break; fi
done
if [ -z "$PY" ]; then
  c_blu "  no Python 3.13 with SQLite extension support found; installing python@3.13 via brew…"
  brew install python@3.13 || die "python@3.13 install failed."
  py_ok "$BREW_PY" && PY="$BREW_PY"
fi
[ -n "$PY" ] || die "Python 3.13 with SQLite extension support required (brew install python@3.13), or point STANLEY_PYTHON at one."
c_grn "  ✓ macOS, Homebrew, Python 3.13 with SQLite extensions ($PY)"
command -v claude >/dev/null && c_grn "  ✓ Claude Code present" || c_red "  ! Claude Code not found (needed later for the plugin step)"
if command -v cloudflared >/dev/null; then
  c_grn "  ✓ cloudflared $(cloudflared --version 2>/dev/null | awk '{print $3}')"
else
  c_blu "  installing cloudflared via brew…"; brew install cloudflared || die "cloudflared install failed."
fi

# SAFETY GUARD: never clobber an already-loaded brain (protects Jason's live brain
# from an accidental default-value run).
# Ask launchd for this one label: piping the whole list into grep -q under pipefail can report
# "not loaded" when grep exits early and launchctl dies of SIGPIPE (long lists, e.g. a busy Mac).
if launchctl list "$LAUNCHD_LABEL_BRAIN" >/dev/null 2>&1; then
  die "launchd label '$LAUNCHD_LABEL_BRAIN' is already loaded. Refusing to clobber a running brain.
     To repair or update THIS install, stop it first, then rerun (key and memories are kept):
       launchctl unload \"$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist\"
     For a separate test install, pass distinct LAUNCHD_LABEL_BRAIN / INSTALL_DIR / PORT."
fi

# ============================================================================
step "2. Domain → brain hostname"
if [ "$SANDBOX" = "1" ]; then
  BRAIN_HOSTNAME="${BRAIN_HOSTNAME:-sandbox.local}"   # placeholder; quick tunnel sets the real public URL
  c_blu "  SANDBOX mode: skipping domain prompt; public URL comes from a throwaway quick tunnel."
else
  if [ -z "${BASE_DOMAIN:-}" ]; then
    [ "$ASSUME_YES" = "1" ] && die "BASE_DOMAIN required in non-interactive mode."
    read -r -p "  Enter your base domain (e.g. jordandomain.com): " BASE_DOMAIN
  fi
  [ -n "${BASE_DOMAIN:-}" ] || die "No base domain."
  BRAIN_HOSTNAME="${BRAIN_HOSTNAME:-brain.$BASE_DOMAIN}"
  # It lands in a YAML config, a sed substitution and a DNS record: letters, digits, dots, dashes only.
  printf '%s' "$BRAIN_HOSTNAME" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$' \
    || die "'$BRAIN_HOSTNAME' is not a valid hostname (letters, digits, dots and dashes only; e.g. brain.yourcompany.com)."
  c_grn "  ✓ brain hostname: $BRAIN_HOSTNAME"
fi

# ============================================================================
step "3. Install dir + Python venv + pinned deps"
mkdir -p "$INSTALL_DIR/logs" "$INSTALL_DIR/data/backups"
# A venv left by an earlier run on an unsuitable Python would keep failing: set it aside.
if [ -d "$INSTALL_DIR/memory-venv" ] && ! py_ok "$INSTALL_DIR/memory-venv/bin/python"; then
  mv "$INSTALL_DIR/memory-venv" "$INSTALL_DIR/memory-venv.unusable-$(date +%Y%m%d%H%M%S)"
  c_blu "  existing venv was built on an unsuitable Python; set aside, rebuilding"
fi
if [ ! -d "$INSTALL_DIR/memory-venv" ]; then
  "$PY" -m venv "$INSTALL_DIR/memory-venv"
fi
# shellcheck disable=SC1091
source "$INSTALL_DIR/memory-venv/bin/activate"
c_blu "  pip install -r requirements.txt (pinned, ~85 pkgs; first run downloads torch — slow)…"
pip install --quiet --upgrade pip >/dev/null 2>&1 || true
pip install --quiet -r "$SCRIPT_DIR/requirements.txt"
MV="$(memory --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo '?')"
c_grn "  ✓ mcp-memory-service $MV installed in $INSTALL_DIR/memory-venv"

# ----------------------------------------------------------------------------
step "3b. Apply security hardening (app-layer, portable — no edge dependency)"
# FIX1 (mandatory): gate the documents router behind the API key like every other
# route. FIX3: header-only key auth on /api/* (query-param kept for /mcp). FIX4:
# disable the public OpenAPI schema/docs. Idempotent; the tool writes nothing and
# exits non-zero if the mandatory anchor is missing (version drift) — we die then.
python "$SCRIPT_DIR/update/tools/apply_security_hardening.py" \
  || die "security hardening patch failed (FIX1 mandatory). Install aborted; nothing was launched."
c_grn "  ✓ security hardening applied to the installed package"

# ============================================================================
step "4. API key"
KEY_FILE="$INSTALL_DIR/memory-server-api-key.txt"
API_KEY=""
# A rerun (repair/update) keeps the existing key, so connectors already in claude.ai keep
# working. STANLEY_NEW_KEY=1 rotates it.
if [ -f "$KEY_FILE" ] && [ "${STANLEY_NEW_KEY:-0}" != "1" ]; then
  API_KEY="$(tr -d '[:space:]' < "$KEY_FILE")"
  printf '%s' "$API_KEY" | grep -Eq '^[0-9a-f]{64}$' || API_KEY=""
fi
if [ -n "$API_KEY" ]; then
  chmod 600 "$KEY_FILE"
  c_grn "  ✓ reusing the existing key in $KEY_FILE (connectors keep working; STANLEY_NEW_KEY=1 to rotate)"
else
  API_KEY="$(openssl rand -hex 32)"
  # umask 077: the file is created private, never readable by others even for an instant.
  ( umask 077; printf '%s\n' "$API_KEY" > "$KEY_FILE" )
  chmod 600 "$KEY_FILE"
  c_grn "  ✓ new key written to $KEY_FILE (chmod 600)"
fi

# ============================================================================
step "4b. Install reliability layer (covenant guard + shims)"
mkdir -p "$INSTALL_DIR/reliability"
cp -R "$SCRIPT_DIR/update/reliability/covenant-guard.sh" "$INSTALL_DIR/reliability/covenant-guard.sh"
# Copy folder contents ("src/." into "dst/"): plain "cp -R src dst" nests a second copy inside an
# existing dst on a rerun and leaves the old shim in place.
for shim in log-redact tag-governance; do
  mkdir -p "$INSTALL_DIR/reliability/$shim"
  cp -R "$SCRIPT_DIR/update/reliability/$shim/." "$INSTALL_DIR/reliability/$shim/"
done
chmod +x "$INSTALL_DIR/reliability/covenant-guard.sh"
c_grn "  ✓ reliability layer staged (guard + log-redact + tag-governance)"

# ============================================================================
step "5. Render brain launch script + launchd plist, then load"
render "$TPL/memory-server.sh.tmpl"  "$INSTALL_DIR/memory-server.sh";  chmod +x "$INSTALL_DIR/memory-server.sh"
render "$TPL/com.stanleyai.memory-server.plist.tmpl" "$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist"
# validate the plist parses before loading
plutil -lint "$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist" >/dev/null || die "brain plist failed plutil lint"
launchctl unload "$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist" 2>/dev/null || true
launchctl load -w "$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist"
# Some Macs never fire RunAtLoad (seen in the field); kickstart is a no-op when
# the job already started and starts it when launchd didn't. Belt and braces.
launchctl kickstart "gui/$(id -u)/$LAUNCHD_LABEL_BRAIN" 2>/dev/null \
  || launchctl start "$LAUNCHD_LABEL_BRAIN" 2>/dev/null || true
c_grn "  ✓ brain launched via launchd ($LAUNCHD_LABEL_BRAIN)"
# From here on ANY failure (a check, a set -e exit, Ctrl-C at the Cloudflare login) stops Brain
# before exiting: otherwise launchd KeepAlive keeps a half-installed Brain running (or
# crash-looping) and the clobber guard blocks every rerun.
stop_quick_tunnel() {
  if [ -f "$INSTALL_DIR/quick-tunnel.pid" ]; then
    kill "$(cat "$INSTALL_DIR/quick-tunnel.pid")" 2>/dev/null || true
    rm -f "$INSTALL_DIR/quick-tunnel.pid"
  fi
}
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    launchctl unload "$LA_DIR/$LAUNCHD_LABEL_BRAIN.plist" 2>/dev/null || true
    if [ "$SANDBOX" = "1" ]; then stop_quick_tunnel; fi
    c_red "  Brain was stopped so you can rerun ./install.sh once this is fixed (key and memories are kept)."
  fi
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP
fail_after_launch() { die "$1"; }

# ============================================================================
step "6. VERIFY brain locally (fresh empty DB)"
# First boot loads torch and downloads the embedding model: allow up to 5 minutes, and if
# Brain never answers, show why instead of exiting on a bare curl error.
PIN=""          # host:443:ip, set only if this Mac's DNS cannot resolve the new public hostname yet
LAST_RESULT="" # last outcome of wait_200, shown when a check fails
CF_IP=""       # last address Cloudflare's resolver (1.1.1.1) gave for the public hostname
cf_ip() {  # A record from 1.1.1.1; non-zero exit when 1.1.1.1 cannot be reached
  local out rc=0
  command -v dig >/dev/null 2>&1 || return 127
  out="$(dig +short +time=3 +tries=1 "$1" A @1.1.1.1 2>/dev/null)" || rc=$?
  printf '%s\n' "$out" | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1 || true
  return $rc
}
wait_200() {  # url seconds [hostname to look up at 1.1.1.1 when this Mac cannot resolve it]
  local end=$(( $(date +%s) + $2 )) code rc ip
  LAST_RESULT="no answer"
  while [ "$(date +%s)" -lt "$end" ]; do
    rc=0; code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1")" || rc=$?
    if [ "$rc" = "6" ] && [ -n "${3:-}" ]; then   # 6 = could not resolve host
      # Ask Cloudflare again every time: the record may have appeared after this Mac cached a miss.
      ip="$(cf_ip "$3" || true)"
      if [ -n "$ip" ]; then
        CF_IP="$ip"
        rc=0; code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$3:443:$ip" "$1")" || rc=$?
        [ "$code" = "200" ] && PIN="$3:443:$ip"
      fi
    fi
    LAST_RESULT="HTTP $code, curl exit $rc"
    [ "$code" = "200" ] && return 0
    sleep 2
  done
  return 1
}
if ! wait_200 "http://127.0.0.1:$PORT/api/health" 300; then
  for f in "$INSTALL_DIR/logs/memory-server.log" "$INSTALL_DIR/logs/memory-server.err"; do
    [ -s "$f" ] && { echo "  --- last lines of $f ---"; tail -25 "$f" | sed 's/^/  /'; }
  done
  fail_after_launch "brain did not answer /api/health within 5 minutes ($LAST_RESULT; log above)."
fi
c_grn "  ✓ /api/health → 200"
NK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST "http://127.0.0.1:$PORT/mcp" -H 'Content-Type: application/json' -H "$ACCEPT" -d "$MCP_INIT" || true)"
WK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST "http://127.0.0.1:$PORT/mcp" -H 'Content-Type: application/json' -H "Authorization: Bearer $API_KEY" -H "$ACCEPT" -d "$MCP_INIT" || true)"
echo "  no-key /mcp → $NK (expect 401)   with-key /mcp → $WK (expect 200)"
[ "$NK" = "401" ] || fail_after_launch "local no-key check expected 401, got $NK"
[ "$WK" = "200" ] || fail_after_launch "local with-key check expected 200, got $WK"
c_grn "  ✓ brain is key-gated locally"

# FIX5 — self-verify the documents door is SHUT (the durable guarantee). A no-key
# request must NOT reach the app: 401/403 = blocked. 2xx/422 = the request hit the
# handler = the door is OPEN. The installer REFUSES to complete while it is open.
DOC_NK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST "http://127.0.0.1:$PORT/api/documents/upload" || true)"
DOC_WK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST "http://127.0.0.1:$PORT/api/documents/upload" -H "X-API-Key: $API_KEY" || true)"
echo "  no-key /api/documents/upload → $DOC_NK (expect 401/403)   with-key → $DOC_WK (expect 422: auth ok, file missing)"
case "$DOC_NK" in
  401|403) c_grn "  ✓ documents endpoint is SHUT to unauthenticated callers" ;;
  *) fail_after_launch "SECURITY: documents endpoint is OPEN (no-key POST returned $DOC_NK, expected 401/403). Hardening did not take — refusing to complete the install." ;;
esac

# ============================================================================
if [ "$SANDBOX" = "1" ]; then
  step "7-9 (SANDBOX). Render named-tunnel artifacts (validate only) + start quick tunnel"
  # Render production tunnel artifacts so the templates are proven to substitute,
  # WITHOUT creating real named tunnels / DNS (avoids live + cloud collision).
  TUNNEL_UUID="SANDBOX-UUID" TUNNEL_CREDS_FILE="$INSTALL_DIR/SANDBOX-creds.json" \
    render "$TPL/config-memory.yml.tmpl" "$INSTALL_DIR/config-memory.yml"
  render "$TPL/memory-tunnel.sh.tmpl" "$INSTALL_DIR/memory-tunnel.sh"; chmod +x "$INSTALL_DIR/memory-tunnel.sh"
  render "$TPL/com.stanleyai.memory-tunnel.plist.tmpl" "$INSTALL_DIR/$LAUNCHD_LABEL_TUNNEL.plist.rendered"
  plutil -lint "$INSTALL_DIR/$LAUNCHD_LABEL_TUNNEL.plist.rendered" >/dev/null || fail_after_launch "tunnel plist failed lint"
  c_grn "  ✓ named-tunnel config + runner + plist rendered & validated (not loaded in sandbox)"

  if [ "${SANDBOX_PUBLIC:-1}" = "0" ]; then
    PUBLIC_URL="http://127.0.0.1:$PORT"
    c_blu "  SANDBOX_PUBLIC=0: no quick tunnel this run; the public checks run against localhost."
  else
    c_blu "  starting throwaway quick tunnel (cloudflared --url)…"
    # quick tunnels have no uptime guarantee and the provisioning API can return a
    # transient error ("Unknown output format") — retry the whole launch a few times.
    PUBLIC_URL=""
    for attempt in 1 2 3; do
      : > "$INSTALL_DIR/quick-tunnel.log"
      nohup cloudflared tunnel --url "http://127.0.0.1:$PORT" > "$INSTALL_DIR/quick-tunnel.log" 2>&1 &
      QTPID=$!; echo "$QTPID" > "$INSTALL_DIR/quick-tunnel.pid"; disown
      # wait up to 40s; bail early only if the process actually died (don't kill a live handshake)
      for _ in $(seq 1 40); do
        # Skip api.trycloudflare.com: it appears in cloudflared's own error lines (e.g. HTTP 429).
        PUBLIC_URL="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$INSTALL_DIR/quick-tunnel.log" | grep -v '^https://api\.' | head -1 || true)"
        [ -n "$PUBLIC_URL" ] && break
        kill -0 "$QTPID" 2>/dev/null || break
        sleep 1
      done
      [ -n "$PUBLIC_URL" ] && break
      c_red "  quick tunnel attempt $attempt got no URL (cloudflare quick-tunnel provisioning can be rate-limited); retrying…"
      kill "$QTPID" 2>/dev/null || true
    done
    [ -n "$PUBLIC_URL" ] || fail_after_launch "quick tunnel URL not obtained after 3 attempts (cloudflare quick-tunnel rate limit; named-tunnel production path is unaffected)"
    c_grn "  ✓ quick tunnel: $PUBLIC_URL"
  fi
else
  step "7. cloudflared tunnel login (one manual browser click)"
  # A rerun on a Mac that already logged in: "tunnel login" refuses to overwrite cert.pem and
  # exits non-zero, which ended the install. Reuse the existing login instead.
  if [ -f "$HOME/.cloudflared/cert.pem" ]; then
    c_grn "  ✓ already logged in to Cloudflare ($HOME/.cloudflared/cert.pem); reusing it"
  else
    cloudflared tunnel login || fail_after_launch "Cloudflare login did not complete."
  fi
  step "8. Create named tunnel"
  cloudflared tunnel create "$TUNNEL_NAME" || true
  # No early "exit" in awk: under pipefail a SIGPIPE to cloudflared would fail the assignment.
  TUNNEL_UUID="$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL_NAME" '$2==n && !f {print $1; f=1}' || true)"
  [ -n "$TUNNEL_UUID" ] || fail_after_launch "could not resolve tunnel UUID for $TUNNEL_NAME"
  TUNNEL_CREDS_FILE="$HOME/.cloudflared/$TUNNEL_UUID.json"
  [ -f "$TUNNEL_CREDS_FILE" ] || fail_after_launch "Tunnel '$TUNNEL_NAME' already exists in this Cloudflare account, but its credentials file is not on this Mac ($TUNNEL_CREDS_FILE).
     Another machine may be running it: do NOT delete it. Rerun with a new name, e.g. TUNNEL_NAME=stanley-brain-2 ./install.sh
     (and if $BRAIN_HOSTNAME is already used by another Brain, also pick a new BRAIN_HOSTNAME)."
  c_grn "  ✓ tunnel $TUNNEL_NAME = $TUNNEL_UUID"
  step "9. Render tunnel config + runner + plist; route DNS; load"
  render "$TPL/config-memory.yml.tmpl" "$INSTALL_DIR/config-memory.yml"
  render "$TPL/memory-tunnel.sh.tmpl" "$INSTALL_DIR/memory-tunnel.sh"; chmod +x "$INSTALL_DIR/memory-tunnel.sh"
  render "$TPL/com.stanleyai.memory-tunnel.plist.tmpl" "$LA_DIR/$LAUNCHD_LABEL_TUNNEL.plist"
  plutil -lint "$LA_DIR/$LAUNCHD_LABEL_TUNNEL.plist" >/dev/null || fail_after_launch "tunnel plist failed lint"
  # Check what route dns did instead of ignoring it: a hostname that already points elsewhere, or a
  # login (cert.pem) for a different domain, otherwise surfaces minutes later as a vague public failure.
  RD_RC=0; RD_OUT="$(cloudflared tunnel route dns "$TUNNEL_NAME" "$BRAIN_HOSTNAME" 2>&1)" || RD_RC=$?
  printf '%s\n' "$RD_OUT" | tail -3 | sed 's/^/  /'
  RD_HOST_RE="$(printf '%s' "$BRAIN_HOSTNAME" | sed 's/\./\\./g')"
  if [ "$RD_RC" != "0" ] && printf '%s' "$RD_OUT" | grep -qi 'already exists'; then
    fail_after_launch "$BRAIN_HOSTNAME already has a DNS record that points somewhere else.
     If it belongs to an old, unused tunnel, delete that record in Cloudflare (DNS) and rerun.
     If another Brain uses it, rerun with a different BRAIN_HOSTNAME."
  elif printf '%s' "$RD_OUT" | grep -Eq "$RD_HOST_RE\.[A-Za-z]"; then
    fail_after_launch "Cloudflare created the record inside a different domain (see above): this Mac's Cloudflare login
     ($HOME/.cloudflared/cert.pem) belongs to another domain. Move that file aside and rerun to log in to the right one."
  elif [ "$RD_RC" != "0" ]; then
    c_red "  ! cloudflared could not confirm the DNS record for $BRAIN_HOSTNAME (above); the public check below will tell."
  fi
  launchctl unload "$LA_DIR/$LAUNCHD_LABEL_TUNNEL.plist" 2>/dev/null || true
  launchctl load -w "$LA_DIR/$LAUNCHD_LABEL_TUNNEL.plist"
  PUBLIC_URL="https://$BRAIN_HOSTNAME"
  c_grn "  ✓ tunnel running; public base $PUBLIC_URL"
fi

# ============================================================================
step "10. VERIFY public"
# The public hostname is brand new. If this Mac asks for it a moment before Cloudflare serves it,
# macOS and the router can cache "no such host" for up to 30 minutes, and this check would fail
# although the tunnel works (claude.ai resolves it from elsewhere). So: first wait until
# Cloudflare's own resolver (1.1.1.1) has the name; if this Mac still cannot resolve it, check
# through the address Cloudflare returned.
PUBLIC_HOST="${PUBLIC_URL#https://}"
PIN_HOST=""
if [ "$PUBLIC_HOST" != "$PUBLIC_URL" ]; then
  PIN_HOST="$PUBLIC_HOST"
  rc=0
  for _ in $(seq 1 30); do
    rc=0; CF_IP="$(cf_ip "$PUBLIC_HOST")" || rc=$?
    [ -n "$CF_IP" ] && break
    [ "$rc" != "0" ] && break   # no dig, or 1.1.1.1 unreachable from this network: skip the wait
    sleep 2
  done
  if [ -n "$CF_IP" ]; then c_blu "  Cloudflare's resolver has $PUBLIC_HOST ($CF_IP)"
  elif [ "$rc" != "0" ]; then c_blu "  Cloudflare's resolver (1.1.1.1) is not reachable from here; checking directly"
  else c_blu "  Cloudflare's resolver has no record for $PUBLIC_HOST yet; checking anyway"
  fi
fi
if ! wait_200 "$PUBLIC_URL/api/health" 180 "$PIN_HOST"; then
  if [ "$SANDBOX" = "1" ] && [ -s "$INSTALL_DIR/quick-tunnel.log" ]; then tail -15 "$INSTALL_DIR/quick-tunnel.log" | sed 's/^/  /'; fi
  HINT=""
  [ "$SANDBOX" != "1" ] && [ -z "$CF_IP" ] && HINT="
     Cloudflare's DNS has no record for $PUBLIC_HOST: check it exists in the Cloudflare dashboard (DNS)
     for the right domain. If this Mac logged in to Cloudflare for another domain, move
     $HOME/.cloudflared/cert.pem aside and rerun."
  fail_after_launch "public /api/health did not return 200 at $PUBLIC_URL within 3 minutes ($LAST_RESULT; Cloudflare resolver: ${CF_IP:-no address}).$HINT"
fi
c_grn "  ✓ public /api/health → 200"
[ -n "$PIN" ] && c_blu "  (this Mac's DNS has not picked up $PUBLIC_HOST yet; checked through Cloudflare's address. claude.ai is unaffected.)"
PNK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 ${PIN:+--resolve "$PIN"} -X POST "$PUBLIC_URL/mcp" -H 'Content-Type: application/json' -H "$ACCEPT" -d "$MCP_INIT" || true)"
PWK="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 ${PIN:+--resolve "$PIN"} -X POST "$PUBLIC_URL/mcp?api_key=$API_KEY" -H 'Content-Type: application/json' -H "$ACCEPT" -d "$MCP_INIT" || true)"
echo "  public no-key /mcp → $PNK (expect 401)   public ?api_key= → $PWK (expect 200)"
[ "$PNK" = "401" ] || fail_after_launch "public no-key check expected 401, got $PNK"
[ "$PWK" = "200" ] || fail_after_launch "public with-key check expected 200, got $PWK"
c_grn "  ✓ brain reachable publicly, key-gated, no Cloudflare Access in front"

# ============================================================================
step "11-13. Connector + plugin + test"
CONNECTOR_URL="$PUBLIC_URL/mcp?api_key=$API_KEY"
cat <<EOF

$(c_grn "INSTALL COMPLETE")

  CONNECTOR URL (paste in claude.ai → Settings → Connectors → Add custom):
    $CONNECTOR_URL

  CLAUDE CODE PLUGIN (run these in Claude Code separately):
    /plugin marketplace add StanleyAIbrain/brain
    /plugin install stanleyai-brain

  FINAL TEST:
    1. Add the connector above in claude.ai.
    2. In a chat: "store a memory: my appliance works" → then ask it to retrieve.
    3. Confirm the round-trip succeeds.

  Your API key lives at: $INSTALL_DIR/memory-server-api-key.txt
EOF
