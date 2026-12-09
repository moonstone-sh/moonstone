const std = @import("std");
const builtin = @import("builtin");
const moonstone = @import("moonstone");
const ndjson = @import("ndjson.zig");
const router = @import("../router.zig");
const toml = @import("toml");

fn pathSeparator() u8 {
    return if (builtin.os.tag == .windows) ';' else ':';
}

fn isBareBinName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\\:*?\"<>|") == null;
}

test "isBareBinName accepts tool names and rejects paths" {
    try std.testing.expect(isBareBinName("luacheck"));
    try std.testing.expect(isBareBinName("ballad.exe"));
    try std.testing.expect(!isBareBinName(""));
    try std.testing.expect(!isBareBinName(".."));
    try std.testing.expect(!isBareBinName("./greeter"));
    try std.testing.expect(!isBareBinName("C:/hostedtoolcache/python.exe"));
    try std.testing.expect(!isBareBinName("bin\\tool"));
}

/// Applies a linker-written scope's `env.toml` (`path_prepend`/`lua_path`/
/// `lua_cpath`) to `run_env`, if that scope exists for `bin_name` under
/// `scope_root_rel` (a project-relative path, e.g. ".moonstone/env/bin-runtime"
/// or ".moonstone/env/bin-deps"). A no-op when the scope file doesn't exist --
/// most binaries have neither, some have one, and a same-runtime tool with its
/// own transitive `role=runtime` closure can have both bin-runtime (absent)
/// and bin-deps (present) at once. `project_root` is the directory holding
/// `.moonstone` ("." for the current directory). `moon run` applies the same
/// scopes to a plain script's command.
pub fn applyBinScopeEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    run_env: *moonstone.project.run_env.RunEnv,
    project_root: []const u8,
    scope_root_name: []const u8,
    bin_name: []const u8,
) !void {
    // Scopes are keyed by bare binary names. A path (`./x`, `C:/py.exe`) or
    // an empty word has no scope, and joining it would build a path Windows
    // rejects outright (OBJECT_NAME_INVALID panics in std.Io).
    if (!isBareBinName(bin_name)) return;

    const scope_env_path = try std.fs.path.join(allocator, &.{ project_root, ".moonstone", "env", scope_root_name, bin_name, "env.toml" });
    defer allocator.free(scope_env_path);

    std.Io.Dir.cwd().access(io, scope_env_path, .{}) catch return;

    const env_content = try std.Io.Dir.cwd().readFileAlloc(io, scope_env_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(env_content);

    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    var res = try parser.parseString(env_content);
    defer res.deinit();

    const env_val = res.value.get("env") orelse return;
    const env_table = env_val.table;

    if (env_table.get("path_prepend")) |pp| {
        for (pp.array.items) |item| {
            const path_to_prepend = item.string;
            const old_path = run_env.env_map.get("PATH") orelse "";
            const new_path = if (old_path.len > 0)
                try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ path_to_prepend, pathSeparator(), old_path })
            else
                try allocator.dupe(u8, path_to_prepend);
            defer allocator.free(new_path);
            try run_env.env_map.put("PATH", new_path);
        }
    }

    if (env_table.get("lua_path")) |lp| {
        var lua_path_list = std.ArrayList(u8).empty;
        defer lua_path_list.deinit(allocator);
        for (lp.array.items, 0..) |item, i| {
            if (i > 0) try lua_path_list.appendSlice(allocator, ";");
            try lua_path_list.appendSlice(allocator, item.string);
        }
        // Prepend to existing project LUA_PATH
        if (run_env.env_map.get("LUA_PATH")) |old_lp| {
            if (old_lp.len > 0) {
                try lua_path_list.appendSlice(allocator, ";");
                try lua_path_list.appendSlice(allocator, old_lp);
            }
        }
        try lua_path_list.appendSlice(allocator, ";;");
        try run_env.env_map.put("LUA_PATH", lua_path_list.items);
        const lua_path_key = try std.fmt.allocPrint(allocator, "LUA_PATH_{s}", .{run_env.lua_ver_suffix});
        defer allocator.free(lua_path_key);
        try run_env.env_map.put(lua_path_key, lua_path_list.items);
    }

    if (env_table.get("lua_cpath")) |lp| {
        var lua_cpath_list = std.ArrayList(u8).empty;
        defer lua_cpath_list.deinit(allocator);
        for (lp.array.items, 0..) |item, i| {
            if (i > 0) try lua_cpath_list.appendSlice(allocator, ";");
            try lua_cpath_list.appendSlice(allocator, item.string);
        }
        // Prepend to existing project LUA_CPATH
        if (run_env.env_map.get("LUA_CPATH")) |old_lp| {
            if (old_lp.len > 0) {
                try lua_cpath_list.appendSlice(allocator, ";");
                try lua_cpath_list.appendSlice(allocator, old_lp);
            }
        }
        try lua_cpath_list.appendSlice(allocator, ";;");
        try run_env.env_map.put("LUA_CPATH", lua_cpath_list.items);
        const lua_cpath_key = try std.fmt.allocPrint(allocator, "LUA_CPATH_{s}", .{run_env.lua_ver_suffix});
        defer allocator.free(lua_cpath_key);
        try run_env.env_map.put(lua_cpath_key, lua_cpath_list.items);
    }
}

/// Whether this target carries POSIX permission bits worth reporting.
const reports_modes: bool = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Diagnose an exec that failed with AccessDenied. Returns an owned message when
/// the resolved path is a real file with no execute bit anywhere — the signature
/// of a package published without it — and null in every other case so the caller
/// can fall back to a generic message. A diagnostic must never itself fail the
/// command, so each probe degrades to null rather than propagating.
fn nonExecutableDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    resolved_path: []const u8,
) ?[]u8 {
    if (comptime !reports_modes) return null;
    const st = std.Io.Dir.cwd().statFile(io, resolved_path, .{}) catch return null;
    if (st.kind != .file) return null;
    const mode: u32 = @intCast(st.permissions.toMode());
    if (mode & 0o111 != 0) return null;
    return std.fmt.allocPrint(
        allocator,
        "'{s}' resolved to {s} but is not executable (mode {o:0>4}) — the package may have been published without the executable bit",
        .{ command, resolved_path, mode & 0o777 },
    ) catch null;
}

/// Append the `[provides]` bin names declared by a store manifest.
fn appendProvidedBinNames(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    provides: *const toml.Table,
) !void {
    // A package declares runnable provisions under several keys depending on
    // whether the bin is native or a Lua entry point. Read them all.
    for ([_][]const u8{ "bins", "bin", "bin_lua", "bin_luas", "scripts" }) |key| {
        const value = provides.get(key) orelse continue;
        if (value != .array) continue;
        for (value.array.items) |item| {
            if (item != .table) continue;
            const name_value = item.table.get("name") orelse continue;
            if (name_value != .string) continue;
            if (name_value.string.len == 0) continue;
            try names.append(allocator, try allocator.dupe(u8, name_value.string));
        }
    }
}

/// When a command name is in fact a resolved dependency's PACKAGE name, report
/// the bin names that package actually provides. `moon exec` takes a command
/// name, never a package name, and the two are legitimately different, so the
/// remedy is to name the real command rather than to resolve package names here.
///
/// Returns an owned ", "-joined list, or null when there is no unambiguous match.
/// Every failure path yields null: this runs only while reporting another error
/// and must not replace it with one of its own.
fn providedBinsForPackage(
    allocator: std.mem.Allocator,
    io: std.Io,
    working_directory: ?[]const u8,
    package_name: []const u8,
) ?[]u8 {
    const base = working_directory orelse ".";
    const deps_path = std.fs.path.join(allocator, &.{ base, ".moonstone", "env", "dependencies.toml" }) catch return null;
    defer allocator.free(deps_path);

    const deps_text = std.Io.Dir.cwd().readFileAlloc(io, deps_path, allocator, std.Io.Limit.limited(4 * 1024 * 1024)) catch return null;
    defer allocator.free(deps_text);

    var deps_parser = toml.Parser(toml.Table).init(allocator);
    defer deps_parser.deinit();
    var deps_doc = deps_parser.parseString(deps_text) catch return null;
    defer deps_doc.deinit();

    const dependencies = deps_doc.value.get("dependencies") orelse return null;
    if (dependencies != .array) return null;

    // Locate the dependency whose package name is exactly what was typed.
    var artifact_path: ?[]const u8 = null;
    for (dependencies.array.items) |entry| {
        if (entry != .table) continue;
        const name_value = entry.table.get("name") orelse continue;
        if (name_value != .string) continue;
        if (!std.mem.eql(u8, name_value.string, package_name)) continue;
        const path_value = entry.table.get("path") orelse continue;
        if (path_value != .string) continue;
        if (artifact_path != null) return null; // ambiguous; say nothing
        artifact_path = path_value.string;
    }
    const resolved_artifact = artifact_path orelse return null;

    const manifest_path = std.fs.path.join(allocator, &.{ resolved_artifact, "manifest.toml" }) catch return null;
    defer allocator.free(manifest_path);

    const manifest_text = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(4 * 1024 * 1024)) catch return null;
    defer allocator.free(manifest_text);

    var manifest_parser = toml.Parser(toml.Table).init(allocator);
    defer manifest_parser.deinit();
    var manifest_doc = manifest_parser.parseString(manifest_text) catch return null;
    defer manifest_doc.deinit();

    const provides = manifest_doc.value.get("provides") orelse return null;
    if (provides != .table) return null;

    var names = std.ArrayList([]const u8).empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    appendProvidedBinNames(allocator, &names, provides.table) catch return null;
    if (names.items.len == 0) return null;

    var joined = std.ArrayList(u8).empty;
    defer joined.deinit(allocator);
    for (names.items, 0..) |n, i| {
        if (i > 0) joined.appendSlice(allocator, ", ") catch return null;
        joined.append(allocator, '\'') catch return null;
        joined.appendSlice(allocator, n) catch return null;
        joined.append(allocator, '\'') catch return null;
    }
    return allocator.dupe(u8, joined.items) catch null;
}

pub const ExecCommand = struct {
    pub const name = "exec";
    pub const description = "Run arbitrary command inside environment";
    pub const requires_dashdash = true;

    positionals: []const []const u8 = &.{},
    prod: bool = false,
    dev: bool = false,
    interpreter: ?[]const u8 = null,
    json: bool = false,
    global: bool = false,

    pub fn printHelp(stdout: *std.Io.Writer) !void {
        try stdout.print(
            \\Usage: moon exec [options] -- <command> [args...]
            \\
            \\Executes an arbitrary command inside the project environment.
            \\
            \\All Moonstone options must appear BEFORE the '--'. The '--' separator is
            \\mandatory: it marks the exact boundary between Moonstone's own flags and the
            \\command to run. Nothing before '--' is ever passed to the child process;
            \\everything after it — including any further '--' the child wants for itself,
            \\e.g. `moon exec -- docker run x -- y` gives docker exactly `run x -- y` — is
            \\forwarded verbatim.
            \\
            \\Options:
            \\  --prod           Exclude development dependencies
            \\  --dev            Include development dependencies (default)
            \\  --interpreter <i> Override interpreter
            \\  --json           Output results as JSON
            \\  --global         Run command from the global tools environment
            \\
        , .{});
    }

    pub fn run(self: ExecCommand, ctx: *router.Context) !void {
        const allocator = ctx.allocator;
        const io = ctx.io;
        const stdout = ctx.stdout;
        const env = ctx.env;

        var emitter_obj = if (self.json) ndjson.Emitter.init(allocator, stdout, name) else null;
        const emitter = if (emitter_obj) |*e| e else null;

        if (self.positionals.len == 0) {
            if (emitter) |e| {
                try e.emit(io, .ERROR, "args", "error.CommandRequired", .{});
            } else {
                try stdout.print("Error: command required.\n", .{});
            }
            return error.CommandRequired;
        }

        if (emitter) |e| {
            try e.emit(io, .START, name, "begin", .{ .argv = self.positionals });
        }

        const global_project = if (self.global) try @import("global_tools.zig").enterProject(allocator, env, io) else null;
        defer if (global_project) |gp| @import("global_tools.zig").leaveProject(allocator, io, gp);

        // Recursion protection
        const depth_str = env.get("MOONSTONE_EXEC_DEPTH") orelse "0";
        const depth = std.fmt.parseInt(u32, depth_str, 10) catch 0;
        if (depth > 10) return error.InfiniteRecursion;

        var run_env = (if (ctx.working_directory) |root|
            moonstone.project.run_env.get_run_env_at_root(allocator, io, root, env)
        else
            moonstone.project.run_env.get_run_env(allocator, io, ".", env)) catch |err| {
            if (self.global and err == error.NoActiveEnvironment) {
                if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                ctx.error_detail = .{ .message = .{ .msg = try allocator.dupe(u8, "global tools environment is not synced; install a tool with `moon add --global --tool <pkg>` first") } };
            }
            return err;
        };
        defer run_env.deinit();

        const depth_val = try std.fmt.allocPrint(allocator, "{d}", .{depth + 1});
        defer allocator.free(depth_val);
        try run_env.env_map.put("MOONSTONE_EXEC_DEPTH", depth_val);

        // Check for isolated runtime env metadata for this binary. "bin-runtime"
        // holds a genuinely isolated interpreter (runtime differs from the
        // project's); "bin-deps" (see linker.zig's tool/public-bin loops)
        // holds the same-runtime case's own transitive `role=runtime`
        // closure, which the project's own `share/lua/` never includes since
        // it's only ever built from the PROJECT's own declared dependencies.
        // A binary can have either, both, or neither.
        const scope_project_root = ctx.working_directory orelse ".";
        try applyBinScopeEnv(allocator, io, &run_env, scope_project_root, "bin-runtime", self.positionals[0]);
        try applyBinScopeEnv(allocator, io, &run_env, scope_project_root, "bin-deps", self.positionals[0]);

        // Filter out shims directory from PATH to avoid looping back to them if absolute resolution fails
        const paths = try moonstone.platform.fs.resolve_moonstone(allocator, env, io);
        defer {
            var p = paths;
            p.deinit(allocator);
        }

        const real_shims = std.Io.Dir.cwd().realPathFileAlloc(io, paths.shims, allocator) catch try allocator.dupe(u8, paths.shims);
        defer allocator.free(real_shims);

        if (run_env.env_map.get("PATH")) |path_val| {
            var new_path = std.ArrayList(u8).empty;
            defer new_path.deinit(allocator);

            var it = std.mem.splitScalar(u8, path_val, pathSeparator());
            var first = true;
            while (it.next()) |p| {
                if (p.len == 0 or !std.fs.path.isAbsolute(p)) continue;
                const real_p = std.Io.Dir.cwd().realPathFileAlloc(io, p, allocator) catch try allocator.dupe(u8, p);
                defer allocator.free(real_p);

                if (std.mem.eql(u8, real_p, real_shims)) continue;
                if (!first) try new_path.append(allocator, pathSeparator());
                try new_path.appendSlice(allocator, p);
                first = false;
            }
            try run_env.env_map.put("PATH", new_path.items);
        }

        var argv = try allocator.dupe([]const u8, self.positionals);
        defer allocator.free(argv);

        // Try to resolve executable in environment's bin directory first
        if (try moonstone.platform.executable.resolveInDirectory(allocator, io, run_env.bin_path, self.positionals[0])) |bin_exec| {
            defer allocator.free(bin_exec);
            // In runtime mode, verify the binary is not dev-only
            var allow = true;
            if (!self.dev) {
                allow = moonstone.project.run_env.isEnvEntryAllowed(allocator, io, ".", self.positionals[0], .runtime) catch true;
            }
            if (allow) {
                argv[0] = try allocator.dupe(u8, bin_exec);
            } else {
                if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "'{s}' is a development-only binary. Use 'moon exec --dev {s}' to run it.", .{ self.positionals[0], self.positionals[0] }) } };
                return error.DevOnlyBinary;
            }
        } else {
            // If we are trying to run 'lua' or 'luac' and we didn't find them in the bin dir,
            // we should NOT fallback to bare name if we are called from a shim.
            if (depth > 0 and (std.mem.eql(u8, self.positionals[0], "lua") or std.mem.eql(u8, self.positionals[0], "luac"))) {
                return error.FileNotFound;
            }
        }

        // Workaround: std.process.spawn uses parent PATH for expand_arg0 resolution,
        // ignoring environ_map PATH. Manually search PATH from run_env.env_map.
        if (!std.fs.path.isAbsolute(argv[0])) {
            if (run_env.env_map.get("PATH")) |path_val| {
                var path_it = std.mem.splitScalar(u8, path_val, pathSeparator());
                while (path_it.next()) |dir| {
                    if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
                    if (try moonstone.platform.executable.resolveInDirectory(allocator, io, dir, self.positionals[0])) |candidate| {
                        defer allocator.free(candidate);
                        argv[0] = try allocator.dupe(u8, candidate);
                        break;
                    }
                }
            }
        }

        // Canonicalize argv[0] to an absolute path before any CWD change below:
        // it may still be relative to the environment root that was resolved
        // it (e.g. run_env.bin_path is built from "." for the current
        // project), and both std.process.replace and std.process.spawn below
        // resolve a non-absolute argv[0] against whatever the CURRENT process
        // CWD is at the moment they run, not the CWD it was resolved against.
        if (!std.fs.path.isAbsolute(argv[0])) {
            const abs_argv0 = std.Io.Dir.cwd().realPathFileAlloc(io, argv[0], allocator) catch null;
            if (abs_argv0) |resolved| argv[0] = resolved;
        }

        var prepared_argv = try moonstone.platform.process.prepareArgv(allocator, argv);
        defer prepared_argv.deinit(allocator);

        try stdout.flush();

        if (emitter) |e| {
            try e.emit(io, .STATUS, "exec", "starting", .{ .resolved_argv = prepared_argv.argv });
            try e.terminate(io, name, "executing", .{});
            try stdout.flush();
        }

        // `moon exec --global` temporarily changes the process CWD to the
        // internal global-tools bookkeeping project (see enterProject) so
        // its own environment resolution above works. That CWD change must
        // not leak into the child: restore the caller's real CWD right
        // before actually running it, so a relative positional argument the
        // user typed (e.g. `hydronium-create ./my-app`) resolves against
        // their own shell, not moonstone's internal bookkeeping directory.
        // `leaveProject`'s `defer` is too late for this -- std.process.replace
        // never returns on success, so it would never even run.
        if (global_project) |gp| {
            std.process.setCurrentPath(io, gp.previous) catch {};
        }

        if (comptime std.process.can_replace) {
            // Replace this process with the child. Signals (SIGINT, SIGTERM,
            // etc.) are delivered directly to the child, avoiding orphaned
            // process trees when the user presses Ctrl+C.
            const err = std.process.replace(io, .{
                .argv = prepared_argv.argv,
                .environ_map = &run_env.env_map,
                .expand_arg0 = .expand,
            });
            return self.reportSpawnFailure(ctx, io, argv[0], err);
        }

        var child = std.process.spawn(io, .{
            .argv = prepared_argv.argv,
            .environ_map = &run_env.env_map,
            .expand_arg0 = .expand,
        }) catch |err| {
            return self.reportSpawnFailure(ctx, io, argv[0], err);
        };
        const wait_result = try child.wait(io);
        if (wait_result != .exited or wait_result.exited != 0) {
            std.process.exit(if (wait_result == .exited) @intCast(wait_result.exited) else 1);
        }
    }

    /// Turn a raw spawn failure into an actionable message. `execve` reports the
    /// kernel's verdict, not the reason: AccessDenied on a package binary almost
    /// always means the file shipped without its execute bit, and FileNotFound on
    /// a name containing a package's shape usually means a package name was typed
    /// where a command name belongs. Unrecognized errors pass through untouched.
    fn reportSpawnFailure(
        self: ExecCommand,
        ctx: *router.Context,
        io: std.Io,
        resolved_path: []const u8,
        err: anyerror,
    ) anyerror {
        const allocator = ctx.allocator;
        const command = self.positionals[0];

        const message: []u8 = switch (err) {
            error.FileNotFound => blk: {
                if (providedBinsForPackage(allocator, io, ctx.working_directory, command)) |bins| {
                    defer allocator.free(bins);
                    break :blk std.fmt.allocPrint(
                        allocator,
                        "command not found: '{s}' (did you mean the bin it provides: {s}?)",
                        .{ command, bins },
                    ) catch return err;
                }
                break :blk std.fmt.allocPrint(allocator, "command not found: '{s}'", .{command}) catch return err;
            },
            error.AccessDenied => nonExecutableDiagnostic(allocator, io, command, resolved_path) orelse
                (std.fmt.allocPrint(
                    allocator,
                    "cannot execute '{s}' ({s}): permission denied",
                    .{ command, resolved_path },
                ) catch return err),
            else => return err,
        };

        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
        ctx.error_detail = .{ .message = .{ .msg = message } };
        return if (err == error.FileNotFound) error.CommandNotFound else err;
    }
};
