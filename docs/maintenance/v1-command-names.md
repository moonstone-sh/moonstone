# Which commands earn their place in v1?

Proposal for review. The [current command guide](../CLI_WORKFLOWS.md) describes
the shipped spellings. No proposed rename is an alias today.

A new user should be able to finish a checkout with two verbs. Sync restores
the environment. Run executes one Lua file. If an action changes the manifest,
the name and help must say what changes.

| Today | Recommendation | Observable behavior |
| --- | --- | --- |
| `init`, `add`, `remove` | Keep | Create a project or change declared dependencies. Show global operations in advanced help. |
| `set lua@5.4` | Consider `use lua@5.4` | Select and persist the interpreter in this project. Help must say this writes the manifest and normally syncs. Keep `--global` explicit. |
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
