#!/usr/bin/env python3
"""Check that scripts/sanitize_logs.py is still edamame_posture's sanitizer.

The action carries a copy of edamame_posture's tests/common/sanitize_logs.py
(the action runs in other repositories' workflows, which do not check out
edamame_posture); the tests that cover the code are posture's. This compares
the two as code: the module docstrings and the comments aside (they may
differ: the copy says it is one), the parsed programs must be equal.

Usage::

    sanitizer_copy_check.py [--source FILE] [--ref REF]

With `--source`, posture's copy is read from FILE (a local checkout).
Otherwise it is fetched from the public repository at REF, at the same-named
branch when it exists there (a change made in both repositories on one
branch), else at `main`: REF defaults to `$GITHUB_HEAD_REF`, then
`$GITHUB_REF_NAME`. Exit 0 when the copies are equal, 1 when they differ, 2
when posture's copy could not be read (a failure that may pass is tried
again first). The lint runs it in a job of its own, so a network failure
fails that job only.

Landing order: a change to the sanitizer lands in edamame_posture first.
Until it reaches posture's `main` (raw.githubusercontent.com may serve the
older file for a few minutes after), the action's copy differs from it and
this check fails on the action's `main`.
"""

from __future__ import annotations

import argparse
import ast
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
COPY = HERE.parent / "scripts" / "sanitize_logs.py"
SOURCE_PATH = "tests/common/sanitize_logs.py"
RAW = "https://raw.githubusercontent.com/edamametechnologies/edamame_posture/{ref}/" + SOURCE_PATH


def program(text: str) -> str:
    """The program `text` holds, without its module docstring or comments."""
    module = ast.parse(text)
    body = module.body
    if body and isinstance(body[0], ast.Expr) and isinstance(getattr(body[0], "value", None), ast.Constant):
        if isinstance(body[0].value.value, str):
            body = body[1:]
    return ast.dump(ast.Module(body=body, type_ignores=[]))


FETCH_ATTEMPTS = 3
FETCH_RETRY_SECS = 10


def fetch(ref: str) -> str | None:
    """Posture's copy at `ref`, None when `ref` does not hold it (404). A
    failure that may pass (no answer, a 5xx) is tried again, up to
    FETCH_ATTEMPTS times, then raised."""
    url = RAW.format(ref=urllib.parse.quote(ref, safe="/"))
    for attempt in range(1, FETCH_ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(url, timeout=30) as response:
                return response.read().decode("utf-8")
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            if exc.code < 500 or attempt == FETCH_ATTEMPTS:
                raise
        except (urllib.error.URLError, OSError):
            if attempt == FETCH_ATTEMPTS:
                raise
        time.sleep(FETCH_RETRY_SECS)
    return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--source", type=Path)
    parser.add_argument("--ref", default=os.environ.get("GITHUB_HEAD_REF") or os.environ.get("GITHUB_REF_NAME") or "")
    args = parser.parse_args(argv[1:])
    if args.source:
        source, origin = args.source.read_text(encoding="utf-8"), str(args.source)
    else:
        source, origin = None, ""
        for ref in [r for r in (args.ref, "main") if r]:
            try:
                source = fetch(ref)
            except (urllib.error.URLError, OSError) as exc:
                print(f"::error::sanitizer_copy_check: unable to fetch edamame_posture@{ref}: {exc}", file=sys.stderr)
                return 2
            if source is not None:
                origin = f"edamame_posture@{ref}:{SOURCE_PATH}"
                break
        if source is None:
            print("::error::sanitizer_copy_check: edamame_posture's sanitizer was not found", file=sys.stderr)
            return 2
    if program(COPY.read_text(encoding="utf-8")) != program(source):
        print(
            f"::error file=scripts/sanitize_logs.py::sanitize_logs.py differs from {origin}: "
            "change the two together",
            file=sys.stderr,
        )
        return 1
    print(f"scripts/sanitize_logs.py is {origin} (docstring and comments aside)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
