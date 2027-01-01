#!/usr/bin/env python3
"""How much of the work is the engine's and how much the UI's, for what a person does: scrolling, clicking, writing.

    zig build measure-bin -Doptimize=ReleaseSafe -Dmeasure-detail=false -p DIR
    python3 tools/measure/halves.py DIR/bin/zui-measure [DIR2/bin/zui-measure] [--cases scroll,click] [--top 12]

It counts instructions with `perf` and looks up, for one in some hundred thousand, in which file of zui it was. Nothing in zui is
changed for it and no clock is read, so short pieces of work are not made longer by measuring them. With two programs it shows
both, for before and after a change. Needs `perf` and `addr2line`, and no rights beyond an ordinary user's.
"""

import argparse
import collections
import os
import re
import subprocess
import sys
import tempfile

ENGINE = ("draw", "text", "icon", "gpu")
UI = ("ui", "parts", "motion")
WINDOW = ("run", "surface", "input", "wl", "dbus", "os")
# Where pixels are made. Outside them the engine measures words for the layout, or keeps and compares the drawing orders.
PAINTS = r"/src/draw/(replay|canvas|shift)\.zig$"
# What a sample can belong to, in the order it is shown.
KINDS = ("UI", "engine: words measured", "engine: orders", "engine: painting", "window", "the test")


def half_of(path):
    """The layer and the file inside zui, or None for std, libc and what has no name."""
    m = re.search(r"/src/(\w+)/([\w/]+\.zig)$", path)
    if m and m[1] in ENGINE + UI + WINDOW:
        # The harness stands in for the window.
        return ("test", "harness") if m[2] == "testing.zig" else (m[1], m[1] + "/" + m[2])
    return ("test", "measure") if "/tools/measure/" in path else None


def kind_of(stack):
    """`stack` is (function, path) from the inside out. Code of std and libc counts for who called it."""
    for i, (name, path) in enumerate(stack):
        found = half_of(path)
        if not found:
            continue
        layer, file = found
        where = f"{file} {name.rsplit('.', 1)[-1]}"
        if layer in UI:
            return "UI", where
        if layer in WINDOW:
            return "window", where
        if layer == "test":
            return "the test", where
        if any(re.search(PAINTS, p) for _, p in stack[i:]):
            return "engine: painting", where
        # Who asked for it says more than which part of the pen it was.
        asked = next((f"{f[1]} {n.rsplit('.', 1)[-1]}" for n, p in stack[i:] if (f := half_of(p)) and f[0] in UI + ("test",)), None)
        return ("engine: words measured" if layer == "text" else "engine: orders"), (f"{where}, for {asked}" if asked else where)
    return None, None


def names(program, addresses):
    """For each address the functions it is in, inlined ones first."""
    out = subprocess.run(["addr2line", "-a", "-f", "-i", "-e", program], input="\n".join(hex(a) for a in addresses),
                         capture_output=True, text=True, check=True).stdout.splitlines()
    got, now, i = {}, None, 0
    while i < len(out):
        if out[i].startswith("0x"):
            now = got.setdefault(int(out[i], 16), [])
            i += 1
        else:
            now.append((out[i], os.path.normpath(out[i + 1].rsplit(":", 1)[0])))
            i += 2
    return got


def stacks(program, case, frames, a):
    """One list of addresses for each `a.every` instructions, the innermost first."""
    with tempfile.TemporaryDirectory() as d:
        data = os.path.join(d, "perf.data")
        cpu = min(os.sched_getaffinity(0))
        event = f"cpu_core/{a.of}/u" if os.path.exists("/sys/devices/cpu_core") else a.of + ":u"
        subprocess.run(["taskset", "-c", str(cpu), "perf", "record", "-q", "-e", event, "-c", str(a.every), "--user-callchains", "-g", "-o", data,
                        program, case, str(frames), str(a.scale), str(a.width), str(a.height)], stdout=subprocess.DEVNULL, check=True)
        kept = subprocess.run(["perf", "report", "--stats", "-i", data], capture_output=True, text=True, check=True).stdout
        if re.search(r" THROTTLE events: *[1-9]", kept):
            sys.exit("The kernel left samples out, so the numbers would be too low: take a larger --every.")
        text = subprocess.run(["perf", "script", "-i", data, "-F", "ip"], capture_output=True, text=True, check=True).stdout
    for block in text.split("\n\n"):
        ips = [int(l.split()[0], 16) for l in block.splitlines() if l.strip()]
        # A caller's address is the one after its call.
        if ips:
            yield [ips[0]] + [ip - 1 for ip in ips[1:]]


def split(program, case, a):
    few, many = (collections.Counter(), collections.Counter()), (collections.Counter(), collections.Counter())
    # The start of a program is no frame: what a short run costs comes off the long one.
    for frames, (kinds, places) in ((a.frames // 4, few), (a.frames, many)):
        all_ = list(stacks(program, case, frames, a))
        known = names(program, sorted({x for s in all_ for x in s}))
        for s in all_:
            kind, place = kind_of([f for x in s for f in known.get(x, [])])
            kinds[kind or "no name"] += 1
            places[(kind, place)] += 1
    per = a.every / (a.frames - a.frames // 4) / 1000
    return ({k: (many[0][k] - few[0][k]) * per for k in many[0]}, {k: (many[1][k] - few[1][k]) * per for k in many[1]})


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("programs", nargs="+")
    p.add_argument("--cases", default="unchanged,click,scroll,motion,text,full")
    p.add_argument("--frames", type=int, default=4000)
    p.add_argument("--scale", type=int, default=180)
    p.add_argument("--width", type=int, default=900)
    p.add_argument("--height", type=int, default=620)
    p.add_argument("--every", type=int, help="how many between two samples")
    p.add_argument("--of", choices=("instructions", "cycles"), default="instructions", help="cycles are nearer to time, and differ more from run to run")
    p.add_argument("--top", type=int, default=0, help="also the places that cost most")
    a = p.parse_args()
    # Linux takes 50,000 samples a second at most.
    a.every = a.every or (400_009 if a.of == "instructions" else 150_001)
    print(f"Thousands of {a.of} for one picture. Lower is better.\n")
    shown = KINDS + ("no name",)
    print("| Case | " + " | ".join(shown) + " | Together | UI's share |\n|---" + "|---:" * (len(shown) + 2) + "|")
    tops = []
    for case in a.cases.split(","):
        for i, program in enumerate(a.programs):
            kinds, places = split(program, case, a)
            all_ = sum(v for k, v in kinds.items() if k != "the test")
            label = case + (f" ({i + 1})" if len(a.programs) > 1 else "")
            print(f"| {label} | " + " | ".join(f"{kinds.get(k, 0):,.1f}" for k in shown) + f" | {all_:,.1f} | {100 * kinds.get('UI', 0) / max(all_, 1e-9):.0f} % |", flush=True)
            tops.append((label, sorted(places.items(), key=lambda x: -x[1])[: a.top]))
    for label, top in tops if a.top else []:
        print(f"\n{label}")
        for (kind, place), v in top:
            print(f"  {v:10,.1f}  {kind or 'no name':24} {place or ''}")


if __name__ == "__main__":
    sys.exit(main())
