# zui, for agents

zui draws the apps of a desktop: windows, letters, shadows, lists, motion, on Wayland, in Zig. A fault here is a fault in every app at once. Read this page first, then [CONTRIBUTING.md](CONTRIBUTING.md) for the commands. What the person you work for says goes before both.

## What must not get worse

1. **It never crashes and never hangs.** What comes from outside (the Wayland socket, fonts, pictures, D-Bus) may be broken or hostile.
2. **It looks the same, to the pixel,** unless the change is about the look. A changed picture in `tests/golden/` needs a reason in words.
3. **It is quick.** Nothing slow in the path that draws: no waiting, no files, no other programs.
4. **It is small.** Steady drawing allocates nothing. A sleeping window uses no processor time.
5. **Less code is better.** No new layer, option or helper that only one place needs.

## How a change gets in

1. **An issue** says what is wrong, how to see it, and how we know it is fixed.
2. **One problem, one branch, one pull request.** Tidying and a second fault get their own.
3. **Proof before the fix.** For a fault, first a test that fails on `main` for that reason, then the fix. "Tests pass" is no proof. For something that can only be seen: pictures before and after.
4. `scripts/check.sh` passes. Raise `scripts/min-tests` by the tests you added.
5. **A review with a score,** by someone who didn't write it. 9 or 10: it goes in. 7 or 8: the points get fixed, then a new review. Below 7: back.

A wrong word in a guide or a comment goes in without a pull request. Anything that changes what the program does doesn't.

A person decides, not an agent: how something looks, a changed default, a new part that apps can use, anything that makes apps change their code.

## What goes wrong most

- **A test that proves nothing.** It passes with the old code as well. Run it there.
- **A test made easier so that it passes,** or skipped, or gone. Then the change is wrong, not the test.
- **One lucky measurement.** Compare old and new in turn, several times, on the same computer. Say what you measured and what you guess.
- **Zig from memory.** This is 0.17.1, and most of what you know is older. Look in the installed standard library.
- **Only one way tried.** Think of: a scale of 1.25 and 3, dark and light, a window of one pixel, an empty list and one of 4,096, keyboard as well as mouse, a desktop that never answers, memory running out.
- **Every compiler at once.** The full check needs a lot of memory. `JOBS=3 scripts/check.sh`, and one build at a time.

## Never

- Open a window on the desktop of the person you work for. `examples/sandbox.sh` runs a private one.
- Stop programs by name (`pkill`). Stop only what you started.
- Write names of people, mail addresses, folders of someone's home or keys into code, commits, issues or pull requests. This repository is public.
- Copy code from elsewhere. An idea that was taken gets a line in [THIRD_PARTY.md](THIRD_PARTY.md).
- Commit plans, notes or logs. A merged pull request is the record.

## Where things are

`src/` has one folder for each layer, from the system calls (`os`) up to a whole window (`run`). A layer imports only what is below it, and the build checks that: [the map](docs/architecture.md#module-map). Tests sit beside the code or in `*_test.zig`. The expected pictures are in `tests/golden/`.
