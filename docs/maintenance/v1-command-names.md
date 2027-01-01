# Which commands earn their place in v1?

Decision for the 0.13 candidate. The [command guide](../CLI_WORKFLOWS.md)
covers the seven everyday commands. The earlier comparison below records
the alternatives. Runtime selection is now `moon use`, with `moon set`
accepted for migration. Other proposed changes remain under review.

A new user should be able to finish a checkout with two verbs. Sync restores
the environment. Run executes one Lua file. If an action changes the manifest,
the name and help must say what changes.

## Four smaller surfaces

The current binary advertises 25 top-level names. Compare the jobs before
choosing the names. These sketches count everyday commands only. Inspection,
machine contracts and administration are accounted for below.

| Workflow | Two verbs | Four verbs | Six verbs | Seven verbs |
| --- | --- | --- | --- | --- |
| Restore a trusted checkout | sync, run | sync, run | sync, run | sync, run |
| Start a project | author TOML | init | init | init |
| Add or remove a package | edit TOML | edit TOML | add, remove | add, remove |
| Switch interpreter | edit TOML | edit TOML | edit TOML | use |
| Launch Ballad or LÖVE | requires another launcher | exec | exec | exec |
| Run project checks | run a Lua file | same | same | same |

Every manual edit above requires a subsequent sync. The two-verb version is
an execution profile for a prepared project. It cannot bootstrap an empty
directory or enforce isolation by itself. Lua code can still start processes.
A restricted runner needs OS policy and an explicit allowlist of operations.

The four-verb version is a viable declarative package manager. Its cost is
teaching TOML dependency records, roles and runtime ABI details before a
beginner can change libraries or interpreters. Six verbs save that effort
for dependencies but still leave a runtime change to the user. Seven give
that change a dedicated path with compatibility checks. My first test would
be seven available commands, with two shown in checkout instructions.

### Sketch of the first help screen

```text
Run a checkout
  moon sync --locked         Restore the recorded environment
  moon run src/main.lua      Run a project file

Change a project
  moon init demo             Create a project
  moon add <package>         Declare a dependency
  moon remove <package>      Remove a dependency
  moon use lua@5.4           Select the project interpreter

Run an installed tool
  moon exec -- ballad play partiture.lua
```

This is a help prototype. Retain full discovery for machines and a visible
path to inspection, troubleshooting and publishing. The current help parser
and completions must continue to find advanced commands. Keep `moon doctor`
in actionable failure messages regardless of the help layout.

### How small can manifest editing be?

| Candidate | Cost for an editor updating two declarations |
| --- | --- |
| No manifest operations | The editor interprets TOML and owns conflict detection, schema validation and publication. Lua can do this, but every client needs equivalent safeguards. |
| Export only | The editor can read normalized state. Two CLI mutations can leave one change applied if the second fails. |
| Export and apply | A client reads a revision and submits both changes in one request. It must refresh on conflict and sync separately. |
| Export, apply, tidy and three script operations | Adds four commands whose current job is legacy script maintenance. |

Keep the two-operation machine contract during the experiment. A Lua wrapper
could call it, but external editors must be able to use it before the project
has a working Lua environment. Keep an independent migration guide while
legacy script commands are still available. Make no claim of protection
against a concurrent writer during commit without a separate race test.

### Evidence from the candidate

- A temporary project ran under Lua 5.4, added and removed a sibling path
  package, switched to Lua 5.3 and replayed offline. Both run and exec saw 5.3.
- Applying the website's dependency request once succeeded. Replaying the
  same request failed with `ManifestConflict`. A pre-existing stale revision
  and simultaneous writers are distinct cases.
- An early 0.13 candidate accepted a stale environment after a deferred
  dependency change. Deferred edits now preserve the lock and environment.
  The regression tests check both a live project and a fresh checkout.

## Names to evaluate after choosing the surface

| Today | Recommendation | Observable behavior |
| --- | --- | --- |
| `init`, `add`, `remove` | Keep | Create a project or change declared dependencies. Show global operations in advanced help. |
| `set lua@5.4` | Adopted `use lua@5.4` | Select and persist the interpreter in this project. Help must say this writes the manifest and normally syncs. Keep `--global` explicit. |
| `sync` | Keep | Restore the project. `--locked` refuses resolution changes. `--check` inspects. |
| `run path.lua` | Keep | Execute a Lua file relative to the selected project. Keep `--list` for file discovery. |
| `exec -- tool` | Keep | Run a tool with the projected environment. Preserve the argument boundary. |
| `manifest export` | Keep | Return a versioned document including its storage revision. Use the same export verb as lock and graph. |
| `manifest apply` | Keep for machines | Require the expected revision and validate the batch before writing. Changing the manifest and syncing are separate operations. |
| `manifest script list/get/remove` | Retire after migration | During the transition, let old projects inspect and remove obsolete declarations. Rehearse the upgrade before deleting this path. |
| `manifest tidy` | Retire with scripts | It only sorts the legacy script table. General TOML formatting belongs in a formatter. |
| `provision resolve` | Consider `which` | Report the path of an already available executable. No installation or resolution of new dependencies. |

## File ownership

A project's Lua code can generate config files or transform source. Use Alter
for structured document work when helpful. Ballad owns the output layout.
Moonstone should keep the operations that require knowledge of the active
project, the resolver or its store. Never ask Lua callers to patch a lock,
rewrite the shared store or construct a projection.

Before renaming a command, compare clean-checkout and migration transcripts,
test exit status and JSON identifiers, and update completions, diagnostics,
the website and downstream invocations together. Avoid adding permanent
synonyms. A smaller help screen does not justify a second executable.
