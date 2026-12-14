#!/usr/bin/env python3
"""Resolve and download an approved list of VS Code extensions from open-vsx.org.

For each ID in the approved list the script picks the newest version that is
  * not a pre-release (VS Code refuses to install pre-releases without opt-in),
  * compatible with the che-code VS Code engine (engines.vscode range),
  * built for the target platform (preferred) or "universal",
then adds its dependencies and extension-pack members recursively, downloads
every .vsix, verifies it against the sha256 Open VSX publishes, and writes
manifest.csv in dependency order (dependencies first), which is the order the
.vsix files must be published in.

Standard library only. Run with: python3 -I resolve-vsix.py ...
"""

import argparse
import csv
import hashlib
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://open-vsx.org/api"
UA = "vsix-bundle-resolver/1.0"
PAGE = 200


def get(url, binary=False, retries=4):
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=120) as r:
                data = r.read()
            return data if binary else json.loads(data)
        except urllib.error.HTTPError as e:
            if e.code == 429 or e.code >= 500:
                time.sleep(2 ** attempt * 2)
                continue
            raise
        except urllib.error.URLError:
            time.sleep(2 ** attempt * 2)
    raise RuntimeError(f"giving up on {url}")


def ver_tuple(v):
    m = re.match(r"\s*(\d+)(?:\.(\d+))?(?:\.(\d+))?", v)
    if not m:
        return None
    return tuple(int(x or 0) for x in m.groups())


def engine_ok(spec, engine):
    """VS Code engine range check: '^1.92.0', '>=1.80.0', '1.90.0', '*'."""
    if not spec or spec.strip() in ("*", ""):
        return True
    spec = spec.strip()
    eng = ver_tuple(engine)
    if spec.startswith("^"):
        low = ver_tuple(spec[1:])
        # VS Code treats ^1.x as >=1.x <2.0 ; ^0.x.y as >=0.x.y <0.(x+1)
        high = (low[0] + 1, 0, 0) if low[0] > 0 else (0, low[1] + 1, 0)
        return low <= eng < high
    if spec.startswith(">="):
        return eng >= ver_tuple(spec[2:])
    if spec.startswith("~"):
        low = ver_tuple(spec[1:])
        return low <= eng < (low[0], low[1] + 1, 0)
    v = ver_tuple(spec)
    return v is None or v <= eng


def candidates(ext_id):
    """Yield all published (version, platform) entries, newest first."""
    offset = 0
    while True:
        q = urllib.parse.urlencode({"extensionId": ext_id, "includeAllVersions": "true",
                                    "size": PAGE, "offset": offset})
        page = get(f"{API}/-/query?{q}")
        exts = page.get("extensions", [])
        yield from exts
        offset += len(exts)
        if not exts or offset >= page.get("totalSize", 0):
            return


class Unresolvable(Exception):
    pass


def pick(ext_id, pin, targets, engine):
    """Return one entry per target platform (universal collapses to one)."""
    chosen = {}
    best_version = None
    for e in candidates(ext_id):
        if e.get("preRelease") or not e.get("downloadable", True):
            continue
        if pin and e["version"] != pin:
            continue
        if not engine_ok(e.get("engines", {}).get("vscode"), engine):
            continue
        if best_version is None:
            best_version = e["version"]
        if e["version"] != best_version:
            break  # results are newest first; stop after the chosen version
        chosen[e["targetPlatform"]] = e
    if not chosen:
        raise Unresolvable(f"no stable, engine-compatible version of {ext_id}"
                           f"{'@' + pin if pin else ''} on open-vsx.org for VS Code {engine}")
    picked = [chosen[t] for t in targets if t in chosen]
    missing = [t for t in targets if t not in chosen]
    if missing:
        if "universal" not in chosen:
            raise Unresolvable(f"{ext_id}@{best_version} has no build for {missing} "
                               f"and no universal build (has {sorted(chosen)})")
        picked.append(chosen["universal"])
    return picked


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--list", required=True, help="approved extensions file")
    ap.add_argument("--out", required=True, help="output dir (gets vsix/ and manifest.csv)")
    ap.add_argument("--engine", required=True, help="che-code VS Code version, e.g. 1.128.1")
    ap.add_argument("--target", action="append", default=None,
                    help="platform target, repeatable (default linux-x64)")
    args = ap.parse_args()
    targets = args.target or ["linux-x64"]

    wanted = []
    for line in Path(args.list).read_text().splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            ext_id, _, pin = line.partition("@")
            wanted.append((ext_id.lower(), pin or None, "approved"))

    out = Path(args.out)
    vsix_dir = out / "vsix"
    vsix_dir.mkdir(parents=True, exist_ok=True)

    resolved = {}   # id -> list of entries
    reasons = {}
    order = []      # topological: dependencies first
    visiting = set()
    skipped = []    # (id, reason, why) for skipped.csv

    def visit(ext_id, pin, reason):
        if ext_id in resolved or any(s[0] == ext_id for s in skipped):
            return
        if ext_id.startswith("vscode."):
            # Built-in extension shipped inside che-code; never published to a registry.
            skipped.append((ext_id, reason, "built-in VS Code extension"))
            print(f"skip     {ext_id} (built-in, {reason})")
            return
        if ext_id in visiting:
            print(f"WARN: dependency cycle at {ext_id}", file=sys.stderr)
            return
        visiting.add(ext_id)
        try:
            entries = pick(ext_id, pin, targets, args.engine)
        except Unresolvable as err:
            visiting.discard(ext_id)
            if reason.startswith("pack-of:"):
                # Extension-pack members are optional for install; record and carry on.
                skipped.append((ext_id, reason, str(err)))
                print(f"WARN: skipping pack member {ext_id}: {err}", file=sys.stderr)
                return
            raise SystemExit(f"ERROR ({reason}): {err}")
        reasons[ext_id] = reason
        e0 = entries[0]
        for dep in e0.get("dependencies", []):
            visit(f"{dep['namespace']}.{dep['extension']}".lower(), None, f"dependency-of:{ext_id}")
        # Record this extension before its pack members: members often depend on
        # the pack itself (ms-python.debugpy -> ms-python.python), and Open VSX
        # rejects a publish whose dependency is missing (HTTP 400).
        resolved[ext_id] = entries
        order.append(ext_id)
        visiting.discard(ext_id)
        plat = ",".join(e["targetPlatform"] for e in entries)
        print(f"resolved {ext_id}@{e0['version']} [{plat}] ({reason})")
        for b in e0.get("bundledExtensions", []):
            visit(f"{b['namespace']}.{b['extension']}".lower(), None, f"pack-of:{ext_id}")

    for ext_id, pin, reason in wanted:
        visit(ext_id, pin, reason)

    rows = []
    for ext_id in order:
        for e in resolved[ext_id]:
            url = e["files"]["download"]
            fname = urllib.parse.unquote(url.rsplit("/", 1)[1])
            dest = vsix_dir / fname
            if not dest.exists():
                data = get(url, binary=True)
                dest.write_bytes(data)
            digest = hashlib.sha256(dest.read_bytes()).hexdigest()
            sha_url = e["files"].get("sha256")
            if sha_url:
                published = get(sha_url, binary=True).decode().split()[0].strip().lower()
                if published != digest:
                    dest.unlink()
                    raise SystemExit(f"ERROR: sha256 mismatch for {fname}")
            rows.append({"id": ext_id, "version": e["version"], "target": e["targetPlatform"],
                         "file": fname, "sha256": digest, "bytes": dest.stat().st_size,
                         "engine": e.get("engines", {}).get("vscode", ""),
                         "verified_publisher": e.get("verified", False),
                         "reason": reasons[ext_id], "source_url": url})
            print(f"downloaded {fname} ({dest.stat().st_size // 1024} KiB) sha256 ok")

    with open(out / "manifest.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    with open(out / "skipped.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["id", "reason", "why"])
        w.writerows(skipped)
    with open(out / "SHA256SUMS", "w") as f:
        for r in rows:
            f.write(f"{r['sha256']}  vsix/{r['file']}\n")
    # Stale files from earlier runs would end up in the image; flag them.
    keep = {r["file"] for r in rows}
    stale = [p.name for p in vsix_dir.glob("*.vsix") if p.name not in keep]
    if stale:
        print(f"WARN: removing files not in this resolution: {stale}", file=sys.stderr)
        for s in stale:
            (vsix_dir / s).unlink()
    print(f"{len(rows)} files, {len(order)} extensions -> {out}/manifest.csv")


if __name__ == "__main__":
    main()
