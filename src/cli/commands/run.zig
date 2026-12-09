const std = @import("std");
const moonstone = @import("moonstone");
const ndjson = @import("ndjson.zig");
const router = @import("../router.zig");
const command_mod = @import("command.zig");

pub const RunCommand = struct {
    pub const name = "run";
    pub const description = "Run a named script from moonstone.toml";

    positionals: []const []const u8 = &.{},
    prod: bool = false,
    dev: bool = true,
    interpreter: ?[]const u8 = null,
    json: bool = false,

    pub fn printHelp(stdout: *std.Io.Writer) !void {
        try stdout.writeAll(
            \\Usage: moon run <script-name> [-- [args...]]
            \\
            \\Run a named command from moonstone.toml inside the project environment.
            \\Plain commands forward arguments automatically on every platform.
            \\Use { shell = "..." } for explicit host-shell expressions.
            \\
            \\Flags:
            \\  --prod           Exclude development dependencies
            \\  --dev            Include development dependencies (default)
            \\  --interpreter <i> Override interpreter
            \\  --json           Emit newline-delimited JSON events
            \\
        );
    }

    pub fn complete(args: []const []const u8, ctx: *router.Context) anyerror![]const []const u8 {
        const current = if (args.len > 0) args[args.len - 1] else "";
        if (std.mem.startsWith(u8, current, "--")) return &.{};

        const content = std.Io.Dir.cwd().readFileAlloc(ctx.io, "moonstone.toml", ctx.allocator, std.Io.Limit.limited(1024 * 1024)) catch return &.{};
        defer ctx.allocator.free(content);
        var mt = moonstone.domain.manifest.MoonstoneToml.parse(ctx.allocator, content) catch return &.{};
        defer mt.deinit(ctx.allocator);

        var list = std.ArrayList([]const u8).empty;
        for (mt.scripts.items) |script| {
            const script_name = script.name;
            if (current.len == 0 or std.mem.startsWith(u8, script_name, current)) {
                try list.append(ctx.allocator, try ctx.allocator.dupe(u8, script_name));
            }
        }
        return list.toOwnedSlice(ctx.allocator);
    }

    pub fn run(self: RunCommand, ctx: *router.Context) !void {
        const allocator = ctx.allocator;
        const io = ctx.io;
        const stdout = ctx.stdout;
        const env = ctx.env;

        const start_path = ctx.working_directory orelse ".";
        const project_root = try moonstone.project.discovery.enterRoot(allocator, io, start_path);
        defer project_root.deinit(allocator);

        var emitter_obj = if (self.json) ndjson.Emitter.init(allocator, stdout, name) else null;
        const emitter = if (emitter_obj) |*e| e else null;

        if (self.positionals.len == 0) {
            if (emitter) |e| {
                try e.fail(io, "args", "error.ScriptRequired", .{});
                return command_mod.CommonError.AlreadyReported;
            } else {
                try stdout.print("Error: script name required.\n", .{});
                return error.ScriptRequired;
            }
        }
        const s_name = self.positionals[0];
        const script_args = self.positionals[1..];

        if (emitter) |e| {
            try e.emit(io, .START, name, "begin", .{ .script = s_name, .args = script_args });
        }

        const content = try std.Io.Dir.cwd().readFileAlloc(io, "moonstone.toml", allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(content);

        var mt = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, content);
        defer mt.deinit(allocator);

        if (mt.findScript(s_name) == null) {
            if (ctx.error_detail) |*old| old.deinit(allocator);
            ctx.error_detail = .{ .script_not_found = .{ .name = try allocator.dupe(u8, s_name) } };
            return error.ScriptNotFound;
        }

        if (emitter == null) {
            try stdout.print("> {s}\n\n", .{s_name});
            try stdout.flush();
        }

        var run_env = if (ctx.working_directory != null)
            try moonstone.project.run_env.get_run_env_at_root(allocator, io, project_root.path, env)
        else
            try moonstone.project.run_env.get_run_env(allocator, io, ".", env);
        defer run_env.deinit();

        // A plain script runs its first word the way `moon exec` would, so a
        // tool gets its own scope here too (POSIX launchers already carry it;
        // this covers Windows and keeps both entry points identical). A
        // command that does not parse is left to the executor, which reports
        // it with its own guidance.
        if (mt.findScript(s_name)) |script| if (!script.shell) {
            if (moonstone.domain.script.commandArgv(allocator, script.command)) |command| {
                defer moonstone.domain.script.freeArgv(allocator, command);
                const exec_cmd = @import("exec.zig");
                try exec_cmd.applyBinScopeEnv(allocator, io, &run_env, project_root.path, "bin-runtime", command[0]);
                try exec_cmd.applyBinScopeEnv(allocator, io, &run_env, project_root.path, "bin-deps", command[0]);
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            }
        };

        const result = moonstone.project.script_executor.run(allocator, io, &mt, s_name, script_args, .{
            .environ_map = &run_env.env_map,
        }) catch |err| {
            if (emitter) |e| {
                try e.fail(io, s_name, @errorName(err), .{});
                return command_mod.CommonError.AlreadyReported;
            }
            if (err == error.ScriptRequiresExplicitShell or err == error.ScriptArgumentsForwardAutomatically) {
                try stdout.writeAll("Plain scripts forward arguments automatically. Remove \"$@\"/%* from ordinary commands; put shell expressions in { shell = \"...\" }.\n");
            }
            try stdout.print("Error: script '{s}' failed: {s}\n", .{ s_name, @errorName(err) });
            return err;
        };
        switch (result) {
            .success => {},
            .exit_code => |code| std.process.exit(code),
            .signaled => return error.ScriptTerminated,
        }

        if (emitter) |e| {
            try e.terminate(io, name, "ok", .{ .script = s_name, .args = script_args });
        }
    }
};

test "RunCommand script name completions use the dotted-key-safe grammar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, "moonstone.toml",
        \\[project]
        \\name = "meteorite"
        \\version = "0.1.0"
        \\
        \\manifest_version = 2
        \\[scripts]
        \\bench-fast = "lua bench/fast.lua"
        \\bench-slow = "lua bench/slow.lua"
        \\test-unit = "lua test/unit.lua"
    );

    const old_cwd = try std.process.currentPath(allocator);
    defer allocator.free(old_cwd);

    try tmp.dir.setAsCwd(io);
    defer std.process.setCurrentPath(old_cwd) catch {};

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();

    var ctx = router.Context{
        .allocator = allocator,
        .io = io,
        .env = &env_map,
        .stdout = undefined,
        .stderr = undefined,
    };

    const comps = try RunCommand.complete(&.{"bench"}, &ctx);
    defer {
        for (comps) |c| allocator.free(c);
        allocator.free(comps);
    }

    try std.testing.expectEqual(@as(usize, 2), comps.len);
    var found_fast = false;
    var found_slow = false;
    for (comps) |c| {
        if (std.mem.eql(u8, c, "bench-fast")) found_fast = true;
        if (std.mem.eql(u8, c, "bench-slow")) found_slow = true;
    }
    try std.testing.expect(found_fast);
    try std.testing.expect(found_slow);
}
