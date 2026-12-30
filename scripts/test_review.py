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

    def test_new_lines_know_their_file(self):
        diff = "+++ b/a.zig\n+one\n-two\n+++ b/b.md\n+three\n"
        self.assertEqual(["one"], review.lines_of(diff.replace("b/", ""), ".zig"))

    def test_private_things(self):
        ok = ["121754073+fakelozic@users.noreply.github.com", "noreply@anthropic.com", "src/home/x", "`/home/...`"]
        self.assertEqual([], review.private(ok))
        for bad in ("ann" + "@mail.example.co.uk", "/home/" + "somebody/x", "-----BEGIN OPENSSH " + "PRIVATE KEY-----"):
            self.assertEqual(1, len(review.private([bad])), bad)
            self.assertNotIn(bad, review.private([bad])[0])


class Proof(unittest.TestCase):
    def test_new_tests_go_into_the_old_code(self):
        old = 'code\ntest "a" { old(); }\nmore\ntest "b" { same(); }\n'
        new = 'better\ntest "a" { new(); }\ntest "b" { same(); }\ntest "c" { new(); }\n'
        wanted = [t for t in review.tests_in(new, "f") if t.name in "ac"]
        self.assertEqual('code\ntest "a" { new(); }\nmore\ntest "b" { same(); }\n\ntest "c" { new(); }\n', review.with_tests(old, new, wanted))

    def test_each_test_gets_its_own_word(self):
        a, b, c = read(**{"src/text/undo.zig": 'test "one" {}\ntest "say \\"two\\"" {}', "src/ui/other.zig": 'test "one" {}'})
        output = "error: 'undo.test.one' failed:\nerror: 'undo.test.say \"two\"' leaked 1 allocation"
        said = review.verdicts([a, b, c], output, True, 3)
        self.assertEqual(["fails", "fails", "passes"], [said[t] for t in (a, b, c)])
        self.assertEqual("passes or didn't run", review.verdicts([a, b, c], output, True, 2)[c])
        self.assertEqual({"didn't build"}, set(review.verdicts([a, b, c], "", False, 0).values()))

    def test_where_the_tests_begin(self):
        self.assertEqual("code\n", "code\nconst testing = std.testing;\ntest {}"[:review.tests_part("code\nconst testing = std.testing;\ntest {}")])
        self.assertEqual(4, review.tests_part("code"))


class Speed(unittest.TestCase):
    def test_other_work_on_the_computer_is_not_a_loss(self):
        self.assertFalse(review.worse({"old": [55, 55, 56, 55, 55, 56, 55, 55], "new": [67, 80, 55, 67, 68, 55, 70, 67]}, "time")[1])
        self.assertTrue(review.worse({"old": [14, 14, 15, 14], "new": [18, 19, 18, 18]}, "time")[1])
        self.assertTrue(review.worse({"old": [824], "new": [2872]}, "memory")[1])


if __name__ == "__main__":
    unittest.main()
