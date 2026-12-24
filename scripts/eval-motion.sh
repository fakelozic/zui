#!/usr/bin/env bash
# Checks one answer to an evaluation and writes down the result, one JSON object per line, in
# .zig-cache/evals/results.jsonl. What it keeps apart:
#
#   built        whether the answer compiled
#   correct      whether the check passed (false when it didn't build)
#   corrections  how many answers this run gave to this task before this one
#   diagnosis    what the check said was wrong
#   cost         what you pass, or null: this script runs no model and knows no price
#
# Usage: scripts/eval-motion.sh RUN TASK ANSWER.zig [COST_JSON]
#   RUN        a name for this attempt at the task, such as guide-only-1 (letters, digits, . _ -)
#   TASK       reversal, fling or sequence (evals/motion/)
#   COST_JSON  such as '{"tokens_in":5200,"tokens_out":900}'
#
# Exits 0 when the answer is correct, 1 when it isn't, 2 when it is called wrongly.
set -u
here=$PWD
self=$(realpath "$0")
cd "$(dirname "$0")/.." || exit 2

usage() {
    sed -n 's/^# \{0,1\}//; /^Usage/,/^Exits/p' "$self" >&2
    exit 2
}
[ $# -ge 3 ] && [ $# -le 4 ] || usage
run=$1 task=$2 answer=$3 given=${4:-null}
[[ $run =~ ^[A-Za-z0-9._-]+$ ]] || usage
case $task in reversal | fling | sequence) ;; *) usage ;; esac
# The answer's path is the caller's, from where they are.
case $answer in /*) ;; *) answer=$here/$answer ;; esac
[ -f "$answer" ] || { echo "no file $answer" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 is missing" >&2; exit 2; }
# On one line: each result is a line.
if ! cost=$(/usr/bin/env python3 -c 'import json, sys; print(json.dumps(json.loads(sys.argv[1]), separators=(",", ":")))' "$given" 2>/dev/null); then
    echo "the cost isn't JSON: $given" >&2
    exit 2
fi

out=.zig-cache/evals
mkdir -p "$out"
results=$out/results.jsonl
touch "$results"
log=$(mktemp "$out/log.XXXXXXXX")
trap 'rm -f "$log"' EXIT

zig build "eval-motion-$task" -Danswer="$(realpath "$answer")" --summary none >"$log" 2>&1
status=$?
built=false correct=false diagnosis=
if line=$(grep -m 1 "^ *$task: " "$log"); then
    built=true
    line=${line#"${line%%[! ]*}"}
    if [ $status -eq 0 ] && [ "$line" = "$task: correct" ]; then correct=true; else diagnosis=${line#"$task: wrong: "}; fi
elif grep -q 'error: .*compilation error' "$log" || grep -qE '\.zig:[0-9]+:[0-9]+: error:' "$log"; then
    diagnosis=$(grep -m 1 -oE '[^/ ]+\.zig:[0-9]+:[0-9]+: error: .*' "$log")
elif ! grep -qE 'panic|terminated|exited with' "$log"; then
    # Not the answer's fault: no zig, no room on the disk. Nothing is written down.
    cat "$log" >&2
    exit 2
else
    # It compiled and then crashed, before the check could say anything.
    built=true
    diagnosis=$(grep -m 1 -E 'panic|error|terminated' "$log")
fi
corrections=$(grep -cF "{\"run\":\"$run\",\"task\":\"$task\"," "$results")
quoted=$(/usr/bin/env python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$diagnosis")
record="{\"run\":\"$run\",\"task\":\"$task\",\"built\":$built,\"correct\":$correct,\"corrections\":$corrections,\"diagnosis\":$quoted,\"cost\":$cost}"
printf '%s\n' "$record" | tee -a "$results"
[ $correct = true ]
