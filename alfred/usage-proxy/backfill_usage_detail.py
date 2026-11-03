"""
Backfill the 2026-11-03 usage-detail columns for requests the proxy saw before it captured them.

Source: Claude Code transcripts (~/.claude/projects/*/*.jsonl). Each assistant line carries the
API `requestId` and the `message.usage` object the API returned, so a row is matched EXACTLY by
request_id, never by time or estimation. A request with no transcript line (Nexus headless jobs,
other clients) keeps NULLs, and the page reports coverage rather than reading NULL as zero.

Only rows whose usage_raw IS NULL are touched, so proxy-captured detail always wins, and the
tag usage_source='transcript-backfill' says where the values came from.

Run (host):  .venv/bin/python backfill_usage_detail.py --since-days 45 [--dry-run]
DB access goes through `docker exec aifred-dev-postgres psql` so no credential is read here.
"""

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(__file__))
from proxy import _usage_detail  # noqa: E402  (the same extraction the live proxy uses)

PROJECTS = Path.home() / ".claude" / "projects"
PSQL = ["docker", "exec", "-i", "aifred-dev-postgres", "psql", "-U", "pulse_dev", "-d", "pulse_dev",
        "-v", "ON_ERROR_STOP=1", "-At"]


def scan(since_days: int) -> dict:
    cutoff = time.time() - since_days * 86400
    found: dict[str, dict] = {}
    files = [p for p in PROJECTS.glob("*/*.jsonl") if p.stat().st_mtime >= cutoff]
    files += [p for p in PROJECTS.glob("*/*/subagents/*.jsonl") if p.stat().st_mtime >= cutoff]
    for n, p in enumerate(files, 1):
        with p.open("rb") as fh:
            for raw in fh:
                if b'"requestId"' not in raw or b'"usage"' not in raw:
                    continue
                try:
                    d = json.loads(raw)
                except (json.JSONDecodeError, UnicodeDecodeError):
                    continue
                rid = d.get("requestId")
                u = (d.get("message") or {}).get("usage")
                if isinstance(rid, str) and isinstance(u, dict):
                    found[rid] = u          # several lines share a requestId; usage is identical
        if n % 100 == 0:
            print(f"  scanned {n}/{len(files)} files, {len(found)} request ids", flush=True)
    print(f"scanned {len(files)} files, {len(found)} request ids with usage", flush=True)
    return found


def apply(found: dict, dry_run: bool) -> None:
    # Stage into a temp table, then one UPDATE ... FROM, so this is one statement, not 100k.
    rows = []
    for rid, u in found.items():
        det = _usage_detail(u)
        rows.append(json.dumps({"rid": rid, "u": u, **det}))
    sql = ["BEGIN;",
           "CREATE TEMP TABLE bf (j jsonb) ON COMMIT DROP;",
           "COPY bf (j) FROM STDIN;"]
    payload = "\n".join(sql) + "\n" + "\n".join(r.replace("\\", "\\\\") for r in rows) + "\n\\.\n"
    payload += """
SELECT 'transcript ids', count(*) FROM bf;
SELECT 'matching proxy rows with no detail', count(*)
  FROM api_requests a JOIN bf ON a.request_id = bf.j->>'rid' WHERE a.usage_raw IS NULL;
"""
    if not dry_run:
        payload += """
UPDATE api_requests a SET
  usage_raw = bf.j->'u',
  thinking_tokens = (bf.j->>'thinking_tokens')::int,
  cache_write_5m_tokens = (bf.j->>'cache_write_5m_tokens')::int,
  cache_write_1h_tokens = (bf.j->>'cache_write_1h_tokens')::int,
  web_search_requests = (bf.j->>'web_search_requests')::int,
  web_fetch_requests = (bf.j->>'web_fetch_requests')::int,
  service_tier = bf.j->>'service_tier',
  inference_geo = bf.j->>'inference_geo',
  usage_source = 'transcript-backfill',
  speed = COALESCE(a.speed, bf.j->'u'->>'speed')
FROM bf WHERE a.request_id = bf.j->>'rid' AND a.usage_raw IS NULL;
"""
    payload += "COMMIT;\n" if not dry_run else "ROLLBACK;\n"
    r = subprocess.run(PSQL, input=payload.encode(), capture_output=True)
    sys.stdout.write(r.stdout.decode())
    if r.returncode:
        sys.stderr.write(r.stderr.decode())
        sys.exit(r.returncode)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--since-days", type=int, default=45)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    apply(scan(a.since_days), a.dry_run)
