# 🧠 stanley-install — the Stanley brain appliance installer

One-run installer that stands up **Jason's proven, key-gated brain** on a fresh Mac:
a local [`mcp-memory-service`](https://github.com/doobidoo/mcp-memory-service) instance
(semantic memory, SQLite-vec, `all-MiniLM-L6-v2` embeddings) exposed over a Cloudflare
Tunnel and connected to claude.ai via a custom MCP connector.

This is a **templatized copy of the exact setup running on Jason's Mac mini** — not config
written from scratch. Version-pinned (`requirements.txt`) for parity with Jason's brain.

## What you get
- A self-hosted memory server on `127.0.0.1:<PORT>`, **API-key gated** (no anonymous, no OAuth).
- A public HTTPS endpoint `https://brain.<your-domain>/mcp` via a named Cloudflare Tunnel.
- Two `launchd` jobs (brain + tunnel) that auto-start on boot and restart on crash.
- A claude.ai connector URL: `https://brain.<your-domain>/mcp?api_key=<key>`.
- The `stanleyai-brain` Claude Code plugin (skills) — installed separately (see below).

> **Not included:** the cognition cron cycles (curiosity / consolidate / dream / report /
> goal_eval). This mirrors Jason's *actual running* setup — skills only.

## Requirements
- macOS on Apple Silicon (M-series; not Intel, not a Rosetta Terminal). Paths assume Homebrew at `/opt/homebrew`.
- Homebrew and Claude Code
- Python 3.13 **that can load SQLite extensions**. Homebrew's `python@3.13` can; the python.org
  installer's build cannot. The installer tests every candidate, prefers Homebrew's, and
  brew-installs `python@3.13` if none qualifies.
- A domain you control in Cloudflare (for the public hostname)
- `cloudflared` (the installer brew-installs it if missing)

## Install (what Jordan's Claude Code runs)
```bash
git clone https://github.com/StanleyAIbrain/stanley-install.git
cd stanley-install
./install.sh
```
The installer will:
1. Preflight (Apple Silicon macOS / brew / Python 3.13 with SQLite extensions / claude / cloudflared).
2. Ask for your **base domain** → derives `brain.<domain>`.
3. Create `~/stanley-ai/`, a Python venv, and `pip install` the pinned deps.
4. Generate an API key (`openssl rand -hex 32`), saved `chmod 600` — or, on a rerun, keep the existing one.
5. Render + load the brain `launchd` job.
6. Verify locally: no-key → **401**, key → **200**.
7. `cloudflared tunnel login` — **the one manual step** (browser click; skipped on a rerun that is already logged in).
8. Create the named tunnel.
9. Render the tunnel config, route DNS, load the tunnel `launchd` job.
10. Verify publicly: no-key → **401**, `?api_key=` → **200**.
11. Print the **connector URL** to paste into claude.ai → Settings → Connectors.
12. Print the Claude Code plugin commands.
13. Print the final round-trip test.

### After install.sh — two manual steps
1. **claude.ai connector:** Settings → Connectors → Add custom connector → paste the printed
   `https://brain.<domain>/mcp?api_key=<key>` URL.
2. **Claude Code plugin (skills):**
   ```
   /plugin marketplace add StanleyAIbrain/brain
   /plugin install stanleyai-brain
   ```

## Configuration (overrides)
The same `install.sh` runs for production and sandbox. Defaults are production; override via env:

| Var | Default | Purpose |
|---|---|---|
| `INSTALL_DIR` | `$HOME/stanley-ai` | where venv/scripts/data/key live |
| `PORT` | `8765` | brain HTTP+SSE port |
| `BASE_DOMAIN` | _prompted_ | your Cloudflare domain |
| `BRAIN_HOSTNAME` | `brain.$BASE_DOMAIN` | public hostname |
| `TUNNEL_NAME` | `stanley-brain` | cloudflared named tunnel |
| `LAUNCHD_LABEL_BRAIN` | `com.stanleyai.memory-server` | brain job label |
| `LAUNCHD_LABEL_TUNNEL` | `com.stanleyai.memory-tunnel` | tunnel job label |
| `SANDBOX` | `0` | `1` = quick tunnel, no login/DNS, no prompts (for testing) |
| `ASSUME_YES` | `0` | `1` = non-interactive |
| `STANLEY_PYTHON` | _auto_ | a specific Python 3.13 (with SQLite extension support) to use |
| `STANLEY_NEW_KEY` | `0` | `1` = mint a new API key on a rerun (breaks existing connectors) |
| `SANDBOX_PUBLIC` | `1` | sandbox only: `0` = no quick tunnel; public checks hit localhost |

**Safety:** the installer refuses to run if `LAUNCHD_LABEL_BRAIN` is already loaded — it will
not clobber a brain that's already running.

**Repair / rerun:** stop the brain job (`launchctl unload ~/Library/LaunchAgents/com.stanleyai.memory-server.plist`),
then run `./install.sh` again. It keeps the API key (connectors keep working), the venv, the
Cloudflare login and every memory. If an install fails after Brain was started, the installer
stops Brain itself so the rerun is not blocked.

Brain does not advertise itself on the local network (mDNS is off); the tunnel is the only way in.

## Package layout
```
install.sh                                      installer engine
requirements.txt                                pinned 85-pkg freeze (parity w/ Jason)
templates/memory-server.sh.tmpl                 brain launch script
templates/memory-tunnel.sh.tmpl                 named-tunnel runner
templates/config-memory.yml.tmpl                cloudflared ingress
templates/com.stanleyai.memory-server.plist.tmpl  brain launchd job
templates/com.stanleyai.memory-tunnel.plist.tmpl   tunnel launchd job
```
Placeholders: `{{USER_HOME}} {{INSTALL_DIR}} {{PORT}} {{BASE_DOMAIN}} {{BRAIN_HOSTNAME}}
{{TUNNEL_NAME}} {{TUNNEL_UUID}} {{TUNNEL_CREDS_FILE}} {{LAUNCHD_LABEL_BRAIN}}
{{LAUNCHD_LABEL_TUNNEL}} {{API_KEY}}`.

## Uninstall
```bash
launchctl unload ~/Library/LaunchAgents/com.stanleyai.memory-server.plist
launchctl unload ~/Library/LaunchAgents/com.stanleyai.memory-tunnel.plist
rm -f ~/Library/LaunchAgents/com.stanleyai.memory-{server,tunnel}.plist
rm -rf ~/stanley-ai/{memory-venv,data,logs,memory-server.sh,memory-tunnel.sh,config-memory.yml,memory-server-api-key.txt}
# remove the tunnel + DNS from your Cloudflare account separately
```

## Ingesting your documents (v1.4)

Your brain can read documents, not just conversation memories. Supported today:
**PDF, TXT, MD, CSV, JSON** — all parsed locally on your machine; nothing
leaves your computer. (DOCX/PPTX/XLSX are intentionally NOT supported yet: the
upstream path for those sends files to a cloud parsing service, which breaks
the owner-hosted promise. A local-only path is planned for Update 2.)

Upload through the web API (there is no MCP ingest tool in this engine
version — the API is the supported surface):

```bash
curl -X POST http://127.0.0.1:<PORT>/api/documents/upload \
  -H "Authorization: Bearer $(cat <INSTALL_DIR>/memory-server-api-key.txt)" \
  -F "file=@/path/to/your.pdf" \
  -F "tags=project:<yourproject>,type:document" \
  -F "chunk_size=1000" -F "chunk_overlap=200" -F "memory_type=document"
```

The pipeline chunks the document and stores each chunk as a memory, stamped
automatically with `source_file:<name>`, `file_type:<ext>` and an `upload_id:`
tag, plus rich metadata (page numbers for PDFs, headers for Markdown, row
ranges for CSV). **Always pass `project:` and `type:document` in the tags
field** — that keeps ingested content faceted like everything else. Check
progress with `GET /api/documents/history`, and verify any time with:

```bash
python3 update/tools/verify.py --db "$DB" --expect-ingest-tag <your-tag>
```

You can also drag-and-drop files in the built-in dashboard (the Upload section
on the server's web UI).
