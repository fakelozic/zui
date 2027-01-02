#!/usr/bin/env bash
# zui's check: run it before every commit. Each step runs even when an earlier one fails, and the
# script exits non-zero if any failed. Steps: formatting, every test (the passed count must reach
# the minimum in scripts/min-tests), a safe build of the tests, the tests under
# ThreadSanitizer (any race fails the run), a build of zui-painter, the doc-comment check, the docs snippet check, the API
# index check, the motion evaluations, the same replay twice, a fresh app and the API docs build.
#
# Usage: scripts/check.sh            (from anywhere inside the repo)
#        JOBS=3 scripts/check.sh     (as many compilers at once; a computer short of memory needs few)
# Build caches stay in the repo's .zig-cache and ~/.cache/zig; nothing is written to /tmp.
set -u
cd "$(dirname "$0")/.."

jobs=(${JOBS:+-j"$JOBS"})

failed=()
step() {
    local name=$1
    shift
    echo "== $name"
    if "$@"; then
        echo "   ok"
    else
        echo "   FAILED: $name"
        failed+=("$name")
    fi
}

# A fresh id makes every test run again, so the summary has counts instead of "cached".
run_id="$(date +%s%N)"

# A test that hangs is stopped and named, and the others still run. All of them together take less with ThreadSanitizer, the slowest way.
limit=(--test-timeout 5m)

tests() {
    local log min passed total
    log=".zig-cache/check-tests.log"
    mkdir -p .zig-cache
    zig build "${jobs[@]}" "${limit[@]}" test eval-motion --summary all -Dcheck-run="$run_id" >"$log" 2>&1
    local status=$?
    grep -E '^Build Summary|run test .* (pass|fail)' "$log" | sed 's/^/   /'
    if [ $status -ne 0 ]; then
        tail -n 40 "$log" | sed 's/^/   | /'
        return 1
    fi
    read -r passed total < <(sed -n 's/.*; \([0-9]*\)\/\([0-9]*\) tests passed.*/\1 \2/p' "$log" | tail -n 1)
    min=$(grep -v '^#' scripts/min-tests 2>/dev/null | head -n 1 | tr -d '[:space:]')
    # A missing or garbled minimum must fail: `[ n -lt "" ]` is an error, which `if` reads as false,
    # and the check would silently pass (zui review, 2026-12-09).
    if ! [[ $min =~ ^[0-9]+$ ]]; then
        echo "   scripts/min-tests has no number in it"
        return 1
    fi
    if [ -z "${passed:-}" ]; then
        echo "   no test count in the summary"
        return 1
    fi
    echo "   $passed/$total tests passed (minimum $min)"
    if [ "$passed" -lt "$min" ]; then
        echo "   fewer tests passed than the recorded minimum: a test file may have been cut off"
        return 1
    fi
}

release() {
    zig build "${jobs[@]}" "${limit[@]}" test -Doptimize=safe -Dcheck-run="$run_id-safe" --summary line
}

# The fake compositor's thread and the test's share state, ordered by sockets; `wl/sys.zig`'s
# `order` tells ThreadSanitizer about that order (2026-12-11).
races() {
    zig build "${jobs[@]}" "${limit[@]}" test -Dsanitize-thread=true -Dcheck-run="$run_id-tsan" --summary line
}

# The motion guide's own command, in two processes: the picture and the trace must be the same bytes.
replays() {
    local out=.zig-cache/check-replay run
    rm -rf "$out"
    mkdir -p "$out"
    for run in a b; do
        zig build motion-replay -- --script reversal --at 73 --png "$out/$run.png" --trace "$out/$run.json" || return 1
    done
    cmp "$out/a.png" "$out/b.png" && cmp "$out/a.json" "$out/b.json"
}

# It doesn't compile, and says why.
refused() {
    zig build painter -Doptimize=fast 2>&1 | grep -q "error: build the painter with"
}

# zui is for every desktop (docs/what-zui-is.md): our own may be named in comments, never in what runs.
names_no_desktop_of_ours() {
    ! grep -rniE 'ryos|ryokenstein|ryo-' src --include='*.zig' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' | grep -iE '^[^:]+:[0-9]+:([^/]|/[^/])*(ryos|ryokenstein|ryo-)'
}

step "zig fmt --check" zig fmt --check build.zig src tools tests examples evals
step "no desktop of ours is named in the code" names_no_desktop_of_ours
step "tests and motion evaluations" tests
step "safe build and tests" release
step "ThreadSanitizer" races
step "the painter" zig build painter -Doptimize=safe
# It reads what other programs write, so it never goes without its checks.
step "the painter is refused without its checks" refused
step "doccheck" zig build doccheck
step "docsnip-check" zig build docsnip-check
step "api-check" zig build api-check
step "replay at 73 ms, twice" replays
step "build the guide's counter from a fresh package" scripts/check-consumer.sh
step "docs build" zig build docs

if [ ${#failed[@]} -ne 0 ]; then
    echo "check failed: ${failed[*]}"
    exit 1
fi
echo "check passed"
