"""Generate one portable project and replay its exact lock on native runners."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
MOON = Path(os.environ.get("MOON_BIN", ROOT / "zig-out/bin" / ("moon.exe" if os.name == "nt" else "moon"))).resolve()
TARGETS = ("x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-macos", "aarch64-macos", "x86_64-windows-gnu")
ABSENT = "aarch64-freebsd"


def extended_path(directory):
    """Preserve literal Windows filenames, including trailing dots."""
    if directory.startswith("\\\\?\\"):
        return directory
    if directory.startswith("\\\\"):
        return "\\\\?\\UNC\\" + directory[2:]
    return "\\\\?\\" + directory


@contextmanager
def workspace():
    directory = os.path.abspath(tempfile.mkdtemp(prefix="ml-"))
    try:
        yield Path(directory)
    finally:
        # The Windows Lua 5.4.9 archive includes a literal "._." entry. Win32
        # strips its final dot unless the whole walk uses extended paths.
        target = extended_path(directory) if os.name == "nt" else directory
        for attempt in range(10):
            try:
                shutil.rmtree(target)
                break
            except OSError as exc:
                # Scanners can briefly hold the executable after Lua exits.
                if getattr(exc, "winerror", None) not in (5, 32, 145) or attempt == 9:
                    raise
                time.sleep(0.5)


class Project:
    def __init__(self, work, name):
        self.path = work / name
        self.env = dict(os.environ, MOONSTONE_HOME=str(work / (name + "-home")), MOONSTONE_NO_PROGRESS="1")
        self.env.pop("MOONSTONE_TARGET", None)
        self.lock = self.path / "moonstone.lock"

    def copy_project(self, source):
        self.path.mkdir()
        for name in ("moonstone.toml", "moonstone.lock"):
            shutil.copyfile(source / name, self.path / name)

    def moon(self, *args, failure=False):
        result = subprocess.run([str(MOON), *args], cwd=self.path, env=self.env,
                                capture_output=True, timeout=180, encoding="utf-8", errors="replace")
        if (result.returncode != 0) != failure or result.returncode < 0:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout + result.stderr

    def profiles(self):
        lock = tomllib.loads(self.lock.read_text(encoding="utf-8"))
        assert lock["lockfile_version"] == 3
        profiles = {row["target"]: row for row in lock["profile"]}
        assert len(profiles) == len(lock["profile"])
        return profiles

    def projection(self):
        env = self.path / ".moonstone/env"
        if not env.exists():
            return None
        return env.stat().st_ino, (env / "env.toml").read_bytes()

    def unchanged(self, *args, failure=False):
        before = self.lock.read_bytes()
        projection = self.projection()
        output = self.moon(*args, failure=failure)
        assert self.lock.read_bytes() == before, ("lock changed", args)
        assert self.projection() == projection, ("host projection changed", args)
        return output

    def missing(self):
        for mode in ("--check", "--locked"):
            output = self.unchanged("sync", mode, "--target", ABSENT, failure=True)
            assert ABSENT in output and "no profile" in output, output

    def run_lua(self):
        probe = "assert(_VERSION == 'Lua 5.4'); assert(require('moonstone').list().ok); print('native replay ok')"
        result = self.unchanged("exec", "--", "lua", "-e", probe)
        assert "native replay ok" in result, result


def author(work, destination):
    project = Project(work, "author")
    project.path.mkdir()
    project.moon("init", ".", "--name", "portable", "--interpreter", "lua@5.4", "--no-sync", "--no-git")
    project.moon("sync")
    original = project.profiles()
    assert len(original) == 1 and set(original) <= set(TARGETS), original
    project.missing()
    for target in TARGETS:
        if target in original:
            continue
        before = project.projection()
        project.moon("sync", "--target", target)
        assert project.projection() == before, target
        profiles = project.profiles()
        assert set(profiles) == set(original) | {target}, profiles
        for old_target, old in original.items():
            assert profiles[old_target] == old, old_target
        original = profiles
        project.unchanged("sync", "--check", "--target", target)
        project.unchanged("sync", "--locked", "--offline", "--target", target)
    project.run_lua()
    destination.mkdir()
    for name in ("moonstone.toml", "moonstone.lock"):
        shutil.copyfile(project.path / name, destination / name)
    print("Generated lock for", ", ".join(sorted(original)))


def consume(work, source, expected):
    project = Project(work, "consumer")
    project.copy_project(source)
    assert set(project.profiles()) == set(TARGETS)
    original = project.lock.read_bytes()
    project.missing()
    cold = project.unchanged("sync", "--locked", "--offline", failure=True)
    assert "offline" in cold.lower(), cold
    project.moon("sync", "--locked")
    assert project.lock.read_bytes() == original
    project.run_lua()
    project.unchanged("sync", "--check")
    project.missing()
    flavor = tomllib.loads((project.path / ".moonstone/env/env.toml").read_text(encoding="utf-8"))["target"]
    target = next(t for t in TARGETS if t.startswith(f"{flavor['arch']}-{flavor['os']}"))
    if expected:
        assert target == expected, (target, expected)
    other = next(t for t in TARGETS if t != target)
    output = project.unchanged("sync", "--check", "--target", other, failure=True)
    assert "lockfile_artifacts" in output, output
    project.unchanged("sync", "--locked", "--target", other)
    project.unchanged("sync", "--check", "--target", other)
    project.unchanged("sync", "--locked", "--offline", "--target", other)
    project.run_lua()
    # Warm cache, empty checkout. A no-op on an existing env cannot pass.
    offline = Project(work, "offline")
    offline.env = project.env.copy()
    offline.copy_project(source)
    offline.moon("sync", "--locked", "--offline")
    assert offline.lock.read_bytes() == original
    offline.unchanged("sync", "--check")
    offline.run_lua()
    print(f"PASS: native {target}, foreign {other}, unchanged multi-profile lock")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--author", type=Path)
    modes.add_argument("--consume", type=Path)
    parser.add_argument("--expect", choices=TARGETS, help="require this native profile")
    args = parser.parse_args()
    if args.author and args.expect:
        parser.error("--expect requires a replay")
    with workspace() as work:
        if not args.consume:
            author(work, args.author or work / "transfer")
        if not args.author:
            consume(work, args.consume or work / "transfer", args.expect)
