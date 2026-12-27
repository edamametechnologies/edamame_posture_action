#!/usr/bin/env python3
"""Tests for ci/sanitizer_copy_check.py (offline: posture's copy from a file)."""

from __future__ import annotations

import io
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import sanitizer_copy_check as check  # noqa: E402


class CopyCheck(unittest.TestCase):
    def setUp(self):
        self.copy = check.COPY.read_text(encoding="utf-8")
        self.dir = Path(tempfile.mkdtemp(prefix="sanitizer_copy_"))

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def _source(self, text: str) -> list[str]:
        path = self.dir / "sanitize_logs.py"
        path.write_text(text, encoding="utf-8")
        return ["sanitizer_copy_check.py", "--source", str(path)]

    def test_the_docstring_and_the_comments_may_differ(self):
        text = self.copy.replace("A copy of edamame_posture's", "The original of the", 1)
        text = text.replace("# A secret value:", "# A value that is secret:", 1)
        self.assertNotEqual(text, self.copy, "precondition")
        self.assertEqual(check.main(self._source(text)), 0)

    def test_the_code_may_not(self):
        text = self.copy.replace('REDACTED = "[REDACTED]"', 'REDACTED = "[MASKED]"', 1)
        self.assertNotEqual(text, self.copy, "precondition")
        self.assertEqual(check.main(self._source(text)), 1)
        text = self.copy.replace("_NO_FOLLOW = getattr(os, \"O_NOFOLLOW\", 0) | ", "_NO_FOLLOW = ", 1)
        self.assertNotEqual(text, self.copy, "precondition")
        self.assertEqual(check.main(self._source(text)), 1)


class Fetch(unittest.TestCase):
    """The fetch tries a failure that may pass again; a 404 is an answer."""

    def setUp(self):
        self.urlopen, self.sleep = check.urllib.request.urlopen, check.time.sleep
        check.time.sleep = lambda _secs: None
        self.calls = 0

    def tearDown(self):
        check.urllib.request.urlopen, check.time.sleep = self.urlopen, self.sleep

    def _answers(self, *answers):
        def urlopen(url, timeout):
            answer = answers[min(self.calls, len(answers) - 1)]
            self.calls += 1
            if isinstance(answer, Exception):
                raise answer
            return io.BytesIO(answer.encode("utf-8"))

        check.urllib.request.urlopen = urlopen

    def _http(self, code):
        return check.urllib.error.HTTPError("u", code, "x", {}, None)

    def test_a_failure_that_may_pass_is_tried_again(self):
        self._answers(check.urllib.error.URLError("down"), self._http(503), "text")
        self.assertEqual(check.fetch("main"), "text")
        self.assertEqual(self.calls, 3)

    def test_it_gives_up_after_the_last_attempt(self):
        self._answers(check.urllib.error.URLError("down"))
        with self.assertRaises(check.urllib.error.URLError):
            check.fetch("main")
        self.assertEqual(self.calls, check.FETCH_ATTEMPTS)
        self.calls = 0
        self._answers(self._http(502))
        with self.assertRaises(check.urllib.error.HTTPError):
            check.fetch("main")
        self.assertEqual(self.calls, check.FETCH_ATTEMPTS)

    def test_a_missing_ref_and_a_refusal_are_answers(self):
        self._answers(self._http(404))
        self.assertIsNone(check.fetch("a-branch"))
        self.assertEqual(self.calls, 1)
        self.calls = 0
        self._answers(self._http(403))
        with self.assertRaises(check.urllib.error.HTTPError):
            check.fetch("main")
        self.assertEqual(self.calls, 1)


if __name__ == "__main__":
    unittest.main()
