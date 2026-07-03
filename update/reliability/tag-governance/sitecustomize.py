# sitecustomize.py — write-path tag governance shim (Handoff 5, 2026-07-03)
#
# WHY: freeform tag sprawl rebuilt itself within 60 days of the June 8 cleanup,
# and some writers still land memories with tags=["untagged"] or no facets at
# all. This shim validates every NEW memory at the single storage choke point
# (SqliteVecMemoryStorage.store / store_batch) so writes always carry canonical
# project:/type:/status: facets.
#
# CHAIN: this directory REPLACES log-redact on PYTHONPATH, so step 1 here is to
# exec the log-redact sitecustomize (Python auto-imports only one sitecustomize).
#
# RULES (from canon, Handoff 5):
#   1. ADDITIVE ONLY. Writer-supplied tags are never removed, rewritten, or
#      reordered. Facets are appended at the end. Sole exception: the literal
#      placeholder "untagged" (spec: zero writes may land "untagged").
#   2. Every write carries >=1 project:, type:, status: facet. Inference is
#      conservative (writer tags first, then unambiguous content match);
#      fallbacks are explicit markers, never guesses: project:unclassified,
#      type from memory_type (engine default "note"), status:unspecified.
#   3. The shim NEVER mints freeform tags and NEVER mints date tags — date-like
#      writer tags are COPIED into metadata['date_tags'] (tag left in place,
#      rule 1 wins over relocation).
#   4. KILL-SWITCH: STANLEY_TAG_GOVERNANCE=off disables governance entirely and
#      instantly (log-redact chaining still runs). With the switch off, a write
#      is byte-identical to pre-handoff behavior.
#   5. Exception-safe: any error inside governance falls through to the
#      original store — worst failure is "no governance", never "no write".

import os as _os

# ---- 1. chain the log-redact shim (always, even with governance off) --------
try:
    _here = _os.path.dirname(_os.path.abspath(__file__))
    for _cand in (
        _os.path.join(_os.path.dirname(_here), "log-redact", "sitecustomize.py"),
        _os.path.expanduser("~/stanley-ai/scripts/log-redact/sitecustomize.py"),
    ):
        if _os.path.exists(_cand):
            with open(_cand) as _f:
                exec(compile(_f.read(), _cand, "exec"), {"__file__": _cand})
            break
except Exception:
    pass  # redaction is best-effort; never block startup

# ---- 2. tag governance -------------------------------------------------------
if _os.environ.get("STANLEY_TAG_GOVERNANCE", "on").strip().lower() != "off":
    try:
        import re as _re

        _PROJECT_FROM_TAG = {
            "atlantis": "atlantis", "atlantis-mortgage": "atlantis", "nmls": "atlantis",
            "self-employed": "atlantis", "mortgage": "atlantis",
            "satoshi": "satoshi", "hyperliquid": "satoshi", "hummingbot": "satoshi",
            "freqtrade": "satoshi",
            "wendy": "wendys-place", "wendys-place": "wendys-place",
            "zoe": "zoe", "zoes-place": "zoe", "zbs": "zoe", "zoeblakestudios": "zoe",
            "stanleyai": "stanleyai", "stanley": "stanleyai", "brain": "stanleyai",
            "brain-mcp": "stanleyai", "jordan": "stanleyai", "everest": "stanleyai",
            "stanley-install": "stanleyai", "jordan-install": "stanleyai",
            "workshop-brain": "stanleyai", "code-handoff": "stanleyai",
            "safety-training": "safety-training", "viralgaming": "viralgaming",
            "aero": "aero", "max-trombly": "max-trombly", "ap-psych": "ap-psych",
            "atlasbid": "atlasbid",
        }
        _STATUS_FROM_TAG = {
            "done": "done", "shipped": "done", "complete": "done", "completed": "done",
            "closed": "done", "open": "open", "todo": "open", "wip": "open",
            "in-progress": "open", "active": "active", "live": "active",
            "ongoing": "active", "blocked": "blocked", "superseded": "superseded",
            "archived": "archived", "lesson": "learned", "lesson-learned": "learned",
            "learned": "learned",
        }
        _MONTHS = ("january|february|march|april|may|june|july|august|september"
                   "|october|november|december|jan|feb|mar|apr|jun|jul|aug|sep|sept|oct|nov|dec")
        _DATE_RES = [
            _re.compile(r"^\d{4}-\d{1,2}(-\d{1,2})?$"),
            _re.compile(r"^(19|20)\d{2}$"),
            _re.compile(r"^(?:" + _MONTHS + r")(-\d{1,2})?(-(19|20)\d{2})?$", _re.I),
            _re.compile(r"^q[1-4](-?(19|20)\d{2})?$", _re.I),
            _re.compile(r"^(19|20)\d{2}-?q[1-4]$", _re.I),
            _re.compile(r"^\d{1,2}-\d{1,2}-(19|20)?\d{2}$"),
        ]
        _RELTIME = {"today", "yesterday", "tomorrow", "this-week", "last-week",
                    "this-month", "tonight", "next-session"}
        _NOT_DATE = {"decision", "decisions", "marketing"}

        def _is_date_tag(t):
            tl = t.strip().lower()
            if tl in _NOT_DATE:
                return False
            return tl in _RELTIME or any(p.match(tl) for p in _DATE_RES)

        def _govern(memory):
            """Additively normalize one Memory object in place. Returns stats str."""
            tags = list(memory.tags or [])
            # sole non-additive act: drop the literal placeholder "untagged"
            tags = [t for t in tags if t.strip().lower() != "untagged"]
            low = [t.strip().lower() for t in tags]
            add = []

            if not any(t.startswith("project:") for t in low):
                proj = None
                hits = {_PROJECT_FROM_TAG[t] for t in low if t in _PROJECT_FROM_TAG}
                if len(hits) == 1:
                    proj = hits.pop()
                elif not hits:
                    content = (getattr(memory, "content", "") or "").lower()
                    chits = {v for k, v in _PROJECT_FROM_TAG.items()
                             if _re.search(r"\b" + _re.escape(k) + r"\b", content)}
                    if len(chits) == 1:
                        proj = chits.pop()
                add.append("project:" + (proj or "unclassified"))

            if not any(t.startswith("type:") for t in low):
                mt = (getattr(memory, "memory_type", None) or "note").strip().lower()
                add.append("type:" + _re.sub(r"[_\s]+", "-", mt))

            if not any(t.startswith("status:") for t in low):
                shits = {_STATUS_FROM_TAG[t] for t in low if t in _STATUS_FROM_TAG}
                add.append("status:" + (sorted(shits)[0] if len(shits) == 1 else "unspecified"))

            date_tags = sorted({t for t in tags if _is_date_tag(t)})
            if date_tags:
                md = memory.metadata if isinstance(getattr(memory, "metadata", None), dict) else {}
                md["date_tags"] = sorted(set(md.get("date_tags", [])) | set(date_tags))
                memory.metadata = md

            memory.tags = tags + sorted(add)
            return f"+{len(add)} facets" if add else "clean"

        def _install():
            from mcp_memory_service.storage import sqlite_vec as _sv
            _orig_store = _sv.SqliteVecMemoryStorage.store
            _orig_batch = _sv.SqliteVecMemoryStorage.store_batch

            async def _gov_store(self, memory, *a, **kw):
                try:
                    _govern(memory)
                except Exception:
                    pass  # governance must never block a write
                return await _orig_store(self, memory, *a, **kw)

            async def _gov_batch(self, memories, *a, **kw):
                try:
                    for m in memories:
                        _govern(m)
                except Exception:
                    pass
                return await _orig_batch(self, memories, *a, **kw)

            _gov_store.__stanley_tag_governance__ = True
            _sv.SqliteVecMemoryStorage.store = _gov_store
            _sv.SqliteVecMemoryStorage.store_batch = _gov_batch

        _install()
        import logging as _logging
        _logging.getLogger("stanley.tag-governance").info(
            "tag governance ACTIVE (STANLEY_TAG_GOVERNANCE!=off)")
    except Exception:
        pass  # worst failure is "no governance", never "no serving"
