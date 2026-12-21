from __future__ import annotations

import re
import tomllib
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SKILL_DIR = ROOT / "plugins" / "elixir-phoenix" / "skills" / "mix-compression"
FILTERS_TOML = SKILL_DIR / "references" / "rtk-filters.toml"
SKILL_MD = SKILL_DIR / "SKILL.md"
INSTALL_MD = SKILL_DIR / "references" / "install.md"

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
BACKREF_RE = re.compile(r"(?<!\\)\\[1-9]")


def _load_filters() -> dict:
    with FILTERS_TOML.open("rb") as fh:
        return tomllib.load(fh)


def _apply_filter(spec: dict, raw: str) -> str:
    text = ANSI_RE.sub("", raw) if spec.get("strip_ansi") else raw
    for rule in spec.get("match_output", []):
        if re.search(rule["pattern"], text, re.MULTILINE):
            return rule["message"]

    replacements = [
        (re.compile(r["pattern"]), r["replacement"]) for r in spec.get("replace", [])
    ]
    strip_patterns = [re.compile(p) for p in spec.get("strip_lines_matching", [])]

    out_lines: list[str] = []
    for line in text.splitlines():
        for regex, repl in replacements:
            line = regex.sub(repl, line)
        if any(regex.search(line) for regex in strip_patterns):
            continue
        out_lines.append(line)

    tail = spec.get("tail_lines")
    if isinstance(tail, int) and tail > 0:
        out_lines = out_lines[-tail:]

    result = "\n".join(out_lines)
    if not result and "on_empty" in spec:
        return spec["on_empty"]
    return result


def _embedded_test_cases() -> list[tuple[str, str, dict, dict]]:
    data = _load_filters()
    cases: list[tuple[str, str, dict, dict]] = []
    for filter_name, fixtures in data.get("tests", {}).items():
        spec = data["filters"][filter_name]
        for fixture in fixtures:
            cases.append((filter_name, fixture["name"], spec, fixture))
    return cases


@pytest.mark.parametrize(
    ("filter_name", "case_name", "spec", "fixture"),
    _embedded_test_cases(),
    ids=lambda val: val if isinstance(val, str) else "",
)
def test_embedded_rtk_filter_fixtures(
    filter_name: str, case_name: str, spec: dict, fixture: dict
) -> None:
    actual = _apply_filter(spec, fixture["input"])
    assert actual == fixture["expected"], f"{filter_name} / {case_name}"


def test_no_rust_regex_backreferences() -> None:
    data = _load_filters()
    for name, spec in data.get("filters", {}).items():
        patterns = [spec.get("match_command", "")]
        patterns.extend(r["pattern"] for r in spec.get("match_output", []))
        patterns.extend(r["pattern"] for r in spec.get("replace", []))
        patterns.extend(spec.get("strip_lines_matching", []))
        for pat in patterns:
            assert not BACKREF_RE.search(pat), f"{name}: backreference in {pat!r}"


def test_mix_test_elixir_120_summary_format() -> None:
    data = _load_filters()
    spec = data["filters"]["mix-test"]

    green_120 = (
        "Running ExUnit with seed: 123456, max_cases: 16\n\n"
        "..\n"
        "Finished in 0.1 seconds (0.00s async, 0.1s sync)\n"
        "Result: 2 passed (1 doctest, 1 test)\n"
    )
    assert _apply_filter(spec, green_120) == "mix test: all pass"

    fail_120 = (
        "Running ExUnit with seed: 123456, max_cases: 16\n\n"
        "  1) test fails (MyAppTest)\n"
        "     test/my_app_test.exs:10\n"
        "     Assertion with == failed\n"
        "     left:  1\n"
        "     right: 2\n"
        "Finished in 0.1 seconds (0.00s async, 0.1s sync)\n"
        "Result: 1/2 passed\n"
        "Failed: 1 test\n"
    )
    out = _apply_filter(spec, fail_120)
    assert out != "mix test: all pass"
    assert "Assertion with == failed" in out
    assert "Result: 1/2 passed" in out
    assert "Failed: 1 test" in out


def test_skill_and_install_docs_cover_global_trust_and_claude_hook() -> None:
    skill_text = SKILL_MD.read_text(encoding="utf-8")
    install_text = INSTALL_MD.read_text(encoding="utf-8")

    assert "Library/Application Support/rtk/filters.toml" in skill_text
    assert "rtk/filters.toml" in skill_text
    assert "rtk trust --yes" in skill_text
    assert "rtk untrust" in skill_text
    assert "mix new" in skill_text
    assert "overrides" in skill_text.lower()
    assert "rtk init zsh" not in skill_text

    assert "rtk hook claude" in install_text
    assert "PreToolUse" in install_text
    assert "settings.json" in install_text
    assert "rtk init zsh" not in install_text
    assert "Library/Application Support/rtk/filters.toml" in install_text
    assert "XDG_CONFIG_HOME" in install_text
    assert "rtk trust --yes" in install_text
    assert "rtk untrust" in install_text
    assert "sha256" in install_text.lower()
