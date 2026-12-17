"""Exercise the shipped Bash runner without fetching or executing a package."""

import json
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
RULES = ROOT / "plugins/elixir-phoenix/skills/deps-audit/references/rules-impl.md"


@pytest.mark.parametrize(
    ("worker", "version"),
    [
        ("rule_2_eval", "2.0.0"),
        ("rule_3_compile_exec", "1.0.0"),
        ("rule_4_binary_to_term", "2.0.0"),
        ("none", "none"),
    ],
)
def test_worker_failure_is_not_a_clean_run(
    tmp_path: Path, worker: str, version: str
) -> None:
    diff = {"changed": [["demo", "1.0.0", "2.0.0"]], "added": []}
    (tmp_path / "diff.json").write_text(json.dumps(diff))
    for ver in ("1.0.0", "2.0.0"):
        package = tmp_path / "tarballs" / "demo" / ver
        package.mkdir(parents=True)
        (package / "example.ex").write_text("defmodule Example do\nend\n")

    blocks = re.findall(r"```bash\n(.*?)\n```", RULES.read_text(), re.S)
    script = (
        "\n".join(blocks)
        + r"""
AUDIT_TMPDIR=.
DIFFERENTIAL=1
fail_worker=$1
fail_version=$2
mix() {
  if [[ ${FUNCNAME[1]} == "$fail_worker" && "$*" == *"/$fail_version/"* ]]; then
    echo 'worker failed' >&2
    return 1
  fi
}
rule_5_new_git_path() { :; }
rule_6_maintainer_change() { :; }
rule_8_typosquat() { :; }
python3() { echo 'differential pass'; }
run_all_rules
"""
    )
    result = subprocess.run(
        ["bash", "-c", script, "runner", worker, version],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        timeout=10,
    )
    if worker == "none":
        assert result.returncode == 0, result.stderr
        assert result.stdout == "differential pass\n"
    else:
        assert result.returncode == 3, result.stderr
        assert "worker failed" in result.stderr
        assert result.stdout == ""
