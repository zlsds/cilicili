#!/usr/bin/env python3
"""Automated physical iPhone/iPad MPV playback benchmark runner.

Launches Cilicili wirelessly via devicectl with --start-bvid and --diag-auto-rates,
waits for event=autoBench phase=done, pulls Documents/player-diagnostics.log, and
prints a compact Markdown summary table of all mpvDiagV2 windows for that run.
"""
import argparse
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEVICES = {
    "iphone": "00008150-000535282620401C",
    "ipad": "00008132-000A09EE1A8B801C",
}
BUNDLE_ID = "app.cilicili.personal"
KV_RE = re.compile(r"(\w+)=([^\s]+)")


def run(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, text=True, capture_output=True, check=check)


def pull_log(udid: str, dest: Path) -> str:
    res = run([
        "xcrun", "devicectl", "device", "copy", "from",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", BUNDLE_ID,
        "--source", "Documents/player-diagnostics.log",
        "--destination", str(dest),
    ], check=False)
    if res.returncode != 0 or not dest.exists():
        return ""
    return dest.read_text(encoding="utf-8", errors="replace")


def parse_kv(line: str) -> dict[str, str]:
    return dict(KV_RE.findall(line))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--device", required=True, help="iphone, ipad, or UDID")
    ap.add_argument("--bvid", required=True)
    ap.add_argument("--rates", default="1:4,2:6,3:12,2:5,1:4")
    ap.add_argument("--seek", type=float, default=30.0)
    ap.add_argument("--timeout", type=int, default=95)
    ap.add_argument("--save", type=Path, default=None)
    args = ap.parse_args()

    udid = DEVICES.get(args.device.lower(), args.device)
    tag = f"{args.device.lower()}-{args.bvid}-{int(time.time())}"
    total_s = sum(float(p.split(":")[1]) for p in args.rates.split(","))

    print(f"[bench] device={args.device} ({udid}) bvid={args.bvid} rates={args.rates} seek={args.seek}s tag={tag}")
    launch_cmd = [
        "xcrun", "devicectl", "device", "process", "launch",
        "--terminate-existing",
        "--device", udid,
        BUNDLE_ID,
        "--",
        "--start-bvid", args.bvid,
        "-cc.bili.playback.performanceOverlayEnabled.v1", "YES",
        "--diag-auto-rates", args.rates,
        "--diag-auto-seek", str(args.seek),
        "--diag-auto-tag", tag,
    ]
    res = run(launch_cmd, check=False)
    if res.returncode != 0:
        print(f"[bench] launch FAILED ({res.returncode}):\n{res.stdout}\n{res.stderr}", file=sys.stderr)
        return 1
    print(f"[bench] launched; expecting ~{total_s + 6:.0f}s to complete")

    with tempfile.TemporaryDirectory() as td:
        log_path = Path(td) / "player-diagnostics.log"
        deadline = time.time() + args.timeout
        # Sleep most of the run duration before polling to minimize device I/O.
        time.sleep(min(max(total_s, 10.0), 30.0))
        content = ""
        done_marker = f"event=autoBench tag={tag} phase=done"
        start_marker = f"event=autoBench tag={tag} phase=start"
        while time.time() < deadline:
            content = pull_log(udid, log_path)
            if done_marker in content:
                break
            time.sleep(4.0)

        if args.save:
            args.save.parent.mkdir(parents=True, exist_ok=True)
            args.save.write_text(content, encoding="utf-8")

        lines = content.splitlines()
        start_idx = next((i for i, l in enumerate(lines) if start_marker in l), None)
        if start_idx is None:
            print(f"[bench] WARN: start marker not found for tag={tag} (screen locked or launch interrupted?)", file=sys.stderr)
            for l in lines[-20:]:
                print("  " + l)
            return 2
        end_idx = next((i for i in range(start_idx, len(lines)) if done_marker in lines[i]), len(lines) - 1)
        finished = done_marker in lines[end_idx]
        window_lines = lines[max(0, start_idx - 25):end_idx + 1]

        print(f"[bench] status={'DONE' if finished else 'TIMEOUT'} lines={end_idx - start_idx + 1}")
        for l in window_lines:
            if "mpvLoad" in l or "event=mpvDiagV2Header" in l or "event=autoBench" in l:
                print("  " + l)

        print("\n| seg | rate | winMs | fps | p50 | p95 | max | ge40/ge60 | voD | decD | estVf | avsync | fd | latch | draw | therm |")
        print("|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|---|")
        for l in window_lines:
            if "event=mpvDiagV2 " not in l:
                continue
            kv = parse_kv(l)
            latch = f"{kv.get('nonrefLatch','-')}/{kv.get('nonrefScore','-')}"
            print(
                f"| {kv.get('seg','?')} | {kv.get('segRate','?')} | {kv.get('winMs','?')} | "
                f"**{kv.get('presFps','?')}** | {kv.get('p50Ms','?')} | {kv.get('p95Ms','?')} | {kv.get('maxMs','?')} | "
                f"{kv.get('ge40','?')}/{kv.get('ge60','?')} | {kv.get('voDropD','?')} | {kv.get('decDropD','?')} | "
                f"{kv.get('estVfFps','?')} | {kv.get('avsyncMs','?')} | {kv.get('framedrop','?')} | {latch} | "
                f"{kv.get('drawableW','?')}x{kv.get('drawableH','?')} | {kv.get('thermal','?')} |"
            )
    return 0 if finished else 3


if __name__ == "__main__":
    raise SystemExit(main())
