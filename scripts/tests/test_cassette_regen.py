"""Run the cassette workflow's shell steps offline with a disposable Hex API."""

import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[2]
LAB = Path("lab/deps-audit")
OUT = LAB / "test-assets/hex-api-cassettes"


@pytest.fixture
def workspace(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("PATH", f"{tmp_path}:{os.environ['PATH']}")
    LAB.mkdir(parents=True)
    shutil.copy(ROOT / LAB / "capture.sh", LAB)
    curl = tmp_path / "curl"
    curl.write_text("""#!/bin/bash
while [[ $1 != https:* ]]; do shift || exit 2; done
case $1 in
  */missing) exit 22 ;;
  */releases/*) body=${RELEASE-'{}'} ;;
  *) body='{"name":"jason"}' ;;
esac
printf '%s' "$body" > "$3"
""")
    curl.chmod(0o755)
    return tmp_path


@pytest.mark.parametrize(
    "body", ["", "{}", "not json", '{"version":"0.9.0"}', '[]\n{"version":"1.4.4"}']
)
def test_bad_release_preserves_existing_cassette(workspace, monkeypatch, body):
    OUT.mkdir(parents=True)
    release = OUT / "jason.releases.1.4.4.json"
    release.write_text('{"version":"1.4.4"}')
    monkeypatch.setenv("RELEASE", body)
    result = subprocess.run(["bash", LAB / "capture.sh", "jason", "1.4.4"])
    assert result.returncode == 1
    assert release.read_text() == '{"version":"1.4.4"}'
    assert sorted(p.name for p in OUT.iterdir()) == [
        "_meta.json",
        "jason.packages.json",
        release.name,
    ]


def test_regen_skips_comments_counts_failures_and_detects_only_real_drift(
    workspace, monkeypatch
):
    for key in list(os.environ):
        if key.startswith("GIT_"):
            monkeypatch.delenv(key)
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", os.devnull)
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    workflow = yaml.safe_load(
        (ROOT / ".github/workflows/cassette-regen.yml").read_text()
    )
    steps = {
        s["id"]: s["run"]
        for s in workflow["jobs"]["regenerate"]["steps"]
        if "run" in s and "id" in s
    }
    seed = LAB / "smoke-test/corpus.d/benign-100.txt"
    seed.parent.mkdir(parents=True)
    seed.write_text("  # heading\n\njason 1.4.4\nmissing 1.0.0\n")
    output = workspace / "outputs"
    monkeypatch.setenv("GITHUB_OUTPUT", str(output))
    monkeypatch.setenv("RELEASE", '{"version":"1.4.4"}')
    subprocess.run(["git", "init", "-q"], check=True)
    for drift in ["true", "false"]:
        output.write_text("")
        for step in ["regen", "drift"]:
            subprocess.run(
                ["bash", "-ec", "sleep() { :; }\n" + steps[step]], check=True
            )
        assert output.read_text().splitlines() == [
            "updated_count=1",
            "failed_count=1",
            f"drift={drift}",
        ]
        files = json.loads((OUT / "_meta.json").read_text())["files"]
        assert set(files) == {"jason.packages.json", "jason.releases.1.4.4.json"}
        for name, entry in files.items():
            assert (
                entry["sha256"] == hashlib.sha256((OUT / name).read_bytes()).hexdigest()
            )
        if drift == "true":
            subprocess.run(["git", "add", str(OUT)], check=True)
            git = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.org"]
            subprocess.run([*git, "commit", "-qm", "baseline"], check=True)

    seed.write_text("missing 1.0.0\n")
    output.write_text("")
    result = subprocess.run(["bash", "-ec", "sleep() { :; }\n" + steps["regen"]])
    assert result.returncode == 1
    assert output.read_text().splitlines() == ["updated_count=0", "failed_count=1"]
