# 0003: zui is MIT-licensed

Status: accepted, 2026-12-09 (PLAN.md §11 decision 1).

## Context

zui is built from code in lull and ryos (GPL) and tape (no licence yet). One author wrote all of
it, so the author can license it again. A UI library is linked into every app that uses it, so a
copyleft licence would decide the licence of those apps too.

Third-party pieces need their own check: the rasteriser follows font-rs (Apache-2.0 upstream),
and the Inter font (used by the tests today, and planned as an optional module) is under the
SIL Open Font License 1.1.

## Decision

zui is MIT-licensed (`LICENSE`). Code moved in from lull, tape and ryos is relicensed under MIT
as it moves. Third-party code and data keep their own licences, listed in `THIRD_PARTY.md` with
their attribution.

## Consequences

- Any app, open or closed, can use zui. lull and ryos can stay GPL while depending on it.
- Each piece of third-party code that comes in must be checked and listed in `THIRD_PARTY.md`
  before it is merged.
- Today only the text tests embed Inter (`src/text/tests.zig`); no app gets it. The optional
  font module (PLAN.md §4.6, §11 decision 4) isn't built yet. When it is, Inter ships only
  there, opt-in, with its OFL licence file beside it, and `THIRD_PARTY.md` says so.
