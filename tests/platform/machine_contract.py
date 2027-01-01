"""Check automation boundaries without executing third-party project code.

Run with one Moonstone binary. --online additionally seeds one Lua runtime.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("moon", type=Path)
    parser.add_argument("--online", action="store_true")
    args = parser.parse_args()
    binary = args.moon.resolve(strict=True)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("MOONSTONE_", "LUA_PATH", "LUA_CPATH", "LUA_INIT"))}
    failures = []
    with tempfile.TemporaryDirectory(prefix="moon machine ") as tmp:
        root = Path(tmp)
        project = root / "sample project"
        env["MOONSTONE_HOME"] = str(root / "cache")

        def invoke(*args, fail=False):
            result = subprocess.run([binary, *args], cwd=root, env=env,
                                    capture_output=True, timeout=120)
            if (result.returncode != 0) != fail:
                raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
            return result.stdout

        def events(*args, fail=False, tail=()):
            rows = [json.loads(line) for line in invoke(*args, "--json", *tail, fail=fail).splitlines()]
            if not rows or any(row["contract"] != "moonstone:cli-events:v1" for row in rows):
                raise ValueError((args, rows))
            if len({row["run_id"] for row in rows}) != 1:
                failures.append((args, "run_id changed"))
            if [r["terminator"] for r in rows] != [False]*(len(rows)-1)+[True]:
                failures.append((args, "expected exactly one final terminator"))
            if rows[-1]["kind"] != ("ERROR" if fail else "RESULT"):
                failures.append((args, "exit status and final event disagree"))
            command = args[2] if args[0] == "-C" else args[0]
            labels = [r["meta"]["command"] for r in rows]
            if any(label != command for label in labels):
                failures.append((args, "command identity", labels))
            seq = [r["seq"] for r in rows]
            if seq != list(range(1, len(rows)+1)):
                failures.append((args, "event sequence", seq))
            return rows[-1]

        events("version")
        events("init", project.name, "--no-git", "--no-sync", "--interpreter", "lua@5.4")
        prefix = ["-C", project.name]
        manifest = project / "moonstone.toml"
        before = manifest.read_bytes()
        scripts = project / "scripts"
        scripts.mkdir()
        (scripts / "test.lua").write_text('error("discovery must not execute me")\n')
        listing = events(*prefix, "run", "--list")
        if listing["data"]["scripts"] != ["scripts/test.lua", "src/main.lua"]:
            raise ValueError(listing)
        events(*prefix, "run", "--list", tail=("unexpected.lua",), fail=True)
        events(*prefix, "sync", "--check", "--offline", fail=True)
        events(*prefix, "sync", "--locked", "--offline", fail=True)
        events(*prefix, "env", fail=True)
        events(*prefix, "exec", tail=("--", "lua"), fail=True)
        exported = json.loads(invoke(*prefix, "manifest", "export", "--json"))
        if exported["contract"] != "moonstone:manifest:v1":
            raise ValueError(exported)
        if manifest.read_bytes() != before or (project / "moonstone.lock").exists():
            raise RuntimeError("read-only queries or failed replay changed project intent")
        if args.online:
            initial = events(*prefix, "sync")["data"]
            lock = (project / "moonstone.lock").read_bytes()
            replay = events(*prefix, "sync", "--locked", "--offline")["data"]
            revision = json.loads(invoke(*prefix, "lock", "export", "--json"))["storage_revision"]
            if initial["previous_revision"] is not None or replay["previous_revision"] != revision:
                raise ValueError((initial, replay))
            for publication in (initial, replay):
                if (publication["storage_revision"] != revision or not publication["projected"]
                        or publication["cleanup_pending"] or not publication["target"]
                        or not publication["runtime"] or not publication["lua_abi"]):
                    raise ValueError(publication)
            events(*prefix, "sync", "--check", "--offline")
            if (project / "moonstone.lock").read_bytes() != lock:
                raise RuntimeError("locked replay changed lock bytes")
            (scripts / "test.lua").write_text('io.write(arg[1], "|", arg[2])\n')
            out = invoke(*prefix, "run", "scripts/test.lua", "--json", "two words")
            if out != b"--json|two words":
                raise ValueError(out)
            environment = json.loads(invoke(*prefix, "env", "--json"))
            if environment["lua_version"] != "5.4":
                raise ValueError(environment)
            # Exec terminates its event stream before handing stdout to the child.
            lines = invoke(*prefix, "exec", "--json", "--", "lua", "-e",
                           'io.write("child stdout")').splitlines()
            handoff = [json.loads(line) for line in lines[:-1]]
            if lines[-1] != b"child stdout" or handoff[-1]["value"] != "executing":
                raise ValueError(lines)
            if [row["terminator"] for row in handoff] != [False] * (len(handoff) - 1) + [True]:
                raise ValueError(handoff)
            print("PASS: replay preserved lock and Lua owned stdout")

            # Moving a disposable checkout invalidates its registered absolute path.
            # Only preview pruning. The moved checkout still needs its runtime.
            def candidates():
                return [line for line in invoke("store", "prune", "--dry-run").splitlines()
                        if line.startswith(b"Would GC:")]

            if candidates():
                raise RuntimeError("registered project did not protect its runtime")
            moved = project.rename(root / "moved")
            exposed = candidates()
            events("-C", moved.name, "sync", "--locked", "--offline")
            if candidates() or (moved / "moonstone.lock").read_bytes() != lock:
                raise RuntimeError("re-registration failed to protect the unchanged lock")
            print("Prune preview candidates before re-registration:", len(exposed))

            # A nested sync must not close or restart the parent event stream.
            events("init", "dep", "--kind", "lib", "--no-git", "--no-sync")
            scope = ("-C", moved.name)
            events(*scope, "use", "lua@5.4")
            events(*scope, "set", "lua@5.4")
            events(*scope, "add", "path:../dep")
            events(*scope, "remove", "dep")
            events(*scope, "add", "path:../missing-project", fail=True)
            print("PASS: nested sync kept the parent command and sequence")
        if failures:
            raise SystemExit("\n".join(map(str, failures)))
        print("PASS: machine contracts")


if __name__ == "__main__":
    main()
