"""The mix failure-hook shell suite must run in CI (issue #171)."""

from __future__ import annotations

import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHELL_SUITE = (
    ROOT
    / "plugins"
    / "elixir-phoenix"
    / "hooks"
    / "tests"
    / "mix-failure-hooks_test.sh"
)


def test_shell_regression_suite_passes() -> None:
    result = subprocess.run(
        ["bash", str(SHELL_SUITE)],
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout[-4000:] + result.stderr[-2000:]
