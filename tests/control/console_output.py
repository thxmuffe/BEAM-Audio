"""Readable assertion labels, with plain output for files and pipes."""
import os
import sys


def result_label(passed):
    label = "PASS" if passed else "FAIL"
    if sys.stdout.isatty() and "NO_COLOR" not in os.environ and os.environ.get("TERM") != "dumb":
        return f"\033[{32 if passed else 31}m{label}\033[0m"
    return label
