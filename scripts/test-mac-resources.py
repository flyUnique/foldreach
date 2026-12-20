#!/usr/bin/env python3
"""Run two local, optimized peers. Only synthetic frames and numeric measurements are exchanged."""
import argparse
import asyncio
import json
import math
import os
import platform
import socket
import statistics
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
QA = ROOT / "scripts" / "qa"
LEVELS = {"smooth": 1280, "balanced": 1920, "sharp": 2560}


def build(tmp):
    subprocess.run(["swift", "build", "-c", "release", "--target", "ReachRTC",
                    "--disable-automatic-resolution"], cwd=ROOT, check=True)
    output = Path(subprocess.check_output(["swift", "build", "-c", "release", "--show-bin-path"],
                                          cwd=ROOT, text=True).strip())
    if not (output / "WebRTC.framework").is_dir():
        raise SystemExit("Missing the SwiftPM WebRTC framework.")
    swift = ["xcrun", "swiftc", "-swift-version", "6", "-O", "-whole-module-optimization",
             "-target", platform.machine() + "-apple-macosx14.0", "-parse-as-library"]
    # Compile the test beside the RTC implementation to access its internal
    # receiver track. There are no new interfaces or switches in the app.
    subprocess.run(swift + ["-emit-library", "-static", "-emit-module", "-module-name", "ReachCore",
                            "-emit-module-path", tmp / "ReachCore.swiftmodule", "-o", tmp / "libReachCore.a",
                            *sorted((ROOT / "Sources/ReachCore").glob("*.swift"))], cwd=ROOT, check=True)
    program = tmp / "MacResources"
    subprocess.run(swift + ["-I", tmp, "-L", tmp, "-lReachCore", "-F", output, "-framework", "WebRTC",
                            "-Xlinker", "-rpath", "-Xlinker", output, "-import-objc-header", QA / "MacResources.h",
                            *sorted((ROOT / "Sources/ReachRTC").glob("*.swift")), QA / "MacResources.swift",
                            "-o", program], cwd=ROOT, check=True)
    return program


def page_delays(sent, decoded, changes):
    """One elapsed time in nanoseconds per layout. Keep None where no frame arrived in time."""
    stamps = dict(sent)
    delays = []
    for i, first in enumerate(changes):
        end = changes[i + 1] if i + 1 < len(changes) else math.inf
        deadline = stamps.get(end, math.inf)
        shown = min((t for n, t in decoded if first <= n < end and stamps.get(n, math.inf) <= t < deadline),
                    default=None)
        delays.append(shown - stamps[first] if shown is not None else None)
    return delays


def summarize(host, viewer):
    result = {}
    for role, doc in (("host", host), ("viewer", viewer)):
        samples = doc["points"][-17:]
        first, last = samples[0], samples[-1]
        elapsed = (last["t"] - first["t"]) / 1e9
        if len(samples) != 17 or elapsed <= 0:
            raise ValueError("Missing stable resource window")
        result[role + "_cpu"] = 100 * (last["cpu"] - first["cpu"]) / elapsed
        result[role + "_mib"] = statistics.median(r["memory"] for r in samples)
        if role == "viewer":
            edges = [p["edge"] for p in samples if p.get("edge", 0) > 0]
            if edges:
                first_edge = next(p["edge"] for p in doc["points"] if p.get("edge", 0) > 0)
                result.update(first_edge=first_edge, min_edge=min(edges), last_edge=edges[-1])
        if role == "host":
            result.update(codec=last["codec"], efficient=last["efficient"],
                          video_mbps=(last["bytes"] - first["bytes"]) * 8e-6 / elapsed)
    sent = dict(host["frames"])
    begin, end = viewer["points"][-17]["t"], viewer["points"][-1]["t"]
    decoded = [(n, t) for n, t in viewer["frames"] if begin <= t < end]
    latencies = sorted((t - sent[n]) / 1e6 for n, t in decoded if n in sent and t >= sent[n])
    if not latencies or not result["codec"] or result["video_mbps"] <= 0:
        raise ValueError("No usable decoded frames or sender statistics")
    result.update(frames=len(decoded), matches=len(latencies), decoded_fps=1e9 * len(decoded) / (end - begin),
                  first_ms=(viewer["frames"][0][1] - host["start"]) / 1e6,
                  p50_ms=statistics.median(latencies), p95_ms=latencies[math.ceil(.95 * len(latencies)) - 1])
    intervals = [(b[1] - a[1]) / 1e6 for a, b in zip(decoded, decoded[1:])]
    result.update(peak_ms=max(latencies), max_gap_ms=max(intervals, default=None))
    # Keep cold-start stalls visible even when a later timing window is smooth.
    all_frames = viewer["frames"]
    full_latencies = sorted((t - sent[n]) / 1e6 for n, t in all_frames if n in sent and t >= sent[n])
    full_gaps = ((b[1] - a[1]) / 1e6 for a, b in zip(all_frames, all_frames[1:]))
    result.update(full_peak_ms=max(full_latencies), full_max_gap_ms=max(full_gaps, default=None),
                  full_p95_ms=full_latencies[math.ceil(.95 * len(full_latencies)) - 1])
    if host.get("changes"):
        slots = page_delays(host["frames"], viewer["frames"], host["changes"])
        if len(slots) != 11:
            raise ValueError("Incomplete synthetic page changes")
        matched = [d for d in slots if d is not None]
        result.update(switches=len(matched), missed=len(slots) - len(matched),
                      switch_p50_ms=statistics.median(matched) / 1e6 if matched else None,
                      switch_max_ms=max(matched) / 1e6 if matched else None,
                      switch_ms=[round(d / 1e6, 2) if d is not None else None for d in slots])
    return {k: round(v, 2) if isinstance(v, float) else v for k, v in result.items()}


def measure(program, level, scene, secret=None):
    environment = os.environ.copy()
    environment.pop("FOLDREACH_TEST_TURN", None)
    if secret:
        environment["FOLDREACH_TEST_TURN"] = secret
    children = []
    try:
        sender, receiver = socket.socketpair()
        with sender, receiver:
            for role, link in (("host", sender), ("viewer", receiver)):
                out = program.parent / f"{level}-{scene}-{role}.json"
                child = subprocess.Popen([program, role, level, scene, str(link.fileno()), out],
                                         pass_fds=(link.fileno(),), env=environment, stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                children.append((child, out))
        for role, (child, _) in zip(("host", "viewer"), children):
            try:
                status = child.wait(timeout=55)
            except subprocess.TimeoutExpired:
                raise SystemExit(f"Timed out waiting for {role} in {level}/{scene}.") from None
            if status:
                raise SystemExit(f"Local media test failed for {level}/{scene}, {role} exit {status}.")
        metrics = summarize(*(json.loads(out.read_bytes()) for _, out in children))
        print("SAMPLE", json.dumps(dict(width=LEVELS.get(level, 1920), scene=scene, profile=level,
                                       path="relay" if secret else "direct", **metrics)), flush=True)
        if scene == "pages" and metrics.get("missed") != 0:
            raise SystemExit("One or more page layouts never reached the decoder.")
    finally:
        for child, _ in children:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    scenes = parser.add_mutually_exclusive_group()
    scenes.add_argument("--still", action="store_true", help="Keep only the synthetic frame marker moving")
    scenes.add_argument("--pages", action="store_true", help="Alternate two synthetic layouts every two seconds")
    parser.add_argument("--weak", type=int, metavar="KBPS", help="Force a loopback TURN relay at 1000–50000 kbps")
    parser.add_argument("--delay-ms", type=int, help="Fixed delay on each relay leg in ms (default 13, range 0–200)")
    parser.add_argument("--jitter", action="store_true", help="Add 0–35ms variation and 0.2%% seeded loss")
    parser.add_argument("--then", type=int, metavar="KBPS", help="Change the TURN budget 10 seconds after the first packet")
    args = parser.parse_args(argv)
    if any(rate is not None and not 1000 <= rate <= 50000 for rate in (args.weak, args.then)):
        parser.error("--weak and --then require 1000 to 50000 kbps")
    if (args.jitter or args.then is not None or args.delay_ms is not None) and args.weak is None:
        parser.error("--jitter, --then and --delay-ms require --weak")
    if args.delay_ms is None:
        args.delay_ms = 13
    elif not 0 <= args.delay_ms <= 200:
        parser.error("--delay-ms requires 0 to 200 ms")
    return args


def main():
    args = parse_args()
    if platform.system() != "Darwin":
        raise SystemExit("This benchmark requires macOS.")
    with tempfile.TemporaryDirectory(prefix="foldreach-bench-") as work:
        program = build(Path(work))
        if args.weak is not None:
            from qa.mac_relay import exercise
            scenes = ["still"] if args.still else ["pages"] if args.pages else ["fast", "pages"]
            asyncio.run(exercise(measure, program, args.weak, args.jitter, scenes,
                                 following=args.then, delay_ms=args.delay_ms))
            return
        if args.still:
            measure(program, "auto", "still")
            return
        if args.pages:
            for level in ("balanced", "sharp"):
                measure(program, level, "pages")
            return
        for level in LEVELS:
            measure(program, level, "scroll")
        measure(program, "balanced", "fast")


if __name__ == "__main__":
    main()
