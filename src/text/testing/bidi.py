#!/usr/bin/env python3
"""Writes ../bidi_tables.zig from the Unicode Character Database, and checks it against it.

Nothing in the build runs this; it is kept so the tables can be checked or made again:

    python3 -I src/text/testing/bidi.py > src/text/bidi_tables.zig
    python3 -I src/text/testing/bidi.py --check

Needs the database's files, version 18.0.0: Fedora's `unicode-ucd` package, or a folder with the
same files named as the last argument. The output is already as `zig fmt` leaves it.
"""

import io
import os
import sys

VERSION = "18.0.0"
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
check = "--check" in args
folders = [a for a in args if a != "--check"]
UCD = folders[0] if folders else "/usr/share/unicode/ucd"


def lines(path, missing=False):
    with open(os.path.join(UCD, path), encoding="utf-8") as f:
        text = f.read().splitlines()
    if not any(VERSION in l for l in text[:3]):
        raise SystemExit(f"{path} isn't from Unicode {VERSION}")
    for line in text:
        if missing:
            if not line.startswith("# @missing:"):
                continue
            line = line[len("# @missing:"):]
        line = line.split("#")[0].strip()
        if line:
            yield [field.strip() for field in line.split(";")]


def span(field):
    first, _, last = field.partition("..")
    return range(int(first, 16), int(last or first, 16) + 1)


LONG = {
    "Left_To_Right": "l", "Right_To_Left": "r", "Arabic_Letter": "al", "European_Terminator": "et",
}
classes = ["l"] * 0x110000
# The characters not given out yet have a class too; later lines go over earlier ones.
for f in lines("extracted/DerivedBidiClass.txt", missing=True):
    for c in span(f[0]):
        classes[c] = LONG[f[1]]
for f in lines("extracted/DerivedBidiClass.txt"):
    for c in span(f[0]):
        classes[c] = f[1].lower()
runs, last = [], None
for c, now in enumerate(classes):
    if now != last:
        runs.append((c, now))
        last = now

brackets = []
for f in lines("BidiBrackets.txt"):
    if f[2] != "n":
        brackets.append((int(f[0], 16), int(f[1], 16), f[2] == "o"))
brackets.sort()
# Those above U+FFFF are a few signs of mathematics that no font for text here has; they don't fit a u16.
mirrors = sorted((a, b) for a, b in ((int(f[0], 16), int(f[1], 16)) for f in lines("BidiMirroring.txt")) if max(a, b) < 0x10000)
assert brackets[-1][0] < 0x10000

out = io.StringIO()
p = lambda *a: print(*a, file=out)
p(f"""//! Tables for bidi.zig, from the Unicode Character Database {VERSION}. Written by
//! testing/bidi.py; don't edit them by hand.
//!
//! Copyright © 1991-2026 Unicode, Inc. Unicode License V3: see THIRD_PARTY.md.

/// What a character does to the direction of a line: its Bidi_Class, by Unicode's short names.
pub const Class = enum(u5) {{ l, r, al, en, es, et, an, cs, nsm, bn, b, s, ws, on, lre, lro, rle, rlo, pdf, lri, rli, fsi, pdi }};

/// The first of a run of characters of one class. The run goes on to the next entry.
pub const Run = packed struct(u32) {{ first: u21, class: Class, _: u6 = 0 }};

/// A bracket and the one it makes a pair with.
pub const Bracket = struct {{ code: u16, other: u16, opens: bool }};

/// Every run, in order.
pub const runs = [_]Run{{""")
for c, name in runs:
    p(f"    .{{ .first = 0x{c:X}, .class = .{name} }},")
p("""};

/// Bidi_Paired_Bracket, in order.
pub const brackets = [_]Bracket{""")
for a, b, o in brackets:
    p(f"    .{{ .code = 0x{a:X}, .other = 0x{b:X}, .opens = {str(o).lower()} }},")
p("""};

/// Bidi_Mirroring_Glyph: a character, and the one that looks like it in a mirror. In order.
pub const mirrors = [_][2]u16{""")
for a, b in mirrors:
    p(f"    .{{ 0x{a:X}, 0x{b:X} }},")
p("};")
print(f"{len(runs)} runs ({len(runs) * 4} bytes), {len(brackets)} brackets ({len(brackets) * 6}), {len(mirrors)} mirrors ({len(mirrors) * 4})", file=sys.stderr)

if check:
    with open(os.path.join(HERE, "..", "bidi_tables.zig"), encoding="utf-8") as f:
        if f.read() != out.getvalue():
            raise SystemExit("not what Unicode " + VERSION + " gives: bidi_tables.zig")
    print("up to date", file=sys.stderr)
else:
    sys.stdout.write(out.getvalue())
