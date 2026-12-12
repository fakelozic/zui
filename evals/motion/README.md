# Motion evaluations

Three small tasks for someone new to `zui.motion`, a person or a coding agent, with checks that run.
They answer one question: can the task be done from the public docs alone?

| Task | What it needs |
|---|---|
| [reversal](reversal/PROMPT.md) | a spring that turns round half way, the same at any frame rate |
| [fling](fling/PROMPT.md) | a throw that passes an end and springs back, without a `Ui` |
| [sequence](sequence/PROMPT.md) | a notice that comes, stays and goes, and sleeps in between |

Give the solver `PROMPT.md`, `start.zig` (it builds and fails), the docs and `docs/api/`, not the rest of
the folder. Then check the answer:

```sh
zig build eval-motion-reversal -Danswer=answer.zig        # says what is wrong, or "correct"
scripts/eval-motion.sh my-run reversal answer.zig         # and writes it down
```

The script adds a line to `.zig-cache/evals/results.jsonl` with whether it built, whether it is correct,
how many answers came before it in this run, the diagnosis, and the cost if you pass one. They stay
apart: an answer that builds and is wrong is a different failure from one that doesn't build.

`zig build eval-motion` tests the checks themselves and is part of `zig build test`: `solution.zig`
passes, `start.zig` fails, and `broken.zig`, which has the mistake people make, fails with the reason.

Nothing here runs a model or uses the network. Comparing models with these tasks is a separate job.
