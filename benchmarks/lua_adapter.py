"""Compare direct Moonstone calls with cold and batched generated Lua API calls."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("moon", type=Path)
parser.add_argument("--generator", type=Path, help="separate CLI for sync, to test wire compatibility")
parser.add_argument("--samples", type=int, default=7)
parser.add_argument("--batch", type=int, default=5)
parser.add_argument("--interpreter", default="lua@5.4")
options = parser.parse_args()
if min(options.samples, options.batch) < 1:
    parser.error("samples and batch must be positive")
moon = options.moon.resolve(strict=True)
env = {k: v for k, v in os.environ.items()
       if not k.startswith(("MOONSTONE_", "LUA_PATH", "LUA_CPATH", "LUA_INIT"))}
cases = {
    "list": ["list", "--json"],
    "lock": ["lock", "export", "--json"],
    "run": ["run", "child.lua", "--", "1"],
    "binary": ["run", "child.lua", "--", "1024"],
}
with tempfile.TemporaryDirectory(prefix="moon adapter ") as tmp:
    root = Path(tmp)
    env.update(MOONSTONE_HOME=str(root / "home"), MOONSTONE_NO_PROGRESS="1")
    project = root / "project"

    def timed(*args, cwd=project):
        start = time.perf_counter_ns()
        child = subprocess.run([moon, *args], cwd=cwd, env=env, capture_output=True, timeout=180)
        elapsed = (time.perf_counter_ns() - start) / 1e6
        if child.returncode:
            raise RuntimeError((args, child.returncode, child.stdout[:500], child.stderr[:500]))
        return elapsed, child.stdout

    timed("init", "project", "--no-git", "--interpreter", options.interpreter, cwd=root)
    generator = options.generator.resolve(strict=True) if options.generator else moon
    subprocess.run([generator, "sync"], cwd=project, env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=180)
    # On Windows the CRT can translate LF in the *child's* stdout. Use a file
    # with an exact byte contract as the source of truth for both measurements.
    (project / "child.lua").write_text(r"""
local bytes = {}
for i=0,255 do bytes[i+1] = string.char(i) end
io.write(table.concat(bytes):rep(tonumber(arg[1])))
""", encoding="utf8")
    (project / "bench.lua").write_text(r"""
local moon = require("moonstone")
local lock = require("moonstone.lock")
local case, count = arg[1], tonumber(arg[2])
local expected
if case == "run" or case == "binary" then
  local f = assert(io.open(case .. ".bin","rb"))
  expected = f:read("*a")
  f:close()
end
for i=1,count do
  local r
  if case == "list" then
    r = moon.list()
    assert(r.events[#r.events].terminator and r.data)
  elseif case == "lock" then
    r = lock.export()
    assert(r.data.contract == "moonstone:lock:v1")
  else
    r = moon.run("child.lua",case == "binary" and "1024" or "1")
    assert(r.stdout == expected)
  end
  assert(r.ok and r.code == 0)
end
""", encoding="utf8")
    print(json.dumps(dict(binary=str(moon), generator=str(generator), interpreter=options.interpreter,
                          samples=options.samples, batch=options.batch)))
    for case, args in cases.items():
        _, expected = timed(*args)
        if case in ("run", "binary"):
            assert len(expected) >= (262144 if case == "binary" else 256)
            (project / (case + ".bin")).write_bytes(expected)
        else:
            for line in expected.splitlines():
                json.loads(line)
        commands = {"direct": args, "startup": ["run", "bench.lua", case, "0"],
                    "cold": ["run", "bench.lua", case, "1"],
                    "batch": ["run", "bench.lua", case, str(options.batch)]}
        times = {k: [] for k in commands}
        timed(*commands["cold"])
        for i in range(options.samples):
            for name in (list(commands) if i % 2 else reversed(commands)):
                times[name].append(timed(*commands[name])[0])
        med = {key: statistics.median(vals) for key, vals in times.items()}
        warm = (med["batch"] - med["startup"]) / options.batch
        print(json.dumps(dict(case=case, bytes=len(expected), direct_ms=round(med["direct"], 3),
                              cold_ms=round(med["cold"], 3), warm_ms=round(warm, 3),
                              overhead_ms=round(warm - med["direct"], 3))), flush=True)
