"""Record Anna's Archive pulls (the 2026-10-09 manifest schema): for every finished file under Staging/incoming/fielding/lds/annas/
whose md5 is on annas_download_list.json and not yet in manifest.jsonl, compute md5 + sha256 of the BYTES, require md5 == the
requested md5 (else the row says so and the exit code is 2), and append one row. Never touches a .tmp (a download in flight).
Usage: python3 annas_record.py --by user|fielding-api   (who fetched the files found now: at the START of a batch anything new
was pulled by the User in his browser; after each member-API call, by Fielding) -> prints the rows added and what is missing."""
import hashlib
import json
import re
import sys
import time
from pathlib import Path

BASE = Path.home() / "Claude/Staging/incoming/fielding/lds/annas"
LIST = Path(__file__).with_name("annas_download_list.json")
MAN = BASE / "manifest.jsonl"


def digests(p):
    m, s = hashlib.md5(), hashlib.sha256()
    with open(p, "rb") as fh:
        for b in iter(lambda: fh.read(1 << 20), b""):
            m.update(b)
            s.update(b)
    return m.hexdigest(), s.hexdigest()


BY = {"user": "the User, slow download in his browser", "fielding-api": "Fielding, member fast-download API (annas-archive MCP)"}.get(
    sys.argv[sys.argv.index("--by") + 1] if "--by" in sys.argv else "", None)


def main():
    if BY is None:
        print("say who fetched: --by user | --by fielding-api")
        return 2
    items = {x["md5"]: x for x in json.loads(LIST.read_text())["items"]}
    have = {json.loads(l)["md5"] for l in MAN.read_text().splitlines() if l.strip()} if MAN.exists() else set()
    rc, added = 0, []
    for f in sorted(BASE.rglob("*")):
        if not f.is_file() or f.name.endswith(".tmp") or f.name.startswith(".") or f == MAN:
            continue
        m = re.search(r"\b([0-9a-f]{32})\b", f.name)
        if not m or m.group(1) not in items or m.group(1) in have:
            continue
        want = m.group(1)
        md5, sha = digests(f)
        it = items[want]
        parts = [p.strip() for p in f.stem.split(" -- ")]
        year = next((int(y) for p in parts for y in re.findall(r"\b(1[89]\d\d|20[0-2]\d)\b", p)), None)
        row = {"file": str(f.relative_to(BASE)), "bytes": f.stat().st_size, "sha256": sha, "md5": want,
               "md5_matches_annas": md5 == want, "title": it["title"], "filename_metadata": parts[:-2] if len(parts) > 2 else parts,
               "filename_year": year, "format": f.suffix.lstrip(".").upper(),
               "source": f"Anna's Archive md5:{want} (W3 search 2026-10-27 in the User's Chrome)",
               "fetched_by": BY,
               "fetched_at": time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime()),
               # a FILENAME year is Anna's metadata, not the edition (Collier's Office Journal reads '1800'): it never settles
               # rights. Unverified until the edition is checked; treated as in copyright meanwhile (CLAUDE.md Rights)
               "rights": "unverified (filename metadata only): treated as in copyright; private research only, never republished"}
        if md5 != want:
            rc = 2
        with open(MAN, "a") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
        have.add(want)
        added.append(row)
        print(("OK   " if md5 == want else "MD5 MISMATCH ") + f"{row['bytes']:>11,}  {row['file']}")
    missing = [x for k, x in items.items() if k not in have]
    print(f"recorded now {len(added)}; on the list {len(items)}; recorded total {len(items) - len(missing)}; missing {len(missing)}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
