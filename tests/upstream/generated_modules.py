"""Provision the supported Lua runtimes, then verify generated modules and optional integrations."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

PROBE = Path(__file__).resolve().parents[1] / "lua" / "generated_modules.lua"
NEGATIVE = """local m = require("moonstone")
---@type boolean
local id = m.target.id
---@type boolean
local role = m.project.dependencies[1].role
---@type boolean
local variant = m.variants.parse("file.lua")
m.variants.install(12)
m.variants.select({}, "wrong", m.target)
print(id, role, variant, m.variants.unknown)
m.run(42)
m.project_at(42)
m.sync({locked = "yes"})
"""


def check_types(server, project, log):
    # Deliberate mistakes prove the server resolved the generated types.
    (project / "src" / "negative.lua").write_text(NEGATIVE)
    check = subprocess.run([server, f"--check={project}", "--checklevel=Warning",
                            f"--logpath={log}", "--check_format=json"],
                           cwd=project, capture_output=True, timeout=60)
    report = log / "check.json"
    if not report.exists():
        raise RuntimeError((check.returncode, check.stdout, check.stderr))
    actual = sorted((uri.split("/")[-1], issue["range"]["start"]["line"] + 1, issue["code"])
                    for uri, issues in json.loads(report.read_text()).items() for issue in issues)
    expected = [(3, "assign-type-mismatch"), (5, "assign-type-mismatch"),
                (7, "assign-type-mismatch"), (8, "param-type-mismatch"),
                (9, "param-type-mismatch"), (10, "undefined-field"),
                (11, "param-type-mismatch"), (12, "param-type-mismatch"),
                (13, "assign-type-mismatch")]
    if actual != [("negative.lua", line, code) for line, code in expected]:
        raise RuntimeError(actual)
    print("PASS LuaLS", project.name, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("moon", type=Path)
    parser.add_argument("--quaver", type=Path, help="Quaver 0.2.0 or 0.3.0 source checkout")
    parser.add_argument("--luals", type=Path, help="Lua language server executable")
    opts = parser.parse_args()
    moon = opts.moon.resolve(strict=True)
    quaver = [opts.quaver.resolve(strict=True)] if opts.quaver else []
    server = opts.luals.absolute() if opts.luals else None
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("MOONSTONE_", "LUA_PATH", "LUA_CPATH", "LUA_INIT"))}
    with tempfile.TemporaryDirectory(prefix="moon-types-") as work:
        root = Path(work).resolve()
        env["MOONSTONE_HOME"] = str(root / "home")
        for spec in ("lua@5.1", "lua@5.2", "lua@5.3", "lua@5.4", "lua@5.5", "luajit@2.1"):
            tag = spec.replace("@5.", "5").split("@")[0]
            project = root / tag

            def run(*args):
                subprocess.run([moon, *args], cwd=root, env=env, check=True, timeout=180)

            run("init", tag, "--name", "fixture", "--no-git", "--no-sync", "--interpreter", spec)
            run("-C", tag, "sync")
            if os.name == "posix":
                (project / "src/pwd.lua").write_text('assert(os.getenv("PWD") == arg[1])')
                run("-C", tag, "run", "src/pwd.lua", str(project))
                run("-C", tag, "exec", "--", "lua", "src/pwd.lua", str(project))
            shutil.copyfile(PROBE, project / "src/probe.lua")
            (project / "src/echo.lua").write_text('io.write(arg[1], "|", arg[2], " |", arg[3])')
            (project / "src" / f"fixture@{tag}.lua").write_text(f'return "{tag}"\n')
            run("-C", tag, "run", "src/probe.lua", *quaver)
            if server:
                check_types(server, project, root / ("logs-" + tag))


if __name__ == "__main__":
    main()
