const std = @import("std");
const moonstone = @import("moonstone");
const ndjson = @import("ndjson.zig");
const router = @import("../router.zig");

pub const RunCommand = struct {
    pub const name = "run";
    pub const description = "Run a project-relative Lua file";
    pub const forward_after_path = true;

    positionals: []const []const u8 = &.{},
    list: bool = false,
    json: bool = false,

    pub fn printHelp(stdout: *std.Io.Writer) !void {
        try stdout.writeAll(
            \\Usage: moon run <path.lua> [--] [args...]
            \\       moon run --list [--json]
            \\
            \\Run a Lua file from the project root with the project's interpreter.
            \\After the path, an optional -- is consumed and all other arguments
            \\pass directly to Lua. Use -- -- to forward a literal leading --.
            \\Named [scripts] commands have moved to explicit Lua files.
            \\Use moon exec -- <command> for other executables.
            \\
            \\  --list    List src/main.lua and Lua files under scripts/ in sorted order
            \\  --json    Emit NDJSON discovery events with --list
            \\
            \\Example: moon run scripts/check.lua --verbose
            \\
        );
    }

    pub fn complete(args: []const []const u8, ctx: *router.Context) anyerror![]const []const u8 {
        if (args.len > 1) return &.{};
        const root = moonstone.project.discovery.findRoot(ctx.allocator, ctx.io, ctx.working_directory orelse ".") catch return &.{};
        defer root.deinit(ctx.allocator);
        return discover(ctx, root.path, if (args.len == 0) "" else args[0]);
    }

    fn fail(self: RunCommand, ctx: *router.Context, message: []const u8) !void {
        if (self.json) {
            var emitter = ndjson.Emitter.init(ctx.allocator, ctx.stdout, name);
            try emitter.fail(ctx.io, name, "InvalidScript", .{ .message = message });
        } else {
            try ctx.stderr.print("Error: {s}\n", .{message});
            try ctx.stderr.flush();
        }
        return error.AlreadyReported;
    }

    pub fn run(self: RunCommand, ctx: *router.Context) !void {
        const allocator = ctx.allocator;
        const io = ctx.io;
        if (self.list and self.positionals.len != 0) return self.fail(ctx, "--list does not take a script path.");
        if (!self.list and self.json) return self.fail(ctx, "Use --json with --list. Place script flags after the Lua path.");
        if (!self.list and self.positionals.len == 0) return self.fail(ctx, "Provide a project-relative .lua file or use moon run --list.");

        const root = try moonstone.project.discovery.enterRoot(allocator, io, ctx.working_directory orelse ".");
        defer root.deinit(allocator);
        if (self.list) {
            const paths = try discover(ctx, root.path, "");
            defer freePaths(allocator, paths);
            if (self.json) {
                var emitter = ndjson.Emitter.init(allocator, ctx.stdout, name);
                try emitter.emit(io, .START, name, "begin", .{});
                try emitter.terminate(io, name, "ok", .{ .scripts = paths });
            } else for (paths) |path| try ctx.stdout.print("{s}\n", .{path});
            return;
        }

        const script = self.positionals[0];
        if (!std.mem.endsWith(u8, script, ".lua")) return self.fail(ctx, "moon run no longer executes named [scripts] or shell tasks. Pass a Lua file, e.g. moon run scripts/build.lua, or use moon exec -- <command>.");
        if (!validRelative(script)) return self.fail(ctx, "Use a project-relative .lua path without '..'.");
        if (!try isProjectFile(allocator, io, root.path, script)) return self.fail(ctx, "Expected an existing .lua file inside this project. Use moon run --list to discover scripts.");

        const editor = moonstone.project.manifest_editor;
        var project = try editor.load(allocator, io, std.Io.Limit.limited(editor.default_limit));
        defer project.deinit(allocator);
        var env = moonstone.project.run_env.forProjectFile(allocator, io, root.path, ctx.env, &project.manifest) catch |err| switch (err) {
            error.NoActiveEnvironment => return self.fail(ctx, "This project has no usable environment. Run moon sync."),
            error.StaleProjectRuntime => return self.fail(ctx, "The installed interpreter differs from moonstone.toml. Run moon sync."),
            else => return err,
        };
        defer env.deinit();
        const lua = try moonstone.platform.executable.resolveInDirectory(allocator, io, env.bin_path, "lua") orelse return self.fail(ctx, "Project Lua runtime missing. Run moon sync.");
        defer allocator.free(lua);
        const argv = try allocator.alloc([]const u8, self.positionals.len + 2);
        defer allocator.free(argv);
        argv[0] = lua;
        argv[1] = "--";
        @memcpy(argv[2..], self.positionals);
        try ctx.stdout.flush();
        if (comptime std.process.can_replace) {
            return std.process.replace(io, .{ .argv = argv, .environ_map = &env.env_map });
        }
        var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env.env_map });
        switch (try child.wait(io)) {
            .exited => |code| if (code != 0) std.process.exit(@intCast(code)),
            else => return error.ScriptTerminated,
        }
    }
};

fn validRelative(path: []const u8) bool {
    if (std.fs.path.isAbsoluteWindows(path) or std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn isProjectFile(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) !bool {
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer allocator.free(resolved);
    if (!std.mem.startsWith(u8, resolved, root) or resolved.len <= root.len) return false;
    if (root[root.len - 1] != std.fs.path.sep and resolved[root.len] != std.fs.path.sep) return false;
    return (try std.Io.Dir.cwd().statFile(io, resolved, .{})).kind == .file;
}

fn freePaths(allocator: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

fn byPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn discover(ctx: *router.Context, root: []const u8, prefix: []const u8) ![]const []const u8 {
    const allocator = ctx.allocator;
    var paths = std.ArrayList([]const u8).empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    const main = "src/main.lua";
    const absolute = try std.fs.path.join(allocator, &.{ root, main });
    defer allocator.free(absolute);
    if (std.mem.startsWith(u8, main, prefix) and try isProjectFile(allocator, ctx.io, root, absolute))
        try paths.append(allocator, try allocator.dupe(u8, main));
    var project = try std.Io.Dir.cwd().openDir(ctx.io, root, .{});
    defer project.close(ctx.io);
    var dir = project.openDir(ctx.io, "scripts", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return paths.toOwnedSlice(allocator),
        else => return err,
    };
    defer dir.close(ctx.io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(ctx.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".lua")) continue;
        const path = try std.fmt.allocPrint(allocator, "scripts/{s}", .{entry.path});
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        if (std.mem.startsWith(u8, path, prefix) and validRelative(path)) {
            try paths.append(allocator, path);
        } else allocator.free(path);
    }
    std.mem.sort([]const u8, paths.items, {}, byPath);
    return paths.toOwnedSlice(allocator);
}

test "run rejects absolute paths and parent components on either platform" {
    for ([_][]const u8{ "/tmp/a.lua", "C:\\a.lua", "../a.lua", "scripts/../a.lua", "..\\a.lua" }) |path|
        try std.testing.expect(!validRelative(path));
    try std.testing.expect(validRelative("scripts/nested/test file.lua"));
}
