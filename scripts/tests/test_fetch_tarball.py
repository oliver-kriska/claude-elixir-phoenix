from __future__ import annotations

import hashlib
import io
import os
import stat
import subprocess
import tarfile
from pathlib import Path

SCRIPT = (
    Path(__file__).resolve().parents[2]
    / "plugins/elixir-phoenix/skills/deps-audit/scripts/fetch_tarball.sh"
)

FAKE_CURL = """#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] || exit 22
cp "$FAKE_TARBALL" "$out"
"""


def _add(tar: tarfile.TarFile, name: str, data: bytes) -> None:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    tar.addfile(info, io.BytesIO(data))


def _hex_tarball(path: Path, *, inner_symlink: bool = False) -> str:
    inner = io.BytesIO()
    with tarfile.open(fileobj=inner, mode="w:gz") as tgz:
        _add(tgz, "lib/demo.ex", b"defmodule Demo do\nend\n")
        if inner_symlink:
            link = tarfile.TarInfo("lib/escape")
            link.type = tarfile.SYMTYPE
            link.linkname = "/etc"
            tgz.addfile(link)
    with tarfile.open(path, mode="w") as outer:
        _add(outer, "VERSION", b"3")
        _add(outer, "metadata.config", b"")
        _add(outer, "contents.tar.gz", inner.getvalue())
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _run(tmp_path: Path, *args: str, tarball: Path | None = None):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(exist_ok=True)
    curl = bin_dir / "curl"
    curl.write_text(FAKE_CURL)
    curl.chmod(curl.stat().st_mode | stat.S_IEXEC)
    work = tmp_path / "work"
    work.mkdir(exist_ok=True)
    cache = tmp_path / "cache"
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "HEX_AUDIT_CACHE": str(cache),
        "FAKE_TARBALL": str(tarball or tmp_path / "missing.tar"),
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), *args],
        cwd=work,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    return result, cache


def test_verified_tarball_is_extracted(tmp_path: Path) -> None:
    tarball = tmp_path / "demo.tar"
    sha = _hex_tarball(tarball)
    result, cache = _run(tmp_path, "demo", "1.0.0", sha, tarball=tarball)
    assert result.returncode == 0, result.stderr
    assert (cache / "demo/1.0.0/contents/lib/demo.ex").is_file()


def test_checksum_mismatch_fails_and_leaves_nothing(tmp_path: Path) -> None:
    tarball = tmp_path / "demo.tar"
    _hex_tarball(tarball)
    result, cache = _run(tmp_path, "demo", "1.0.0", "0" * 64, tarball=tarball)
    assert result.returncode == 1
    assert "checksum mismatch" in result.stderr
    assert not (cache / "demo/1.0.0").exists()


def test_mix_lock_outer_checksum_is_used(tmp_path: Path) -> None:
    tarball = tmp_path / "demo.tar"
    sha = _hex_tarball(tarball)
    work = tmp_path / "work"
    work.mkdir()
    (work / "mix.lock").write_text(
        '%{\n  "demo": {:hex, :demo, "1.0.0", "' + "a" * 64
        + '", [:mix], [], "hexpm", "' + sha + '"},\n}\n'
    )
    result, cache = _run(tmp_path, "demo", "1.0.0", tarball=tarball)
    assert result.returncode == 0, result.stderr
    assert (cache / "demo/1.0.0/contents/lib/demo.ex").is_file()


def test_symlink_member_is_rejected(tmp_path: Path) -> None:
    tarball = tmp_path / "demo.tar"
    sha = _hex_tarball(tarball, inner_symlink=True)
    result, cache = _run(tmp_path, "demo", "1.0.0", sha, tarball=tarball)
    assert result.returncode == 1
    assert "unsafe member" in result.stderr
    assert not (cache / "demo/1.0.0").exists()


def test_path_traversal_in_package_name_is_rejected(tmp_path: Path) -> None:
    result, cache = _run(tmp_path, "../../evil", "1.0.0", "0" * 64)
    assert result.returncode == 1
    assert "invalid package name" in result.stderr
    assert not (tmp_path / "evil").exists()


def test_invalid_version_is_rejected(tmp_path: Path) -> None:
    result, _ = _run(tmp_path, "demo", "1.0.0/../../x", "0" * 64)
    assert result.returncode == 1
    assert "invalid version" in result.stderr
