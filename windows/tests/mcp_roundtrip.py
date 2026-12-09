#!/usr/bin/env python3
"""mcp_roundtrip.py - end-to-end proof that a Brain actually works (stdlib only).

Does what a person does on sign-off day, over the same /mcp endpoint the claude.ai
connector uses: initialize -> tools/list -> store a unique memory -> retrieve it.
Also proves the v1.6.0 tag-governance shim is live (facets appended on write).

FOR CI AND THROWAWAY BRAINS ONLY: it writes test memories, and under the zero-deletion
covenant they are never removed. Do not point it at a client's Brain.

Usage: python mcp_roundtrip.py --base https://brain.example.com --key-file path\\to\\key.txt [--query-key]
  --query-key  send the key as ?api_key= (exactly like the claude.ai connector URL)
               instead of an Authorization header.
Exit 0 = pass. Any failure prints the reason and exits 1.
"""
import argparse
import json
import random
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid


OPENERS = ["Field note", "Install check", "Smoke test", "Ops log", "Verification", "Probe"]
SUBJECTS = ["for the appliance", "from the installer", "on this machine", "via the connector",
            "after setup", "during the check"]
WORDS = ("harbor violin cactus glacier lantern meadow orbit pepper quartz saddle tundra walnut "
         "anchor bamboo canyon dolphin ember falcon garnet hazel igloo jasmine kayak lemon "
         "marble nectar oyster prairie quiver raven sapphire thistle umbrella velvet willow "
         "yarrow zephyr almond basalt cobalt dune emerald fjord granite heron indigo juniper "
         "kelp lilac mango nutmeg olive pebble quince reef sage tulip vapor wren").split()


def call(base, key, query_key, method, params=None, rid=1):
    url = base.rstrip("/") + "/mcp"
    headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
    if query_key:
        url += "?" + urllib.parse.urlencode({"api_key": key})
    else:
        headers["Authorization"] = "Bearer " + key
    body = {"jsonrpc": "2.0", "id": rid, "method": method}
    if params is not None:
        body["params"] = params
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=headers, method="POST")
    last = None
    for attempt in range(6):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                raw = r.read().decode("utf-8", "replace")
            break
        except urllib.error.HTTPError as e:
            if e.code in (502, 503, 504, 530):  # tunnel still warming up
                last = e
                time.sleep(5)
                continue
            raise SystemExit("FAIL %s -> HTTP %s: %s" % (method, e.code, e.read()[:300]))
        except urllib.error.URLError as e:
            last = e
            time.sleep(5)
    else:
        raise SystemExit("FAIL %s -> %s" % (method, last))
    if raw.lstrip().startswith("event:") or raw.lstrip().startswith("data:"):
        raw = "".join(l[5:].strip() for l in raw.splitlines() if l.startswith("data:"))
    msg = json.loads(raw)
    if "error" in msg:
        raise SystemExit("FAIL %s -> %s" % (method, msg["error"]))
    return msg["result"]


def tool(base, key, query_key, name, args, rid):
    res = call(base, key, query_key, "tools/call", {"name": name, "arguments": args}, rid)
    return json.loads(res["content"][0]["text"])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--key-file", required=True)
    ap.add_argument("--query-key", action="store_true")
    ap.add_argument("--save-token", help="write the stored memory's token here (for a later persistence check)")
    ap.add_argument("--check-token", help="only verify that the memory with the token in this file is still there")
    a = ap.parse_args()
    key = open(a.key_file, encoding="utf-8").read().strip()

    if a.check_token:
        saved = json.load(open(a.check_token, encoding="utf-8"))
        token = saved["token"]
        got = tool(a.base, key, a.query_key, "retrieve_memory",
                   {"query": saved["content"], "limit": 10, "similarity_threshold": 0.0}, 9)
        if not any(token in r.get("content", "") for r in got.get("results", [])):
            raise SystemExit("FAIL persistence: memory %s not found after restart: %s" % (token, got))
        print("PASS persistence: memory %s survived" % token)
        return

    init = call(a.base, key, a.query_key, "initialize", {
        "protocolVersion": "2024-11-05", "capabilities": {},
        "clientInfo": {"name": "stanley-roundtrip", "version": "1.0"}}, 1)
    print("initialize ok:", init.get("serverInfo"))

    names = [t["name"] for t in call(a.base, key, a.query_key, "tools/list", {}, 2)["tools"]]
    for need in ("store_memory", "retrieve_memory"):
        if need not in names:
            raise SystemExit("FAIL tools/list missing %s (got %s)" % (need, names))
    print("tools/list ok:", len(names), "tools")

    token = "windows-roundtrip-" + uuid.uuid4().hex[:12]
    # Brain rejects a write that is >85% similar to one from the last 24h (semantic dedup, on by
    # default). A fixed sentence that differs only by the token would trip it on the second run,
    # so each run writes a different random sentence.
    rng = random.SystemRandom()
    for attempt in range(3):
        content = "%s %s %s: %s." % (rng.choice(OPENERS), token, rng.choice(SUBJECTS),
                                     " ".join(rng.sample(WORDS, 12)))
        stored = tool(a.base, key, a.query_key, "store_memory",
                      {"content": content, "tags": ["ci-roundtrip"], "memory_type": "note"}, 3)
        if stored.get("success"):
            break
        if "Duplicate content" not in str(stored.get("message")):
            raise SystemExit("FAIL store_memory: %s" % stored)
        print("store_memory: random sentence too close to an earlier one, picking another")
    else:
        raise SystemExit("FAIL store_memory: %s" % stored)
    print("store_memory ok:", stored.get("content_hash"))

    got = tool(a.base, key, a.query_key, "retrieve_memory",
               {"query": content, "limit": 5, "similarity_threshold": 0.0}, 4)
    hits = [r for r in got.get("results", []) if token in r.get("content", "")]
    if not hits:
        raise SystemExit("FAIL retrieve_memory did not return the stored memory: %s" % got)
    tags = hits[0].get("tags") or []
    print("retrieve_memory ok: found it, tags =", tags)

    # v1.6.0 write-path tag governance appends project:/type:/status: facets.
    if not any(t.startswith("project:") for t in tags) or not any(t.startswith("status:") for t in tags):
        raise SystemExit("FAIL tag governance shim not active (no project:/status: facets): %s" % tags)
    print("tag governance ok: facets present")
    if a.save_token:
        with open(a.save_token, "w", encoding="utf-8") as f:
            json.dump({"token": token, "content": content}, f)
    print("PASS round trip (%s)" % ("?api_key= query" if a.query_key else "bearer header"))


if __name__ == "__main__":
    main()
