"""Batch render score pieces into a resumable private M4A library."""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import awc_score as score

def safe(value):
    return re.sub(r"[^\w .-]", "_", str(value)).strip(" .")[:100] or "Untitled"

def write_catalog(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--archive", default="/game/audio.rpf")
    p.add_argument("--output", default="/score")
    p.add_argument("--bitrate", choices=["128k","192k","256k","320k"], default="256k")
    args = p.parse_args()
    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=True)
    ffmpeg = score.find_ffmpeg()
    if not ffmpeg:
        raise RuntimeError("FFmpeg required")
    st = os.stat(args.archive)
    signature = [st.st_size, st.st_mtime_ns, score.VERSION, args.bitrate]
    catalog = out / "catalog.json"
    data = {"source": signature, "tracks": {}}
    if catalog.exists():
        data = json.loads(catalog.read_text())
        if data["source"] != signature:
            raise RuntimeError("Archive or bitrate changed; choose a new output directory")
    print("Scanning score archive...", flush=True)
    pieces = score.load(args.archive)
    print(f"Found {len(pieces)} pieces", flush=True)
    failures = 0
    groups = dict(openworld="Open World", mission="Missions", compound="Compounds", activity="Activities", places="Places")
    for i, piece in enumerate(pieces, 1):
        ident = hashlib.sha256(json.dumps(piece, sort_keys=True).encode()).hexdigest()[:24]
        title = piece["title"]
        group = groups.get(piece["group"], "Other")
        sub = piece.get("sub", "")
        rel = Path(group) / safe(sub) / (safe(title) + "-" + ident + ".m4a")
        dst = out / rel
        if ident in data["tracks"] and dst.is_file() and dst.stat().st_size > 0:
            print(f"[{i}/{len(pieces)}] Skip {title}", flush=True)
            continue
        print(f"[{i}/{len(pieces)}] Render {title}", flush=True)
        try:
            duration = score.render(args.archive, piece, str(dst), ffmpeg=ffmpeg, bitrate=args.bitrate, tags={"title":title,"album":sub,"genre":group})
            data["tracks"][ident] = {"id":ident,"title":title,"category":group,"collection":sub,"duration":duration,"file":rel.as_posix()}
            write_catalog(catalog, data)
        except Exception as exc:
            failures += 1
            print(f"FAILED {title}: {exc}", flush=True)
    print(f"Complete: {len(data['tracks'])} saved, {failures} failed", flush=True)
    return bool(failures)

if __name__ == "__main__":
    raise SystemExit(main())
