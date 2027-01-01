import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace

import halves
import report

EXE = Path(sys.argv.pop(1)).resolve()


class Measurements(unittest.TestCase):
    def test_stats(self):
        self.assertEqual(report.stats(range(1, 101))["p95"], 95)
        self.assertEqual(report.stats([7])["p99"], 7)
        self.assertEqual(report.summarize([{}, {"x": 0}])["x"]["n"], 1)

    def test_halves(self):
        pen = ("text.pen.Pen.set", "/a/zui/src/text/pen.zig")
        canvas = ("draw.canvas.Canvas.box", "/a/zui/src/draw/canvas.zig")
        flex = ("ui.flex.extent", "/a/zui/src/ui/flex.zig")
        std = ("mem.indexOf", "/a/lib/std/mem.zig")
        # The innermost of zui decides; std counts for who called it.
        for stack, kind in (
            ([pen, flex], "engine: words measured"),
            ([std, flex], "UI"),
            ([pen, canvas, flex], "engine: painting"),
            ([("draw.list.List.add", "/a/zui/src/draw/list.zig"), flex], "engine: orders"),
            ([("surface.shm.Pool.take", "/a/zui/src/surface/shm.zig")], "window"),
            ([("ui.testing.Harness.frame", "/a/zui/src/ui/testing.zig")], "the test"),
            ([std], None),
        ):
            with self.subTest(stack=stack):
                self.assertEqual(halves.kind_of(stack)[0], kind)

    def test_cpu(self):
        for scene in report.CPU:
            with self.subTest(scene=scene):
                rows = report.invoke(EXE, scene, 150, 6, 60)
                first, last = rows[0], rows[-1]
                self.assertLess(first["offset_us"], last["offset_us"])
                self.assertIn("work_us", last)
                self.assertFalse(any(k.endswith("_ns") for k in first))
                if scene == "blur":
                    continue
                self.assertEqual(first["width_px"], 600)
                if scene == "unchanged":
                    self.assertNotIn("pixels_ready_us", last)
                if first["detail"]:
                    self.assertLessEqual(first["first_row_us"], first["first_paint_us"])
                    self.assertLessEqual(first["first_paint_us"], first["pixels_ready_us"])
                    self.assertGreater(first["glyph_requests"], 0)
                    self.assertEqual(last["builds"], last["view_calls"])
                else:
                    self.assertNotIn("view_us", first)

    def test_sizes_and_scrolling(self):
        for scene in report.MORE:
            if scene != "blur":
                last = report.invoke(EXE, scene, 240, 3, 60, (1920, 1080))[-1]
                self.assertEqual((last["width_px"], last["height_px"]), (3840, 2160), scene)
        few, all_rows = (report.invoke(EXE, s, 120, 40, 60) for s in ("scroll", "long"))
        self.assertLess(max(r["commands"] for r in few), 100)
        self.assertGreater(all_rows[-1]["commands"], 4096 * 3)
        # The same pictures: they differ only in what is built outside the list's area.
        self.assertEqual([r["damage_pixels"] for r in few], [r["damage_pixels"] for r in all_rows])
        self.assertTrue(any(r["damage_pixels"] for r in few[1:]))

    def test_first_only(self):
        args = SimpleNamespace(exe=EXE, frames=0, warmup=0, runs=2, hz=60)
        raw = io.StringIO()
        result = report.measure(args, "click", 120, raw)
        self.assertEqual(result["first"]["click_count"]["max"], 0)
        self.assertEqual(result["first"]["launch_to_main_us"]["n"], 2)
        self.assertEqual(result["steady"], {})
        self.assertNotIn("input_to_pixels_us", result["first"])
        self.assertEqual(len(raw.getvalue().splitlines()), 2)

    def test_comparison(self):
        args = SimpleNamespace(exe=EXE, frames=5, warmup=2, runs=2, hz=60)
        cfg = {k: 1 for k in ("hz", "warmup", "frames", "runs", "optimize", "cpu", "cpus", "zig")}
        raw = io.StringIO()
        trial = report.measure(args, "click", 120, raw)
        self.assertEqual(trial["first"]["work_us"]["n"], 2)
        self.assertEqual(trial["steady"]["work_us"]["n"], 10)
        data = dict(schema=report.SCHEMA, config=cfg, cases={"click": trial})
        baseline = json.loads(json.dumps(data))
        self.assertEqual(report.compare(data, baseline, 0)[1], [])
        trial["steady"]["work_us"]["p95"] *= 2
        self.assertEqual(report.compare(data, baseline, 10)[1], ["click.steady.work_us.p95"])
        trial["detail"] ^= 1
        with self.assertRaises(ValueError):
            report.compare(data, baseline, None)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "frames.jsonl").write_text(raw.getvalue())
            report.trace(out)
            events = json.loads((out / "trace.json").read_text())
            self.assertEqual(sum(e["ph"] == "X" for e in events), 16)


if __name__ == "__main__":
    unittest.main()
