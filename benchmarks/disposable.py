"""Measure warm-store replay in new workspaces. First sync needs registry access."""
import argparse
import hashlib
import json
import math
import os
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("moon", type=Path)
parser.add_argument("--samples", type=int, default=11)
parser.add_argument("--case", choices=("runtime", "pure", "native", "tool"), default="runtime")
options = parser.parse_args()
if options.samples < 1:
    parser.error("samples must be positive")
moon = options.moon.resolve(strict=True)
with tempfile.TemporaryDirectory(prefix="moon-pods-") as tmp:
    root = Path(tmp)
    home = root / "cache"
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("MOONSTONE_", "LUA_PATH", "LUA_CPATH", "LUA_INIT"))}
    env.update(MOONSTONE_HOME=str(home), MOONSTONE_NO_PROGRESS="1")

    def timed(folder, *args):
        start = time.perf_counter_ns()
        result = subprocess.run([moon, *args], env=env, cwd=folder,
                                stdout=subprocess.PIPE, timeout=180)
        if result.returncode:
            raise RuntimeError((args, result.returncode, result.stdout))
        return (time.perf_counter_ns() - start) / 1e6, result.stdout

    def kib(path):
        return int(subprocess.check_output(["du", "-sk", path]).split()[0])

    timed(root, "init", "seed", "--no-git", "--no-sync", "--interpreter", "lua@5.4")
    seed = root / "seed"
    setup = {
        "runtime": ((), ""),
        "pure": (("rocks:argparse@0.7.2-1",), 'assert(require("argparse"))'),
        "native": (("rocks:luafilesystem@1.9.0-1",), 'assert(require("lfs").currentdir())'),
        "tool": (("--tool", "moonstone/ballad"), ""),
    }
    dependency, probe = setup[options.case]
    setup_command = ("add", *dependency) if dependency else ("sync",)
    (seed / "src/main.lua").write_text(probe + '\nprint("runner-ok")\n')
    cold, _ = timed(seed, *setup_command)
    lock = (seed / "moonstone.lock").read_bytes()
    commands = [
        ("fresh_sync_ms", ("sync", "--locked", "--offline")),
        ("check_ms", ("sync", "--check", "--offline")),
        ("run_ms", ("run", "src/main.lua")),
        ("repeat_sync_ms", ("sync", "--locked", "--offline")),
    ]
    if options.case == "tool":
        commands.append(("tool_ms", ("exec", "--", "ballad", "--help")))
    samples = {label: [] for label, _ in commands}
    samples["workspace_KiB"] = []
    before = kib(home)
    for i in range(options.samples):
        pod = root / str(i)
        shutil.copytree(seed, pod, ignore=shutil.ignore_patterns(".moonstone", ".luarc.json"))
        for label, args in commands:
            elapsed, output = timed(pod, *args)
            if label == "run_ms" and output.strip() != b"runner-ok":
                raise RuntimeError(output)
            samples[label].append(elapsed)
        if (pod / "moonstone.lock").read_bytes() != lock:
            raise RuntimeError("lock drift")
        samples["workspace_KiB"].append(kib(pod))
    print(json.dumps({
        "case": options.case,
        "samples": options.samples,
        "lock_sha256": hashlib.sha256(lock).hexdigest(),
        "binary_bytes": moon.stat().st_size,
        "prepare_ms": round(cold, 2),
        "home_before_KiB": before,
        "home_after_KiB": kib(home),
        "medians": {k: round(statistics.median(v), 2) for k, v in samples.items()},
        "maxima": {k: round(max(v), 2) for k, v in samples.items()},
        "p95": {k: round(sorted(v)[math.ceil(len(v) * 0.95) - 1], 2) for k, v in samples.items()},
    }))
