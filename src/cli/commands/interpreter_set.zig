const std = @import("std");
const moonstone = @import("moonstone");
const ndjson = @import("ndjson.zig");
const router = @import("../router.zig");
const command_mod = @import("command.zig");

pub const InterpreterSetCommand = RuntimeSelection("use");
pub const LegacySetCommand = RuntimeSelection("set");

fn RuntimeSelection(comptime verb: []const u8) type {
    return struct {
        pub const name = verb;
        pub const description = "Select project or global Lua runtime";

        positionals: []const []const u8 = &.{},
        target: ?[]const u8 = null,
        global: bool = false,
        sync: bool = true,
        no_sync: bool = false,
        save: bool = true,
        no_save: bool = false,
        json: bool = false,

        pub fn printHelp(stdout: *std.Io.Writer) !void {
            try stdout.print(
                \\Usage: moon use <spec> [flags]
                \\
                \\Save the project interpreter in moonstone.toml and sync by default.
                \\
                \\Arguments:
                \\  <spec>           Interpreter spec (e.g. lua@5.4, luajit@2.1)
                \\
                \\Flags:
                \\  --global         Set as the global default interpreter
                \\  --target <t>     Target triple
                \\  --no-sync        Save project selection without running sync
                \\  --no-save        Do not update moonstone.toml (project only)
                \\  --json           Emit newline-delimited JSON events
                \\
            , .{});
        }

        pub fn complete(args: []const []const u8, ctx: *router.Context) anyerror![]const []const u8 {
            const current = if (args.len > 0) args[args.len - 1] else "";
            if (std.mem.startsWith(u8, current, "--")) return &.{};

            var list = std.ArrayList([]const u8).empty;
            var seen = std.StringHashMap(void).init(ctx.allocator);
            defer seen.deinit();

            try appendInstalledInterpreters(ctx, current, &list, &seen);

            const defaults = [_][]const u8{ "lua@5.1", "lua@5.2", "lua@5.3", "lua@5.4", "luajit@2.1" };
            for (defaults) |spec| try appendSuggestion(ctx.allocator, &list, &seen, current, spec);

            return list.toOwnedSlice(ctx.allocator);
        }

        fn appendInstalledInterpreters(ctx: *router.Context, prefix: []const u8, list: *std.ArrayList([]const u8), seen: *std.StringHashMap(void)) !void {
            const paths = moonstone.platform.fs.resolve_moonstone(ctx.allocator, ctx.env, ctx.io) catch return;
            var mutable_paths = paths;
            defer mutable_paths.deinit(ctx.allocator);

            const index_db_path = try std.fs.path.join(ctx.allocator, &.{ paths.index, "index.sqlite" });
            defer ctx.allocator.free(index_db_path);
            const index_db_path_z = try ctx.allocator.dupeZ(u8, index_db_path);
            defer ctx.allocator.free(index_db_path_z);

            var idx = moonstone.store.driver.StoreDriver.init(ctx.allocator, index_db_path_z) catch return;
            defer idx.deinit();

            const c = moonstone.store.driver.c;
            const sql = "SELECT DISTINCT name, version FROM artifacts WHERE kind = 'runtime' ORDER BY name, version DESC;";
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(idx.db, sql, -1, &stmt, null) != c.SQLITE_OK) return;
            defer _ = c.sqlite3_finalize(stmt);

            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                var interpreter_name = std.mem.span(c.sqlite3_column_text(stmt, 0));
                const version = std.mem.span(c.sqlite3_column_text(stmt, 1));
                if (std.mem.startsWith(u8, interpreter_name, "moonstone/")) interpreter_name = interpreter_name["moonstone/".len..];
                const spec = try std.fmt.allocPrint(ctx.allocator, "{s}@{s}", .{ interpreter_name, version });
                defer ctx.allocator.free(spec);
                try appendSuggestion(ctx.allocator, list, seen, prefix, spec);
            }
        }

        fn appendSuggestion(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), seen: *std.StringHashMap(void), prefix: []const u8, suggestion: []const u8) !void {
            if (prefix.len > 0 and !std.mem.startsWith(u8, suggestion, prefix)) return;
            if (seen.contains(suggestion)) return;
            const owned = try allocator.dupe(u8, suggestion);
            try seen.put(owned, {});
            try list.append(allocator, owned);
        }

        pub fn run(self: @This(), ctx: *router.Context) !void {
            const allocator = ctx.allocator;
            const io = ctx.io;
            const stdout = ctx.stdout;

            const emitter = if (self.json) ctx.events(name) else null;

            if (self.positionals.len != 1) {
                ctx.error_detail = .{ .message = .{ .msg = "interpreter spec required (e.g. lua@5.4)" } };
                return error.MissingArgument;
            }
            const spec = self.positionals[0];

            if (emitter) |e| {
                try e.emit(io, .START, name, "begin", .{ .spec = spec, .global = self.global });
            }

            var interpreter_name: []const u8 = "lua";
            var version = spec;
            if (std.mem.indexOfScalar(u8, spec, '@')) |pos| {
                interpreter_name = spec[0..pos];
                version = spec[pos + 1 ..];
            }

            if (interpreter_name.len == 0 or version.len == 0) return error.InvalidInterpreterSpec;
            var requested_range = try moonstone.domain.semver.VersionRange.parse(allocator, version);
            defer requested_range.deinit(allocator);

            if (@import("runtime_spec.zig").isOfficial(interpreter_name)) interpreter_name = std.fs.path.basename(interpreter_name);

            if (self.global) {
                try self.runGlobal(ctx, interpreter_name, version, emitter);
                return;
            }

            const project_root = try moonstone.project.discovery.enterRoot(allocator, io, ".");
            defer project_root.deinit(allocator);

            const toml_path = "moonstone.toml";
            const content = std.Io.Dir.cwd().readFileAlloc(io, toml_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
                if (err == error.FileNotFound) {
                    if (emitter == null) {
                        try stdout.print("Error: moonstone.toml not found. Did you mean `moon use --global`?\n", .{});
                    }
                    return error.FileNotFound;
                }
                return err;
            };
            defer allocator.free(content);

            var mt = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, content);
            defer mt.deinit(allocator);

            const effective_save = self.save and !self.no_save;
            if (effective_save) {
                allocator.free(mt.runtime.name);
                allocator.free(mt.runtime.version);
                allocator.free(mt.runtime.abi);

                const interpreter_abi = try moonstone.domain.manifest.inferRuntimeAbi(allocator, interpreter_name, version);

                mt.runtime.name = try allocator.dupe(u8, interpreter_name);
                mt.runtime.version = try allocator.dupe(u8, version);
                mt.runtime.abi = interpreter_abi;

                const toml_file = try std.Io.Dir.cwd().createFile(io, toml_path, .{});
                defer toml_file.close(io);

                var aw = std.Io.Writer.Allocating.init(allocator);
                defer aw.deinit();
                try mt.serialize(allocator, &aw.writer);
                try aw.writer.flush();
                try toml_file.writeStreamingAll(io, aw.writer.buffer[0..aw.writer.end]);

                // TODO(interpreter-luarc): update .luarc.json workspace targets when the project interpreter changes.

                if (emitter) |e| {
                    try e.emit(io, .STATUS, "manifest", "written", .{ .interpreter = version, .abi = interpreter_abi });
                } else {
                    try stdout.print("Project interpreter updated to {s} {s}.\n", .{ interpreter_name, version });
                }
            }

            const effective_sync = self.sync and !self.no_sync;
            if (effective_sync) {
                if (emitter == null) {
                    try @import("command.zig").progress(stdout, "Running sync...\n", .{});
                }
                const sync_command = @import("sync.zig").sync_command{ .json = self.json, .target_arg = self.target };
                try sync_command.run(ctx);
            }
            if (emitter) |e| {
                try e.terminate(io, name, "ok", .{ .version = version, .env_regenerated = effective_sync });
            }
        }

        fn runGlobal(self: @This(), ctx: *router.Context, interpreter_name: []const u8, version: []const u8, emitter: ?*ndjson.Emitter) !void {
            if (self.no_save or self.no_sync or !self.save or !self.sync) return error.UnsupportedRuntimeOption;
            const allocator = ctx.allocator;
            const io = ctx.io;
            const stdout = ctx.stdout;
            const env = ctx.env;

            const paths = try moonstone.platform.fs.resolve_moonstone(allocator, env, io);
            defer {
                var p = paths;
                p.deinit(allocator);
            }

            try std.Io.Dir.cwd().createDirPath(io, paths.index);
            const index_db_path = try std.fs.path.join(allocator, &.{ paths.index, "index.sqlite" });
            defer allocator.free(index_db_path);
            const index_db_path_z = try allocator.dupeZ(u8, index_db_path);
            defer allocator.free(index_db_path_z);

            var idx = try moonstone.store.driver.StoreDriver.init(allocator, index_db_path_z);
            defer idx.deinit();

            const registries = try moonstone.registry.resolver.resolve(allocator, io, env);
            defer moonstone.registry.core.deinitResolved(registries, allocator);

            var resolver = moonstone.resolution.coordinator.Coordinator{ .allocator = allocator, .io = io };
            var resolve_cb_ctx = @import("command.zig").ResolveCallbackContext{
                .io = io,
                .stdout = stdout,
                .emitter = emitter,
                .is_tty = @import("../progress.zig").supportsInteractive(io, env, false),
                .env = env,
                .use_stderr = false,
            };

            const rt_res = try resolver.resolve(moonstone.domain.package_spec.canonicalOfficialRuntime(interpreter_name), version, idx, registries, .{
                .target = self.target,
                .on_event = @import("command.zig").onResolveEvent,
                .on_event_context = &resolve_cb_ctx,
            }, env);
            defer {
                var r = rt_res;
                r.deinit(allocator);
            }

            if (rt_res.kind != .runtime) return error.ExpectedRuntimePackage;
            if (rt_res.location == .remote) {
                var mat = moonstone.materialization.materializer.Materializer{
                    .allocator = allocator,
                    .io = io,
                    .environ_map = env,
                    .on_event = @import("command.zig").onResolveEvent,
                    .on_event_context = &resolve_cb_ctx,
                };
                const m = switch (rt_res.origin) {
                    .moonstone_registry => |origin| try mat.materialize_remote(origin.url, origin.token, origin.descriptor_path, rt_res.remote_desc.?, origin.artifact_idx),
                    else => return error.UnsupportedOriginForInterpreter,
                };
                m.deinit(allocator);
            }
            const full_spec = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ interpreter_name, rt_res.version });
            defer allocator.free(full_spec);
            try @import("config_settings.zig").setDefaultRuntime(ctx, full_spec);

            if (emitter) |e| {
                try e.terminate(io, name, "ok", .{ .version = rt_res.version, .global = true });
            } else {
                try stdout.print("Global default interpreter updated to {s}.\n", .{rt_res.version});
            }
        }
    };
}
