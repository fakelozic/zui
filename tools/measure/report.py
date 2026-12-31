"""Run ZUI in fresh processes. Standard library only. Times are microseconds."""
import argparse
import csv
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

CPU = "unchanged partial click motion scroll full resize text icons pictures shadows blur".split()
# Not in the default suite: `long` is what `scroll` costs when all rows are built.
MORE = CPU + ["long"]
SMALL = (480, 460)
# Compositors nobody sees, in examples/sandbox.sh.
PRIVATE = ("mutter", "kwin", "ryo-cage")
LIVE = (*PRIVATE, "desktop")
# What happens in a live window: a click right after each picture, one at any moment, or a list that is dragged.
DO = {"click": "live", "anytime": "anytime", "drag": "drag"}
# A frame that takes longer than one refresh is seen as a stutter.
SCREENS = (60, 120, 144)
PROCESS = "user_cpu_us system_cpu_us peak_rss_kib rss_kib private_anon_kib minor_faults major_faults voluntary_switches involuntary_switches".split()
SCHEMA = 1


def stats(values):
    a = sorted(values)
    def pct(p):
        return a[math.ceil(p * len(a)) - 1]
    return dict(n=len(a), min=a[0], mean=round(statistics.mean(a), 3),
                p50=pct(.5), p95=pct(.95), p99=pct(.99), max=a[-1])


def summarize(rows):
    keys = sorted(set().union(*rows) - {"sample", "offset_us", "work_start_us"})
    return {key: stats([r[key] for r in rows if key in r]) for key in keys}


def command(*args):
    try:
        return subprocess.check_output(args, stderr=subprocess.DEVNULL, text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        return None


def invoke(exe, scene, scale, count, hz, size=SMALL, do="click"):
    args = [str(exe), DO[do] if scene in LIVE else scene, str(count), str(scale), *map(str, size)]
    Path(".zig-cache").mkdir(exist_ok=True)  # missing when the build cache is elsewhere
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        env = os.environ.copy()
        if scene in PRIVATE:
            shutil.copy2(exe, Path(tmp) / "probe")
            # Start the timer inside the sandbox, after the compositor has started.
            env["ZUI_MUTTER_MONITOR"] = f"{max(1280, size[0])}x{max(800, size[1])}@{hz}"
            # As they draw on a real desktop. KWin says when a picture was shown only with the card.
            env["CARD"] = "0" if scene == "mutter" else "1"
            launcher = ("import subprocess,sys,time; sys.exit(subprocess.call("
                        "sys.argv[1:]+[str(time.monotonic_ns()//1000)]))")
            args = ["sh", "examples/sandbox.sh", scene, tmp, "python3", "-c",
                    launcher, "/out/probe", *args[1:]]
        else:
            args.append(str(time.monotonic_ns() // 1000))
        p = subprocess.run(args, capture_output=True, text=True, env=env,
                           timeout=40 + count / 10)
        if p.returncode:
            raise RuntimeError(p.stderr.strip()[-1200:] or f"exit {p.returncode}")
        rows = [json.loads(line) for line in p.stdout.splitlines()]
    if [r["sample"] for r in rows] != list(range(count)):
        raise ValueError("Incomplete frame stream")
    if (scene in LIVE and do != "drag" or scene == "click") and rows[-1]["click_count"] != count - 1:
        raise ValueError("Lost input")
    if scene == "unchanged" and any(r["damage_pixels"] for r in rows[1:]):
        raise ValueError("Unchanged frame caused damage")
    for r in rows:
        if "first_row_us" in r and r["first_row_us"] > r["pixels_ready_us"]:
            raise ValueError("Reversed CPU stamps")
        if "discarded" in r and r["discarded"] and "presented_us" in r:
            raise ValueError("Discarded frame counted as presented")
    first = rows[0]
    for key in ("first_row", "first_paint", "pixels_ready", "committed",
                "callback", "first_presented", "gpu_ready"):
        if key + "_us" in first:
            first["launch_to_" + key + "_us"] = round(
                first["launch_to_main_us"] + first[key + "_us"], 3)
    return rows


def measure(a, scene, scale, raw, size=SMALL, do="click"):
    startup, steady, resources = [], [], []
    for repeat in range(a.runs):
        rows = invoke(a.exe, scene, scale, a.frames + a.warmup + 1, a.hz, size, do)
        for row in rows:
            index = row["sample"]
            part = "first" if not index else "warmup" if index <= a.warmup else "steady"
            raw.write(json.dumps(dict(scene=scene, scale=scale, size=size, do=do, run=repeat, part=part, **row)) + "\n")
        raw.flush()
        resources.append({k: rows[-1].pop(k) for k in PROCESS if k in rows[-1]})
        startup.append(rows[0])
        steady.extend(rows[a.warmup + 1:])
    work = [s["work_us"] for s in steady]
    result = dict(first=summarize(startup), steady=summarize(steady),
                  process=summarize(resources), detail=startup[0]["detail"],
                  budget_us=round(1e6 / a.hz, 3),
                  over_budget=sum(t > 1e6 / a.hz for t in work),
                  late={str(hz): sum(t > 1e6 / hz for t in work) for hz in SCREENS})
    if scene in LIVE:
        result["presentation"] = dict(
            missing=sum("presented_us" not in r and not r.get("discarded") for r in steady),
            timed=sum("presented_us" in r for r in steady),
            discarded=sum(r.get("discarded", 0) for r in steady),
            gaps_over_1_5_periods=sum(r["presentation_gap_us"] > 1.5*r["refresh_period_us"]
                                      for r in steady if "presentation_gap_us" in r and "refresh_period_us" in r),
            gaps_with_period=sum("presentation_gap_us" in r and "refresh_period_us" in r for r in steady))
    return result


def compare(current, base, limit):
    if base.get("errors"):
        raise ValueError("Baseline contains failed cases")
    if base.get("schema") != SCHEMA:
        raise ValueError("Different report schema")
    for k in ("hz", "warmup", "frames", "runs", "optimize", "cpu", "cpus", "zig"):
        if base["config"][k] != current["config"][k]:
            raise ValueError(f"Comparison requires matching {k}")
    deltas = {}
    failures = []
    for label, new in current["cases"].items():
        old = base["cases"].get(label)
        if not old or new["detail"] != old["detail"]:
            raise ValueError(f"Missing or incompatible baseline for {label}")
        for group in ("first", "steady", "process"):
            for key, before in old[group].items():
                after = new[group].get(key)
                for q in ("p50", "p95", "p99"):
                    name = ".".join([label, group, key, q])
                    if after is None:
                        deltas[name] = {"missing": True}
                    else:
                        pct = (after[q]/before[q]-1)*100 if before[q] else None
                        deltas[name] = dict(before=before[q], after=after[q],
                                            percent=round(pct, 3) if pct is not None else None)
                        if (limit is not None and group == "steady" and key == "work_us"
                                and q == "p95" and after[q] > before[q]*(1+limit/100)):
                            failures.append(name)
    return deltas, failures


def save(out, data):
    (out / "summary.json").write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
    with (out / "metrics.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        cols = ["n", "min", "mean", "p50", "p95", "p99", "max"]
        writer.writerow(["case", "group", "metric", *cols])
        for name, case in data["cases"].items():
            for group in ("first", "steady", "process"):
                for key, values in case[group].items():
                    writer.writerow([name, group, key, *(values[k] for k in cols)])


def trace(out):
    """Perfetto-compatible Trace Event JSON. Only use measured offsets, never sums of nested spans."""
    ids = {}
    with (out / "frames.jsonl").open() as src, (out / "trace.json").open("w") as dest:
        dest.write("[")
        for line in src:
            row = json.loads(line)
            key = (row["scene"], row["scale"], "x".join(map(str, row["size"])), row["do"], row["run"])
            if key not in ids:
                if ids:
                    dest.write(",")
                ids[key] = len(ids) + 1
                json.dump(dict(name="process_name", ph="M", pid=ids[key], tid=0,
                               args={"name": "%s @%d %s %s run %d" % key}), dest)
            def emit(**event):
                dest.write(",")
                json.dump(dict(pid=ids[key], args={"sample": row["sample"]}, **event), dest)
            origin = row["offset_us"]
            emit(name="work", ph="X", tid=1, ts=origin + row["work_start_us"], dur=row["work_us"])
            for field in ("configure", "first_row", "first_paint", "pixels_ready",
                          "committed", "last_bare_commit", "gpu_ready", "callback", "presented", "feedback"):
                if field + "_us" in row:
                    emit(name=field, ph="i", s="t", tid=2, ts=origin + row[field + "_us"])
        dest.write("]\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--cases", default=",".join(CPU), help="Comma-separated scenes, including gpu, mutter, kwin, ryo-cage or desktop")
    parser.add_argument("--all", action="store_true", help="All CPU scenes, GPU and private Mutter")
    parser.add_argument("--scales", default="120", help="Units per 120, e.g. 120,150,240")
    parser.add_argument("--sizes", default="480x460", help="Of the window, e.g. 480x460,1920x1080. At scale 240 the second is 4K")
    parser.add_argument("--do", default="click", help="In a live window: click, anytime, drag")
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--startup-only", action="store_true",
                        help="One sample per fresh process, with no follow-up input or warm-up")
    parser.add_argument("--warmup", type=int, default=20)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--hz", type=int, default=60)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--compare", type=Path, help="Previous summary.json")
    parser.add_argument("--fail-over", type=float, help="Fail for steady p95 work regression above this percent")
    parser.add_argument("--trace", action="store_true", help="Write a Perfetto-compatible timeline")
    parser.add_argument("--require-presentation", action="store_true")
    a = parser.parse_args()
    a.exe = a.exe.resolve()
    scenes = CPU + ["gpu", "mutter"] if a.all else list(dict.fromkeys(a.cases.split(",")))
    try:
        scales = list(dict.fromkeys(int(i) for i in a.scales.split(",")))
    except ValueError:
        parser.error("Expected integer scales")
    try:
        sizes = list(dict.fromkeys(tuple(int(n) for n in s.split("x")) for s in a.sizes.split(",")))
        ok = all(480 <= w <= 4096 and 460 <= h <= 4096 for w, h in sizes)
    except ValueError:
        ok = False
    if not ok:
        parser.error("Use sizes from 480x460 to 4096x4096")
    does = list(dict.fromkeys(a.do.split(",")))
    if any(s not in MORE + ["gpu", *LIVE] for s in scenes) or any(d not in DO for d in does):
        parser.error("Unknown case")
    if (not all(120 <= i <= 240 for i in scales) or min(a.frames, a.runs, a.hz) < 1
            or a.warmup < 0 or a.frames+a.warmup >= 10000):
        parser.error("Use scale 120..240 and 1..9999 frames including warmup")
    if a.startup_only:
        if a.fail_over is not None:
            parser.error("--fail-over measures steady work and cannot be used with --startup-only")
        a.frames = a.warmup = 0
    if a.fail_over is not None and (not a.compare or not math.isfinite(a.fail_over) or a.fail_over < 0):
        parser.error("--fail-over needs --compare and a nonnegative percentage")
    if a.require_presentation and not set(LIVE).intersection(scenes):
        parser.error("Include a live compositor to require presentation")
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    out = a.out or Path("zig-out/measure") / stamp
    if out.exists():
        parser.error(f"Output already exists {out}")
    out.mkdir(parents=True, exist_ok=False)
    print(f"Saving {out.resolve()}", flush=True)
    data = dict(schema=SCHEMA, created_utc=stamp, cases={}, errors={}, config=dict(
        frames=a.frames, warmup=a.warmup, runs=a.runs, hz=a.hz,
        optimize=command(str(a.exe), "mode"), zig=command("zig", "version"),
        commit=command("git", "rev-parse", "HEAD"), dirty=bool(command("git","status","--porcelain")),
        binary_sha256=hashlib.sha256(a.exe.read_bytes()).hexdigest(),
        binary_bytes=a.exe.stat().st_size, host=platform.platform(),
        cpu=next((v.split(":", 1)[1].strip() for v in Path("/proc/cpuinfo").read_text().splitlines()
                  if v.startswith("model name")), platform.machine()), cpus=sorted(os.sched_getaffinity(0))))
    print("First-sample work only. No simulated clicks." if a.startup_only else "Steady work. Launch columns use first samples.")
    print("Scene                          work p50      p95      p99      max   first CPU row   first presented   (µs)")
    cases = [(scene, scale, size, do) for scene in scenes for scale in (scales if scene in MORE else [120])
             for size in (sizes if scene not in ("gpu", "blur") else [SMALL]) for do in (does if scene in LIVE else ["click"])]
    with (out / "frames.jsonl").open("w") as raw:
        for scene, scale, size, do in cases:
            # The plain names are those of older reports, so that they can be compared.
            name = "-".join([f"{scene}@{scale}" if scene in MORE else scene,
                             *([do] if do != "click" else []), *(["%dx%d" % size] if size != SMALL else [])])
            try:
                case = measure(a, scene, scale, raw, size, do)
                data["cases"][name] = case
                w = case["first" if a.startup_only else "steady"]["work_us"]
                def first(k):
                    return case["first"].get(k, {}).get("p50", "—")
                print(f"{name:28} {w['p50']:9.2f} {w['p95']:8.2f} {w['p99']:8.2f} {w['max']:8.2f}"
                      f" {first('launch_to_first_row_us'):>14} {first('launch_to_first_presented_us'):>17}", flush=True)
                if scene in LIVE and case["first"].get("first_presented_us", {}).get("n", 0) < a.runs:
                    print(f"{name} — some launches have no confirmed presentation. "
                          "See first.discarded, first.feedback_timeout and first.clock_id.")
                if scene in LIVE and a.require_presentation and (
                        case["presentation"]["timed"] != a.runs*a.frames or
                        case["first"].get("first_presented_us", {}).get("n") != a.runs):
                    data["errors"][name] = "Incomplete presentation times"
            except (OSError, subprocess.TimeoutExpired, ValueError, RuntimeError, KeyError) as e:
                data["errors"][name] = str(e)
                print(f"{name} failed — {e}", file=sys.stderr)
    save(out, data)
    if a.trace:
        trace(out)
    if a.compare:
        try:
            deltas, failures = compare(data, json.loads(a.compare.read_text()), a.fail_over)
        except (OSError, KeyError, ValueError) as e:
            parser.error(str(e))
        (out / "comparison.json").write_text(json.dumps(dict(deltas=deltas, failed=failures), indent=2)+"\n")
        if failures:
            print("Over threshold", *failures, file=sys.stderr)
            return 1
    if data["errors"]:
        print(data["errors"], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
