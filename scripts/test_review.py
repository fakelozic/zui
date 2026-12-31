#!/usr/bin/env python3
"""The tests of scripts/review: what it once missed or blamed wrongly. It needs no Zig."""
import importlib.machinery, importlib.util, unittest
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("review", str(Path(__file__).with_name("review")))
loader.path_stats = lambda path: (_ for _ in ()).throw(OSError)  # leaves no __pycache__ behind
review = importlib.util.module_from_spec(importlib.util.spec_from_loader("review", loader))
loader.exec_module(review)


def read(**files):
    return [t for name, text in files.items() for t in review.tests_in(text, name)]


class Reading(unittest.TestCase):
    def test_finds_every_test_and_nothing_else(self):
        source = '''
const s = "test \\"no\\" {";
// test "no" { }
const long =
    \\\\test "no" {
;
const c = '{';
const Inner = struct {
    test "nested" {
        if (x) { try y(); } // }
    }
};
test Inner {}
test {
    _ = Inner;
}
const t = thing.test;
test "a \\"quoted\\" \\u{e9}" { const b = "}"; }
'''
        found = read(a=source)
        self.assertEqual(["nested", "Inner", "", 'a "quoted" é'], [t.name for t in found])
        self.assertTrue(found[0].body.endswith("}") and "try y();" in found[0].body)
        self.assertEqual("{}", found[1].body)
        self.assertEqual('test "a \\"quoted\\" \\u{e9}" { const b = "}"; }', source[found[3].start:found[3].end])
        self.assertEqual('{ const b = "}"; }', found[3].body)

    def test_braces_that_do_not_close_are_said(self):
        self.assertRaises(review.Untested, read, a='test "x" { if (y) {')

    def test_one_of_two_with_the_same_name_is_missed(self):
        both = read(a='test "same" { try x(); }', b='test "same" { try z(); }')
        gone, added, changed, moved = review.compare(both, both[1:])
        self.assertEqual([both[0]], gone)
        self.assertFalse(added or changed or moved)

    def test_moved_renamed_changed_and_commented_out(self):
        was = read(a='test "one" { try x(); }\ntest "two" { try y(); }\ntest "three" { try z(); }\ntest "four" { try w(); }')
        now = read(a='test "uno" { try x(); }\ntest "three" { z(); }\n// test "four" { try w(); }', b='test "two" { try y(); }')
        gone, added, changed, moved = review.compare(was, now)
        self.assertEqual(["four"], [t.name for t in gone])
        self.assertEqual([], added)
        self.assertEqual([("one", "uno"), ("two", "two")], [(a.name, b.name) for a, b in moved])
        self.assertEqual([(1, 0)], [(review.checks(a), review.checks(b)) for a, b in changed])

    def test_moved_and_weaker_is_a_change(self):
        gone, added, changed, moved = review.compare(read(a='test "x" { try p(); try q(); }'), read(b='test "x" { try p(); }'))
        self.assertEqual([(2, 1)], [(review.checks(a), review.checks(b)) for a, b in changed])
        self.assertFalse(gone or added or moved)

    def test_a_file_brought_in_is_no_loss(self):
        gone, added, changed, moved = review.compare(read(a='test {\n_ = A;\n}'), read(a='test {\n_ = A;\n_ = @import("b.zig");\n}'))
        self.assertFalse(gone or added or moved)
        self.assertEqual(1, len(changed))

    def test_new_lines_know_their_file(self):
        diff = "+++ b/a.zig\n+one\n-two\n+++ b/b.md\n+three\n"
        self.assertEqual(["one"], review.lines_of(diff.replace("b/", ""), ".zig"))

    def test_private_things(self):
        ok = ["121754073+fakelozic@users.noreply.github.com", "noreply@anthropic.com", "src/home/x", "`/home/...`"]
        self.assertEqual([], review.private(ok))
        for bad in ("ann" + "@mail.example.co.uk", "/home/" + "somebody/x", "-----BEGIN OPENSSH " + "PRIVATE KEY-----"):
            said = review.private(["fine", bad])
            self.assertEqual(1, len(said), bad)
            self.assertIn("line 2", said[0])
            self.assertNotIn(bad[:4], said[0])


class Proof(unittest.TestCase):
    def test_new_tests_go_into_the_old_code(self):
        old = 'code\ntest "a" { old(); }\nmore\ntest "b" { same(); }\n'
        new = 'better\ntest "a" { new(); }\ntest "b" { same(); }\ntest "c" { new(); }\n'
        wanted = [t for t in review.tests_in(new, "f") if t.name in "ac"]
        self.assertEqual('code\ntest "a" { new(); }\nmore\ntest "b" { same(); }\n\ntest "c" { new(); }\n', review.with_tests(old, new, wanted))

    def test_two_with_one_name_keep_their_places(self):
        two = 'const A = struct { test "x" { a(); } };\nconst B = struct { test "x" { b(); } };\n'
        new = two.replace("b()", "better()")
        self.assertEqual(new, review.with_tests(two, new, review.tests_in(new, "f")[1:]))
        self.assertIsNone(review.with_tests(two, 'test "x" { b(); }', review.tests_in('test "x" { b(); }', "f")))

    def test_where_a_file_is_tested(self):
        self.assertEqual(("draw", "tests"), review.home("src/draw/tests.zig"))
        self.assertEqual(("os", "log.record"), review.home("src/os/log/record.zig"))
        self.assertEqual(("zui", "zui"), review.home("src/zui.zig"))
        self.assertEqual((None, None), review.home("tools/doccheck.zig"))

    def test_each_test_gets_its_own_word(self):
        output = """1/7 root.test_0...OK
2/7 undo.test.redo...OK
3/7 undo.test.redo and more...FAIL (TestUnexpectedResult)
/x/undo.zig:1:1: 0x1 in test.redo and more (root.zig)
4/7 undo.Tree.test.say "two"...it talks
OK
5/7 undo.Other.test.say "two"...FAIL (Leak)
6/7 log.record.test.dots... in it...SKIP
7/7 record.test.dies...thread 1 panic: no
"""
        for module, name, want in (("undo", "redo", "passes"), ("undo", "redo and more", "fails"), ("undo", 'say "two"', "fails or passes"),
                                   ("log.record", "dots... in it", "is skipped"), ("record", "dots... in it", "didn't run"),
                                   ("record", "dies", "crashes"), ("tests", "redo", "didn't run")):
            self.assertEqual(want, review.results(output, module, name), name)


class Speed(unittest.TestCase):
    def test_other_work_on_the_computer_is_not_a_loss(self):
        self.assertFalse(review.worse({"old": [55, 55, 56, 55, 55, 56, 55, 55], "new": [67, 80, 55, 67, 68, 55, 70, 67]}, "time")[1])
        self.assertTrue(review.worse({"old": [14, 14, 15, 14], "new": [18, 19, 18, 18]}, "time")[1])
        self.assertTrue(review.worse({"old": [824], "new": [2872]}, "memory")[1])


if __name__ == "__main__":
    unittest.main()
