# Brain Update — What We Did, Why, and What's Coming to Your Instance

*Prepared June 2026 · StanleyAI Brain (mcp-memory-service appliance)*

---

## TL;DR

We stress-tested Brain to find out where it breaks as it grows — data volume, speed, and accuracy over time. The infrastructure turned out to be strong (hundreds of thousands of memories of headroom), but we found and fixed two real problems that would have quietly degraded *any* Brain instance as it ages, including yours. Both fixes are now live and proven on the founding instance — verified end-to-end through its production connection. This update packages them for yours.

---

## WHY WE DID THIS

Brain's promise is "memory that never dies and never gets dumber." To trust that at business scale, we ran a 30-point stress test against the live system instead of assuming. Three findings drove everything:

**1. Tag sprawl was the silent killer.** Every memory was inventing its own labels. At only ~830 memories the founding instance had 2,011 unique tags — 70% used exactly once. A filing cabinet where nearly every document invents a new folder name stops being a filing system. Left alone, this makes browsing and filtering useless long before any hardware limit matters.

**2. Retrieval accuracy decays as near-duplicates accumulate.** Measured, not theorized: recall dropped from 99% to ~92–94% in roughly a week as similar recurring entries (daily reports, repeated session notes) piled up and crowded search results. About a point a day. Every active instance will experience this — it's a property of how vector search behaves on look-alike data, not a bug in any one install.

**3. Summaries get buried by their own sources, and dates are invisible to semantic search.** Ask for "the rolling report summary" and you get the individual reports instead. Ask for "the April 3rd report" and the search engine literally cannot tell April 3 from April 5 — meaning-based search is blind to exact attributes like dates.

The core design constraint throughout: **nothing is ever deleted.** How a conclusion was reached matters as much as the conclusion, so every fix had to be additive — organize and rank smarter, never remove.

---

## WHAT WE DID

### Fix #1 — Tag Hygiene & Canonical Facets (LIVE, proven)
- A small, fixed labeling backbone added **on top of** existing tags (originals untouched): `project:` (which business/area), `type:` (lesson, decision, report, research…), `status:` (active, superseded…), `priority:`.
- Date-style tags (`april-3-2026`, etc.) moved into structured metadata where they belong — the single biggest source of label sprawl, eliminated losslessly.
- Recurring report snapshots left fully intact, with one **rolling synthesis** memory added on top that links back to every source (full provenance trail).
- **Proven before touching anything live:** three sandbox runs on copies — current data, a refined pass, and an older backup — with hard gates: zero memories deleted (verified by content-hash set), zero stripped of tags, retrieval accuracy unchanged, fully reversible with a timestamped backup. Then applied live and re-verified end-to-end through the production connection.
- Result: 100% of memories reachable through clean filters; date noise gone; nothing lost.

### Fix #2 — Smarter Retrieval (validated; shipping the proven pieces)
Two pieces ship, behind independent on/off flags, both read-path (they change how answers are found and ordered — they never modify stored data):
- **Date-aware retrieval:** when a query contains a date, an exact-match path (built on the structured date metadata from Fix #1) finds the precise entry semantic search can't distinguish. Validated on real data: dated queries went from 1-in-4 correct to **4-for-4**, with zero change to non-date queries and ~4 ms cost.
- **Enriched synthesis pattern:** summaries carry the actual rolled-up substance (not just pointers) and supersede by *linking* — a new summary lists the old one as a source. Nothing edited, nothing removed.

One candidate component — a result re-ranker for de-crowding look-alike entries — was **deliberately held back**: it aced its design goal (buried memories found 0%→100%) but gated validation showed it traded away exact-recall on near-duplicate entries, and our shipping rule is "better, not worse — proven, on your data's shape." It returns in a future release paired with consolidation, where it can deliver the upside without the trade. This is the gate system working.

### The discipline that made it safe
Every change followed the same gauntlet: research → adversarial committee review → built and iterated in an isolated sandbox → replicated by the autonomous executor against real data on copies → hard pass/fail gates (zero deletion, no accuracy regression, latency budgets, byte-identical files in sandbox) → live apply only after explicit approval → independent re-verification through the production path. Two proposed designs failed their gates during this process and were corrected *before* live — which is the system working.

---

## WHAT THIS MEANS FOR YOUR INSTANCE

- **Your Brain stays sharp as it grows.** The decay curve we measured would hit any active instance; the update arrests it.
- **Capacity ceilings are unchanged — but now reachable.** The measured limits (~330K memories before speed matters on Apple-silicon hardware, ~485K before storage does) were never the real risk; functional degradation at a few thousand memories was. This update is the difference between theoretical capacity and usable capacity.
- **Your data is never touched destructively.** The transform is additive and idempotent (running it twice changes nothing the second time). Original tags stay. Nothing is deleted — ever. Full timestamped backup and one-command rollback are part of the procedure.
- **Everything new is switchable.** Retrieval upgrades sit behind config flags; any piece can be turned off in seconds without touching data.
- **Foundation for scale.** The facet labels double as partition keys for the future multi-user / multi-business architecture (per-person memory spaces, per-employee ingestion) — so this update is also the groundwork for where Brain is headed.

---

## WHAT'S IN THE UPDATE

One versioned release, containing:

1. **Tag-hygiene tools** — `tag_propose.py` reads *your* memories and proposes a facet map built from *your* vocabulary, which **you review and approve** (nothing from anyone else's instance is baked in). `tag_apply.py` then applies only the map you approved — append-only, zero-deletion enforced in code, idempotent (safe to run twice).
2. **Date-aware retrieval** — `apply_pieceC.py` patches the retrieve path behind a `HYBRID_DATE_ENABLED` flag; dated questions return the exact entry. If a queried date doesn't exist in your data, it falls back to normal search — proven on a clean test instance.
3. **Synthesis pattern guidance** (`SYNTHESIS_PATTERN.md`) — how to add rolling summaries that link to their sources and supersede by linking, never by deleting.
4. **Store-time vocabulary guidance** (`STORE_GUIDANCE.md`) — how to tag new memories with the clean facets so sprawl doesn't regrow.
5. **`RUNBOOK.md` + `verify.py` + `rollback.sh`** — self-contained apply/verify/rollback: full backup procedure, service pause/restart notes (including the known ~33-second model reload on restart), post-update verification gates, and both instant (flag-off) and full rollback.

Everything above passed two rounds of proof before reaching you: gated validation and a live re-test on the founding instance, then a full clean-room run — a fresh vanilla install with non-StanleyAI test data, updated using only the runbook, gating zero deletions, fail-open behavior, and working rollback. Your appliance stays fully self-contained — the update is code you run on your own hardware, same as day one.

---

## v1.4-cognition (June 2026) — the self-maintenance engine, on for the first time

**What changed:** every new install (and any island that follows RUNBOOK-v1.4.md)
now runs the consolidation engine nightly — the "cognition core" that ships in
the engine but was off by default everywhere. It is configured under a strict
zero-deletion covenant: forgetting OFF, compression OFF — it can add and score,
never remove or rewrite. We proved this with machine-checked content-hash-set
gates, run twice for idempotency, in a sandbox and then live on the founding
instance.

**What we deliberately left OFF:** the association generator. In 10.26.5 it
writes every discovered association as a *retrievable memory* and re-mints
them on every run (~870 per run on a ~1,000-memory store, compounding run over
run) — measured live; it crowds real memories out of search results. It stays
off until a safe implementation ships (Update 2).

**New gate:** `verify.py --server-url http://127.0.0.1:<port> --api-key-file …`
adds a cognition heartbeat check (scheduler running, next daily run within
48 hours, zero failed jobs). Skips cleanly with a note when consolidation is
disabled. Note: 10.26.5 exposes no last-run timestamp, so the gate checks the
next scheduled run instead — same guarantee, forward-looking.

**Rollback:** one flag — `MCP_CONSOLIDATION_ENABLED=false` + restart. Tested
before anything shipped.

---

## v1.4-ingest (June 2026) — your documents become memories

**What changed:** the document-ingestion subsystem that ships in the engine is
now documented, proven, and gated. PDF / TXT / MD / CSV / JSON parse locally —
nothing leaves the machine. The pipeline stamps every chunk with
`source_file:`, `file_type:` and `upload_id:` tags automatically, so ingested
knowledge stays faceted and auditable; operators add `project:` and
`type:document` at upload time (no engine patch was needed — store-discipline
is a tags-at-upload convention).

**Deliberately excluded:** DOCX/PPTX/XLSX. The upstream loader for those
formats parses via a cloud API (LlamaParse) — customer documents would leave
the machine, which violates the owner-hosted promise. Deferred to a verified
local-only path in Update 2.

**Also worth knowing:** this engine version has no MCP ingest tool — the web
API (`/api/documents/upload`) is the supported surface, and the documents API
relies on the network-layer gate (keep it bound to 127.0.0.1 / behind your
Access policy; an app-layer key check for it is on the Update 2 hardening
list).

**New gate:** `verify.py --expect-ingest-tag <tag>` — requires at least one
active memory with that tag, all of them carrying the pipeline's
`source_file:` facet.

---

## v1.4.1-security (June 2026) — close the documents door at the root, everywhere

**What we found:** the document-ingestion routes (`/api/documents/*`) shipped in
10.26.5 with **no application-layer key check** — every other route had one. On a
key-gated install reachable on a public hostname, that meant an unauthenticated
stranger could POST a document into the brain (a memory-poisoning vector) and read
the upload history. Confirmed live on the founding instance; it was an installer
gap, so every island inherited it.

**The portable fix (`apply_security_hardening.py`, runs automatically on fresh
installs):**
1. **Documents-router auth (the important one).** A router-level dependency now
   gates every `/api/documents/*` route behind the API key, exactly like
   `/api/search` and the rest. No edge (WAF/Access) dependency — the app refuses
   no-key requests itself, on every install. A valid key carries read+write+admin,
   so nothing legitimate changes. Proven on a clean 10.26.5 install: no-key upload
   `422 → 401`, keyed upload still works.
2. **Header-only key on `/api/*`.** The `?api_key=` query parameter (key-in-URL =
   key-in-logs) is no longer accepted on data routes. The claude.ai connector,
   which legitimately uses `/mcp?api_key=`, is preserved — query-param auth still
   works for `/mcp` only.
3. **Public schema/docs off.** `/openapi.json`, `/api/docs`, `/api/redoc` no longer
   hand the full route map + version to anyone mapping the surface.
4. **CORS tightened** in the launcher template from `*` to the claude.ai origins.
5. **Installer self-verifies.** A fresh install now probes its own documents
   endpoint with no key and **refuses to report success while it is open** — so
   "we forgot to lock the door" can never ship again.

**For an install you already have:** the RUNBOOK's "Security hardening (existing
install)" section applies the same patch to your running brain, gated and
reversible (restore the printed `.presec_*` backups + restart).

---

## Known constraint — documents hardening + OAuth (logged June 2026)

The v1.5.x documents-router hardening uses a router-level `require_read_access`
dependency. Under **key-only auth** — the shipped default, where one API key
carries `read write admin` — this is behaviorally identical to write-gating:
no key → 401 on every documents route, valid key → full access. **If OAuth or
scoped tokens are ever enabled, revisit this:** a read-scoped token could
otherwise reach `upload`/`delete`. Before enabling OAuth, switch the mutating
documents routes (`upload`, `batch-upload`, `remove`, `remove-by-tags`) to
`require_write_access` while leaving the read routes on `require_read_access`.
Shipped as **log-only** (no code change) because the current build is key-only;
the router-level dependency keeps the patch a clean one-liner.

---

## v1.6.0 — Covenant Guard + Write-Path Tag Governance (July 3, 2026)

Three additions, all proven on the founding instance's sandbox ("Workshop Brain") and then on its live brain before packaging:

**1. Covenant startup guard (`reliability/covenant-guard.sh`).** The zero-deletion promise depends on two upstream settings staying OFF (forgetting, compression) that the engine ships ON. If any covenant flag ever drifts — bad upgrade, edited launcher — the brain now REFUSES TO BOOT, logs loudly, and sends one deduplicated Telegram alert (if creds are present in the vault). It never fixes flags itself; a human decides. Drift-tested end to end: flipped flag → refused + alerted; reverted → clean boot.

**2. Write-path tag governance (`reliability/tag-governance/sitecustomize.py`).** Every new memory lands with canonical `project:`/`type:`/`status:` facets. Additive only — writer-supplied tags are never removed or reordered; inference is conservative (unambiguous match or an explicit `project:unclassified`); the validator mints zero freeform and zero date tags (date-like tags are copied into metadata). Kill-switch: `STANLEY_TAG_GOVERNANCE=off` disables it instantly, restoring byte-identical pre-governance writes (proven by diff). The built-in project inference map is the founding instance's reference map — edit it per install. Proven with 50 writes across every writer shape: zero "untagged," 100% facet coverage, recall scores unchanged.

**3. Fixed tag-map tools (`tools/tag_propose.py`, `tools/tag_apply.py`).** The June 10 clustering defect (transitive co-occurrence merged ~70 unrelated tags into one cluster and mis-stamped 782 memories on the founding instance) is fixed: lead-affinity star clustering (no transitive chaining), 8-member cluster cap, coverage flags. `tag_apply` now refuses `_POISONED` maps outright and refuses any implausible cluster (>12 source tags or >35% corpus coverage) unless that specific cluster is `force_approved` after human review.

Fresh installs get all three automatically (install step 4b + launcher template).

### Existing installs — exact commands (run each block in order)

```bash
# ── 0. Setup: adjust these two lines for YOUR machine, then run everything below as-is
INSTALL_DIR="$HOME/stanley-brain"                 # the dir that contains memory-server.sh
LABEL="com.stanleyai.memory-server"               # your launchd label (ls ~/Library/LaunchAgents)

# ── 1. From a fresh clone of this repo at tag v1.6.0, stage the reliability layer
mkdir -p "$INSTALL_DIR/reliability"
cp -R update/reliability/covenant-guard.sh "$INSTALL_DIR/reliability/covenant-guard.sh"
cp -R update/reliability/log-redact        "$INSTALL_DIR/reliability/"
cp -R update/reliability/tag-governance    "$INSTALL_DIR/reliability/"
chmod +x "$INSTALL_DIR/reliability/covenant-guard.sh"

# ── 2. Snapshot your DB and record the memory count (gate G2 compares against this)
sqlite3 "file:$INSTALL_DIR/data/sqlite_vec.db?mode=ro" \
  "VACUUM INTO '$INSTALL_DIR/data/backups/pre_v160_$(date +%Y%m%d_%H%M%S).db';"
sqlite3 "file:$INSTALL_DIR/data/sqlite_vec.db?mode=ro" "SELECT COUNT(*) FROM memories;"

# ── 3. Back up, then patch the launcher (inserts the v1.6.0 stanzas before the exec line;
#      safe to re-run — it detects an already-patched launcher and does nothing)
cp "$INSTALL_DIR/memory-server.sh" "$INSTALL_DIR/memory-server.sh.pre_v160"
python3 - "$INSTALL_DIR" <<'EOF'
import sys
d = sys.argv[1]; p = d + "/memory-server.sh"; src = open(p).read()
if "STANLEY_TAG_GOVERNANCE" in src:
    print("launcher already patched — nothing to do"); raise SystemExit
lines = src.splitlines(keepends=True)
idx = next(i for i, l in enumerate(lines) if l.lstrip().startswith("exec memory server"))
stanza = ('# Shim chain (v1.6.0): tag-governance sitecustomize execs the log-redact shim,\n'
          '# then installs write-path tag governance. Kill-switch: STANLEY_TAG_GOVERNANCE=off.\n'
          '# NOTE: this PYTHONPATH line must come AFTER any existing log-redact PYTHONPATH\n'
          '# line so tag-governance is FIRST on the path (Python loads only one sitecustomize).\n'
          f'export PYTHONPATH="{d}/reliability/tag-governance' + '${PYTHONPATH:+:$PYTHONPATH}"\n'
          'export STANLEY_TAG_GOVERNANCE=on\n\n'
          '# Covenant pre-flight (v1.6.0): refuse to boot if any zero-deletion flag drifted.\n'
          'COVENANT_INSTANCE="$(hostname -s):brain" '
          f'/bin/bash "{d}/reliability/covenant-guard.sh" || exit $?\n\n')
lines.insert(idx, stanza)
open(p, "w").write("".join(lines))
print("launcher patched")
EOF

# ── 4. Restart THROUGH the guard (never plain 'stop' — KeepAlive would restart mid-edit)
launchctl unload "$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl load "$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl kickstart "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl start "$LABEL"
sleep 40   # model load takes ~30s

# ── 5. GATES. G1 boot-through-guard:
curl -s http://127.0.0.1:8443/api/health   # <- use YOUR port; expect {"status":"healthy"}
# G2 count intact (must equal the step-2 number):
sqlite3 "file:$INSTALL_DIR/data/sqlite_vec.db?mode=ro" "SELECT COUNT(*) FROM memories;"
# G3 probe write with NO tags must come back with project:/type:/status: facets:
curl -s -X POST -H "Authorization: Bearer $(cat "$INSTALL_DIR/memory-server-api-key.txt")" \
  -H "Content-Type: application/json" \
  -d '{"content":"v1.6.0 gate G3 probe — governed write check","tags":[]}' \
  http://127.0.0.1:8443/api/memories        # <- YOUR port; look for the three facets in "tags"
# G4: re-run 2-3 searches you know, confirm the same memories come back with healthy scores.
```

Optional: to enable project inference, create `$INSTALL_DIR/reliability/tag-governance/project-map.json` mapping your writer tags to project names, e.g. `{"clientname": "clientname", "billing": "clientname"}`. Without it, unmatched writes get the honest `project:unclassified`.

Kill-switch (any time): edit `memory-server.sh`, set `STANLEY_TAG_GOVERNANCE=off`, redo step 4. Writes are then byte-identical to pre-v1.6.0 behavior.
