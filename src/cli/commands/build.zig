const std = @import("std");
const moonstone = @import("moonstone");
const router = @import("../router.zig");

/// `moon build`: build the project's declared Lua C modules
/// (`[[build.lua_cmodule]]`) for one target and stage them for packaging.
pub const BuildCommand = struct {
    pub const name = "build";
    pub const description = "Build the declared Lua C modules for one target";
    target: ?[]const u8 = null,
    out: ?[]const u8 = null,
    json: bool = false,

    pub fn printHelp(stdout: *std.Io.Writer) !void {
        try stdout.writeAll(
            \\Usage: moon build [--target <triple>] [--out <dir>] [--json]
            \\
            \\Build every Lua C module the project declares in [[build.lua_cmodule]]
            \\for one target (default: the host) and copy each to
            \\<out>/<target>/lib/<module path>.<so|dll> (default out: dist/native).
            \\Lua C modules use .dll on Windows targets and .so elsewhere, macOS
            \\included. `moon sync` already builds them for the host; this command
            \\stages release builds for per-target registry artifacts.
            \\
            \\The builder (cargo) runs with your environment: cross targets need the
            \\Rust target (rustup target add) and a linker for it, configured in
            \\.cargo/config.toml or CARGO_TARGET_<TRIPLE>_LINKER.
            \\
            \\  --target <triple>  Moonstone target, e.g. x86_64-linux-gnu, aarch64-macos,
            \\                     x86_64-windows-gnu
            \\  --out <dir>        Staging directory (default dist/native)
            \\  --json             Print the moonstone:native-build:v1 contract
            \\
        );
    }

    pub fn run(self: BuildCommand, ctx: *router.Context) !void {
        const allocator = ctx.allocator;
        const io = ctx.io;
        const target_mod = moonstone.platform.target;
        const native_build = moonstone.project.native_build;

        const host = target_mod.hostTargetLiteral();
        const target = self.target orelse host;
        target_mod.validate(target) catch {
            moonstone.diagnostics.error_context.setFmt(allocator, "Unknown target '{s}'. Supported: x86_64-linux-gnu, aarch64-linux-gnu, riscv64-linux-gnu, x86_64-macos, aarch64-macos, x86_64-windows-gnu, aarch64-windows-gnu, x86_64-windows-msvc, aarch64-windows-msvc, x86_64-freebsd, aarch64-freebsd.", .{target});
            return error.UnsupportedTarget;
        };

        const root = try moonstone.project.discovery.findRoot(allocator, io, ctx.working_directory orelse ".");
        defer root.deinit(allocator);
        const manifest_path = try std.fs.path.join(allocator, &.{ root.path, "moonstone.toml" });
        defer allocator.free(manifest_path);
        const content = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(content);
        var parsed = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, content);
        defer parsed.deinit(allocator);

        const built = try native_build.buildDeclared(
            allocator,
            io,
            parsed.package.name,
            root.path,
            if (std.mem.eql(u8, target, host)) null else target,
            ctx.env,
        );
        defer built.deinit(allocator);

        const out_rel = self.out orelse "dist/native";
        const out_root = if (std.fs.path.isAbsolute(out_rel))
            try allocator.dupe(u8, out_rel)
        else
            try std.fs.path.join(allocator, &.{ root.path, out_rel });
        defer allocator.free(out_root);
        const lib_dir = try std.fs.path.join(allocator, &.{ out_root, target, "lib" });
        defer allocator.free(lib_dir);

        const extension = native_build.moduleExtensionForTarget(target);
        const Staged = struct { dest: []const u8, rel: []const u8 };
        var staged = std.ArrayList(Staged).empty;
        defer {
            for (staged.items) |item| {
                allocator.free(item.dest);
                allocator.free(item.rel);
            }
            staged.deinit(allocator);
        }
        for (built.items) |module| {
            const slash_name = try std.mem.replaceOwned(u8, allocator, module.name, ".", "/");
            defer allocator.free(slash_name);
            const rel = try std.fmt.allocPrint(allocator, "{s}{s}", .{ slash_name, extension });
            errdefer allocator.free(rel);
            const dest = try std.fs.path.join(allocator, &.{ lib_dir, rel });
            errdefer allocator.free(dest);
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(dest).?);
            try std.Io.Dir.cwd().copyFile(module.source_path, std.Io.Dir.cwd(), dest, io, .{ .replace = true });
            try staged.append(allocator, .{ .dest = dest, .rel = rel });
        }

        if (self.json) {
            try ctx.stdout.writeAll("{\"contract\":\"moonstone:native-build:v1\",\"package\":");
            try std.json.Stringify.value(parsed.package.name, .{}, ctx.stdout);
            try ctx.stdout.writeAll(",\"target\":");
            try std.json.Stringify.value(target, .{}, ctx.stdout);
            try ctx.stdout.writeAll(",\"lib_dir\":");
            try std.json.Stringify.value(lib_dir, .{}, ctx.stdout);
            try ctx.stdout.writeAll(",\"modules\":[");
            for (built.items, staged.items, 0..) |module, item, i| {
                if (i > 0) try ctx.stdout.writeAll(",");
                try std.json.Stringify.value(.{
                    .name = module.name,
                    .path = item.rel,
                    .staged = item.dest,
                    .built = module.source_path,
                }, .{}, ctx.stdout);
            }
            try ctx.stdout.writeAll("]}\n");
        } else if (built.items.len == 0) {
            try ctx.stdout.print("{s} declares no [[build.lua_cmodule]]; nothing to build.\n", .{parsed.package.name});
        } else {
            for (built.items, staged.items) |module, item| {
                try ctx.stdout.print("{s} ({s}) -> {s}\n", .{ module.name, target, item.dest });
            }
        }
    }
};
