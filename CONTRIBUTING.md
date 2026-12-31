# Contributing to zui

Use Zig 0.17.1. [AGENTS.md](AGENTS.md) is one page on what must not get worse and how a change gets
in; it is for people too. Start with the [module map](docs/architecture.md#module-map) to
find the layer you want to change and the modules it can import.

## Check a change while you work

| If you changed… | Run from the repository root |
|---|---|
| A widget or the Wayland runner | `zig build test-ui test-run test-examples` |
| An individual layer | `zig build test-<layer>`, for example `zig build test-draw` |
| The canvas, letters or `zui.gpu` | `zig build test-card` too: the GPU painter against the canvas, on your card. Not part of the check, which needs none |
| A guide or a code example | `zig build docsnip-check docs` |
| A public declaration | `zig build doccheck api-check` |
| The build or package manifest | `scripts/check-consumer.sh` to build a fresh counter offline |

If a [snippet](#code-samples-in-the-docs-snippet-markers) is stale, edit its source
and run `zig build docsnip`. If a public declaration in `motion`, `ui` or `run` changes
or moves, refresh the API index with `zig build api`. Review the generated diff.

## Before every commit: the check

```sh
scripts/check.sh
```

It runs each step even when an earlier one fails, and exits non-zero if any failed:

1. `zig fmt --check` on `build.zig`, `src`, `tools`, `tests`, `examples` and `evals`
2. `zig build test eval-motion`, with every test run again (not "cached") so the summary has a
   count; `eval-motion` checks the [motion evaluations](evals/motion/README.md). The
   number of passed tests must reach the minimum in `scripts/min-tests`. A file whose tests were
   cut off still "passes" with 0 tests, so the exit code alone isn't enough. Raise the minimum when
   you add tests.
3. `zig build test -Doptimize=ReleaseSafe`: some mistakes only show when other code paths are
   compiled, and memory figures are measured in this mode.
4. `zig build test -Dsanitize-thread=true`: any data race ThreadSanitizer finds fails the run. The
   fake compositor runs on its own thread, ordered with the test's by sockets that zui drives with
   raw syscalls, which ThreadSanitizer can't see into; `order` in `src/wl/sys.zig` tells it.
   Code that hands data between threads through a socket of its own says so the same way.
5. `zig build doccheck`: every `pub` declaration has a `///` comment, every file a `//!` header.
6. `zig build docsnip-check`: every snippet block in the docs matches its source.
7. `zig build api-check`: `docs/api/*.json` matches the source and the compiler's own list of names. Run
   `zig build api` after changing a public declaration in `motion`, `ui` or `run`, or moving one: the
   files have line numbers.
8. The motion guide's replay at 73 ms, run twice in two processes: the picture and the trace must be
   the same bytes.
9. `scripts/check-consumer.sh` builds the guide's counter in a fresh app from a local archive, offline.
10. `zig build docs`: the API reference builds (into `zig-out/docs`).
11. `scripts/test_review.py`: the tests of `scripts/review`, in Python 3.

Keep the checkout in a folder with a short path: a socket's name has room for 108 bytes, and in a deep
folder two `dbus` tests fail for that alone.

Other useful steps: `zig build test-<layer>` (one layer: `os`, `dbus`, `wl`, `draw`, `text`, `surface`,
`input`, `gpu`, `motion`, `ui`, `run`, `zui`), `zig build test-examples`,
`zig build test-tools`, `zig build test -Dtest-filter=<name>` (repeat the option for several),
`zig build test -Dfuzz-rounds=1000000` to run the fuzz tests in earnest (the default is 300
rounds), `zig build fuzz-wl --fuzz=1M` and `zig build fuzz-text --fuzz=1M` for the coverage-guided
fuzzer, and `-Dsanitize-thread=true` to run zui's tests under ThreadSanitizer. An app built with
ThreadSanitizer needn't pass the option on: zui's modules take the app's setting.

`scripts/android-tests.sh` runs every layer's tests on an Android phone over adb (`OPTIMIZE=ReleaseSafe`
for a release build, or name layers: `scripts/android-tests.sh draw text`). It needs the NDK in
`$ANDROID_HOME` (or `~/Android/Sdk`). It builds with `zig build device-tests`, which installs the test
binaries instead of running them, and `-Dlibc-file`, which points Zig at the NDK's Bionic. The phone's
own CPU runs the NEON code, and the goldens are pushed too, so the canvas must draw the PC's bytes
there. Tests that need what Android doesn't give the adb shell (FIFOs and socket files, which its
SELinux refuses; `/bin/sh` is `/system/bin/sh`) skip or adapt only on Android.

What only Android needs (the activity, touches, the way to its screen) is in
[zui-roid](https://github.com/fakelozic/zui-roid), which uses the public `zui` module like any app. A change
to `os`, `draw`, `text` or `ui` can break it: before a release, run its `scripts/check.sh` with
`ZUI=` set to this checkout.

## The rules, in short

- Zig **0.17.1**. Zig breaks APIs in every release, and most of what models and blog posts know
  is older. Read the Zig knowledge bank first (kept outside this repo: its README, the 0.17
  cheatsheet and `lessons.md`) and trust it, and the installed std source, over memory.
- **Move code first, then improve it**, keeping every fix from every copy. Say where the code came
  from in the file's `//!` comment.
- **No hidden allocations.** The caller passes the allocator; steady paths allocate nothing.
- **No build-time C dependencies.** Load C libraries with `zui.os.Library` (`dlopen`).
- **Each layer imports only the layers below it.** The build enforces this.
- **Doc comments:** `///` on every `pub` declaration, `//!` at the top of every file. Plain English,
  short sentences, British spelling. Say what was measured and what is an estimate.
- **Tests come with the code.** Bring an app's tests along when moving code, and add tests where a
  file had none. Code that reads outside input (the Wayland socket, fonts, D-Bus) gets a fuzz test
  in two parts: seeded random rounds with `zui.os.fuzz` that run in every `zig build test`
  (`-Dfuzz-rounds` sets how many), and, for decoders, a `std.testing.fuzz` entry for long runs with
  `--fuzz` (which needs the LLVM backend; see the `fuzz-wl` and `fuzz-text` steps). `std.testing.fuzz`
  alone runs only its corpus in a normal test run.
- **Tests stay off /tmp** (it is RAM on our machines): `std.testing.tmpDir`, or
  `zui.os.private_file.testing_dir` when a test needs a real path; both use `.zig-cache/tmp`.
- **No GUI test touches the real session.** Sandboxed compositor runs use `prlimit --core=1:1` and
  a private `XDG_RUNTIME_DIR`, never `/run/user/1000`. A run that can't be isolated is skipped and
  reported as not verified.

## Code samples in the docs: snippet markers

For Zig examples in `docs/` or the README, mark a region in a file the build
compiles. [docsnip](tools/docsnip.zig) copies that region into the guide and
checks it against the source. The [counter](examples/counter/main.zig) and
[widget guide](docs/concepts/ui.md#the-first-app) show both sides.

In the source file, mark the region with two comment lines:

```zig
// snippet: counter
pub fn main(init: std.process.Init) !void {
    ...
}
// end-snippet
```

In the Markdown, put a marker right above the code block; the block's contents are replaced by the
region:

````markdown
<!-- snippet: examples/counter/main.zig#counter -->
```zig
```
````

- The path is relative to the repo root; the name follows `#`.
- The region's common indentation is removed. Regions may nest; the inner markers are left out of
  the outer copy.
- A block inside a list item keeps its indentation.
- A line `// shows: Track.to Ui.animate` right above `// snippet:` links the region from those names in
  `docs/api/*.json`. `zig build api-check` fails on a name that isn't public, or that means two things.
- A marker inside some other code block (like the one above) is only shown, not processed.

Then run `zig build docsnip` to refresh the copies. `zig build docsnip-check` (part of the check)
fails if a copy is stale, a marker is broken, or its file or region is missing.

## Lessons

When something took effort to learn (a std API that changed, a compositor's quirk, a test that
lied), add it to the knowledge bank's `lessons.md`, newest first and dated, with how it was
verified: a probe, a std source line, or an upstream doc.

## The review

Every change of what zui does goes in as a pull request, one problem each. It is tested on a computer
of ours, not by a service. Whoever wrote it doesn't review it: another thread or person does.

```sh
JOBS=3 scripts/review 12      # pull request 12, or a branch: on the newest main, old against new
```

It reads the diff for tests that are gone or check less, checks that were switched off, changed
pictures and private things. It puts the new tests into the old code and says of each one whether it
fails there. It must, or the review says what the test is for. It runs
the whole check, and measures speed, memory and size, old and new in turn. What it writes down under
"Stops the merge" does stop it. Everything under "Look at it" needs an answer in the review.

It runs the pull request's code on your computer. For one from somebody you don't know, read the whole
diff first, `build.zig` and `scripts/` before the rest.

Then read the change yourself, line by line. The program can't tell whether it is right, simple, or
the wrong idea. Write one comment under the pull request:

```markdown
**Review by Claude Opus 5.6, high: 9/10**

Tested: `COMMIT` on main `COMMIT`

- **What it does:** one or two sentences
- **Tests:** how many passed, which new ones failed on the old code
- **Speed, memory, size:** the numbers that moved, or "nothing moved"
- **What it touches:** apps, desktops, what apps can see
- **Points:** what has to change, with file and line; or none
- **Not checked:** always something
```

The first line names the model and its thinking level, because the account under the comment doesn't.

| Score | Then |
|---|---|
| 9 or 10 | it goes in |
| 7 or 8 | the points get fixed, then a new review |
| below 7 | back to whoever wrote it |

No score helps when a test failed, is gone or was made easier without a reason, when a picture changed
and nobody can say why, when a fault was fixed without proof, or when a check was switched off.

It goes in as one commit, with the no-reply address, and the branch is deleted. A new push after the
review needs a new review; `--match-head-commit` makes sure of it:

```sh
gh pr merge 12 --squash --delete-branch --match-head-commit COMMIT \
    --author-email 121754073+fakelozic@users.noreply.github.com
```

## Commits

The repo is public. Commit as `fakelozic` with the GitHub no-reply address:

```sh
git config user.name fakelozic
git config user.email 121754073+fakelozic@users.noreply.github.com
```

Before every push, look at what is staged (`git diff --cached --stat`, then the diff). Never
commit real names, personal email addresses, local paths (`/home/...`), device serials, photos,
logs, keys or tokens. Log files and core dumps stay out of the repo; test logs and fixtures must not
contain them either.

Write commit messages in plain English: what changed and why. List breaking changes in
`CHANGELOG.md` with a migration note.
