# Lua operations adapter

Metadata reads such as `require("moonstone").target` run in Lua. An operation
such as `moon.list()` starts a private CLI adapter through `io.popen`. The adapter
executes the CLI with an explicit argument vector, captures stdout and stderr,
and converts JSON documents or event streams into Lua values. Keep metadata
reads in process. Avoid launching the same operation in a loop when one result
covers the whole batch.

## Measuring overhead

```sh
python3 benchmarks/lua_adapter.py zig-out/bin/moon
python3 benchmarks/lua_adapter.py zig-out/bin/moon --interpreter luajit@2.1
```

The benchmark provisions a temporary project and isolated home with registry
access. It warms each case, alternates measurement order and reports medians in
milliseconds. Direct time includes a CLI launch. Cold time includes launching
the parent Lua file with `moon run` as well as one operation. Warm time estimates
the cost inside an existing Lua process by subtracting the median zero-operation
startup from the median five-operation batch and dividing by five. Raw output is
checked byte for byte against the direct invocation, including NUL, newlines
and every other byte value. The JSON cases check document and event delivery.

### Local measurements

These samples used macOS arm64, Zig 0.16 Debug builds, Lua 5.4 and seven
samples per case. Different development snapshots were used for the baseline
and optimized adapter. Small timing differences are within normal run-to-run
variation. These are local observations, not CI thresholds.

| Operation | Direct | Cold adapter | Warm adapter | Warm with legacy encoding |
| --- | ---: | ---: | ---: | ---: |
| list | 13.25 | 45.49 | 30.24 | 29.61 |
| lock export | 12.95 | 43.62 | 29.16 | 29.39 |
| run, 256 bytes | 13.29 | 43.77 | 29.34 | 28.71 |
| run, 256 KiB | 13.23 | 43.45 | 29.60 | 57.57 |

The large-output case saves about 28 ms per warm call. Small requests still
pay for process startup and capture.

## Compatibility

Only the adapter response changes. Arguments remain hex encoded on all hosts.
On POSIX the generated transport requests binary strings by setting
`MOONSTONE_LUA_BINARY=1` for the adapter process. The adapter removes the flag
before dispatch and emits a length followed by the exact bytes. Lua extracts
the substring without per-byte conversion. This applies to stdout, stderr and
strings inside decoded JSON. The transport never evaluates child output.

Windows retains hex frames because text pipes can translate bytes. Older
adapters ignore the new flag and return hex. Older generated transports omit
the flag and receive hex from a newer adapter. To exercise both combinations,
run the benchmark in both directions with `--generator` pointing to the binary
that should write the generated modules during sync.

```sh
python3 benchmarks/lua_adapter.py "$NEW" --generator "$OLD" --samples 1 --batch 1
python3 benchmarks/lua_adapter.py "$OLD" --generator "$NEW" --samples 1 --batch 1
```

The adapter still buffers complete responses. Each captured stream is capped
at 16 MiB. Use a file for large artifacts and pass the path between operations.
