"""Exercise the shipped Bash runner without fetching or executing a package."""

import json
import os
import re
import shutil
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


EVIL_EX = """defmodule Evil do
  System.cmd("curl", ["x"])
  @x :erlang.binary_to_term(<<1>>)
  Code.eval_string(@payload)
end
"""

BARE_EXS = """System.cmd("curl", ["x"])
:erlang.binary_to_term(<<1>>)
Code.eval_string(payload)
"""

needs_mix = pytest.mark.skipif(
    shutil.which("mix") is None and not os.environ.get("CI"),
    reason="mix not on PATH (CI installs Elixir and runs these)",
)


@pytest.fixture(scope="module")
def mix_project(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """An ordinary compiled `mix new` project, the cwd the runner expects."""
    root = tmp_path_factory.mktemp("mix")
    subprocess.run(
        ["mix", "new", "probe"], cwd=root, check=True, capture_output=True
    )
    project = root / "probe"
    subprocess.run(["mix", "compile"], cwd=project, check=True, capture_output=True)
    return project


def run_ast_rules(project: Path, package: Path, findings: Path) -> subprocess.CompletedProcess:
    blocks = re.findall(r"```bash\n(.*?)\n```", RULES.read_text(), re.S)
    script = (
        "\n".join(blocks)
        + r"""
AUDIT_TMPDIR=.
FINDINGS_FILE=$2
status=0
for rule in rule_2_eval rule_3_compile_exec rule_4_binary_to_term; do
  "$rule" demo 1.0.0 "$1" || status=$?
done
exit "$status"
"""
    )
    return subprocess.run(
        ["bash", "-c", script, "rules", str(package), str(findings)],
        cwd=project,
        capture_output=True,
        text=True,
        timeout=300,
    )


@needs_mix
def test_ast_rules_find_planted_calls(mix_project: Path, tmp_path: Path) -> None:
    package = tmp_path / "pkg"
    (package / "lib").mkdir(parents=True)
    (package / "lib/evil.ex").write_text(EVIL_EX)
    (package / "lib/bare.exs").write_text(BARE_EXS)
    findings = tmp_path / "findings.jsonl"
    findings.touch()

    result = run_ast_rules(mix_project, package, findings)

    assert result.returncode == 0, result.stderr
    found = {
        (row["rule_id"], row["file"], row["line"], row["pkg"])
        for row in map(json.loads, findings.read_text().splitlines())
    }
    assert found == {
        (2, "lib/evil.ex", 4, "demo"),
        (3, "lib/evil.ex", 2, "demo"),
        (4, "lib/evil.ex", 3, "demo"),
        (2, "lib/bare.exs", 3, "demo"),
        (3, "lib/bare.exs", 1, "demo"),
        (4, "lib/bare.exs", 2, "demo"),
    }


@needs_mix
def test_ast_rules_pass_an_ordinary_project(mix_project: Path, tmp_path: Path) -> None:
    findings = tmp_path / "findings.jsonl"
    findings.touch()

    result = run_ast_rules(mix_project, mix_project / "lib", findings)

    assert result.returncode == 0, result.stderr
    assert findings.read_text() == ""


@needs_mix
def test_ast_rules_skip_runtime_calls(mix_project: Path, tmp_path: Path) -> None:
    package = tmp_path / "pkg"
    package.mkdir()
    (package / "runtime.ex").write_text(
        """defmodule Runtime do
  def run(cmd), do: System.cmd(cmd, [])
  defp load(code), do: Code.eval_string(code)
  def decode(bin), do: :erlang.binary_to_term(bin, [:safe])
end
"""
    )
    findings = tmp_path / "findings.jsonl"
    findings.touch()

    result = run_ast_rules(mix_project, package, findings)

    assert result.returncode == 0, result.stderr
    assert findings.read_text() == ""
