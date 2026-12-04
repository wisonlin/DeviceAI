"""Resumable, checksum-verified range downloads of original public HF weights.

Uses the normal Hugging Face cache, preserving any existing contiguous download.
No model conversion or model-specific transformations are performed here.
"""
import argparse
import concurrent.futures
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import threading
import time
import requests
from huggingface_hub import HfApi, get_hf_file_metadata, hf_hub_url, hf_hub_download

CHUNK = 32 * 1024 * 1024

def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for data in iter(lambda: f.read(8 * 1024 * 1024), b""): h.update(data)
    return h.hexdigest()

def download(repo, revision, name, workers, repo_type=None):
    meta = get_hf_file_metadata(hf_hub_url(repo, name, revision=revision, repo_type=repo_type))
    if meta.size < CHUNK:
        return hf_hub_download(repo, name, revision=revision, repo_type=repo_type)
    cache = Path.home() / ".cache/huggingface/hub" / (("datasets--" if repo_type == "dataset" else "models--") + repo.replace("/", "--"))
    blob = cache / "blobs" / meta.etag
    blob.parent.mkdir(parents=True, exist_ok=True)
    target = cache / "snapshots" / revision / name
    if blob.exists() and (blob.stat().st_size != meta.size or len(meta.etag) != 64 or sha256(blob) != meta.etag):
        raise RuntimeError(f"Existing checkpoint checksum failed: {name}")
    if not blob.exists():
        partial = blob.with_name(blob.name + ".incomplete")
        ranged = blob.with_name(blob.name + ".ranges.incomplete")
        state_file = blob.with_name(blob.name + ".ranges.json")
        if state_file.exists():
            state = json.loads(state_file.read_text())
        else:
            offset = partial.stat().st_size if partial.exists() else 0
            if offset > meta.size: raise RuntimeError("Invalid partial download size")
            state = {"prefix": offset, "size": meta.size, "done": []}
            if partial.exists(): partial.rename(ranged)
            else: ranged.touch()
            state_file.write_text(json.dumps(state))
        fd = os.open(ranged, os.O_RDWR)
        os.ftruncate(fd, meta.size)
        lock = threading.Lock()
        completed = set(state["done"])
        ranges = [(start, min(start + CHUNK, meta.size) - 1) for start in range(state["prefix"], meta.size, CHUNK)]
        start_time = time.monotonic()
        def part(bounds):
            begin, end = bounds
            if begin in completed: return
            for attempt in range(5):
                try:
                    # Keep 32 MiB checkpoint records, but use smaller HTTP ranges
                    # so a slow connection does not exceed the proxy's lifetime.
                    with requests.Session() as session:
                        for sub_begin in range(begin, end + 1, 8 * 1024 * 1024):
                            sub_end = min(end, sub_begin + 8 * 1024 * 1024 - 1)
                            with session.get(meta.location, headers={"Range": f"bytes={sub_begin}-{sub_end}"},
                                             stream=True, timeout=(30, 90)) as response:
                                response.raise_for_status()
                                expected = f"bytes {sub_begin}-{sub_end}/{meta.size}"
                                if response.status_code != 206 or response.headers.get("Content-Range") != expected:
                                    raise RuntimeError("Server did not honor the requested range")
                                position = sub_begin
                                for data in response.iter_content(1024 * 1024):
                                    if position + len(data) > sub_end + 1: raise RuntimeError("Oversized response")
                                    written = os.pwrite(fd, data, position)
                                    if written != len(data): raise RuntimeError("Short filesystem write")
                                    position += written
                                if position != sub_end + 1: raise RuntimeError("Incomplete range")
                    with lock:
                        os.fsync(fd)
                        completed.add(begin)
                        state["done"] = sorted(completed)
                        temp = state_file.with_suffix(".tmp")
                        temp.write_text(json.dumps(state)); temp.replace(state_file)
                        if len(completed) % 8 == 0 or len(completed) == len(ranges):
                            amount = state["prefix"] + sum(min(CHUNK, meta.size - x) for x in completed)
                            print(f"{name}: {amount / 1e9:.2f}/{meta.size / 1e9:.2f} GB, {time.monotonic()-start_time:.0f}s", flush=True)
                    return
                except Exception as error:
                    if attempt == 4: raise
                    # Avoid printing signed CDN links from network exceptions.
                    print(f"{name}: retry range {begin}, {type(error).__name__}", flush=True)
                    time.sleep(min(2 ** attempt, 16))
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                list(pool.map(part, ranges))
        finally: os.close(fd)
        if len(meta.etag) != 64 or sha256(ranged) != meta.etag:
            raise RuntimeError(f"Checksum failed: {name}")
        ranged.replace(blob); state_file.unlink()
    target.parent.mkdir(parents=True, exist_ok=True)
    if not target.exists(): target.symlink_to(os.path.relpath(blob, target.parent))
    print(f"VERIFIED: {name}", flush=True)
    return str(target)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("repo")
    parser.add_argument("--revision", required=True)
    parser.add_argument("--pattern", action="append", required=True)
    parser.add_argument("--report", required=True)
    parser.add_argument("--workers", type=int, default=12)
    args = parser.parse_args()
    info = HfApi().model_info(args.repo, revision=args.revision)
    names = [x.rfilename for x in info.siblings if any(fnmatch.fnmatch(x.rfilename, p) for p in args.pattern)]
    if not names: raise RuntimeError("No matching weights")
    # One file at a time with concurrent ranges; avoids dozens of open downloads.
    for name in names: download(args.repo, info.sha, name, args.workers)
    snapshot = Path.home()/".cache/huggingface/hub"/("models--"+args.repo.replace("/", "--"))/"snapshots"/info.sha
    Path(args.report).write_text(json.dumps({"repository": args.repo, "path": str(snapshot), "revision": info.sha}, indent=2))
    print(f"READY: {snapshot}", flush=True)

if __name__ == "__main__": main()
