const std = @import("std");
const manifest = @import("../../domain/manifest.zig");
const DependencyRole = @import("../../domain/dependency_role.zig").DependencyRole;
const error_context = @import("../../diagnostics/error_context.zig");
const options_mod = @import("../options.zig");
const candidate_mod = @import("../candidate.zig");

/// Convert the absolute path used while resolving/materializing a local
/// dependency into the locator persisted in moonstone.lock. A relative
/// locator is stable when a checkout (including sibling path dependencies) is
/// moved as a unit. Windows paths on another volume cannot be made relative;
/// std.fs.path.relative intentionally preserves those as absolute paths.
pub fn lockSource(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    resolved_path: []const u8,
) ![]const u8 {
    const relative = try std.fs.path.relative(allocator, project_root, null, project_root, resolved_path);
    if (relative.len != 0) return relative;

    allocator.free(relative);
    return allocator.dupe(u8, ".");
}

/// Resolve a path source from moonstone.lock against the current project
/// root. Absolute sources from older lockfiles remain supported, while new
/// relative sources follow a relocated checkout.
pub fn resolveLockSource(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    source: []const u8,
) ![]const u8 {
    return std.fs.path.resolve(allocator, &.{ project_root, source });
}

pub fn lockSourceNeedsMigration(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    source: []const u8,
) !bool {
    if (!std.fs.path.isAbsolute(source)) return false;
    const portable = try lockSource(allocator, project_root, source);
    defer allocator.free(portable);
    return !std.fs.path.isAbsolute(portable);
}

/// Whether a linked working tree is bound to the Lua ABI its manifest names.
///
/// A `path:`/`link:` dependency projects its `src/` Lua sources into the
/// consumer environment. Pure Lua sources run on every Lua flavor, exactly as
/// a registry portable-source artifact does (it is published with an empty
/// `lua_abi`), so the `[interpreter]` such a tree declares names where its own
/// scripts and binaries run, not a constraint on its consumers. A tree is
/// ABI-bound when it carries native code a consumer would load: a `[build]`
/// table (native build configuration), `[provides] native_lib`, or a compiled
/// Lua C module (`.so`, `.dylib`, `.dll`) under `src/`.
pub fn linkedTreeIsAbiBound(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_path: []const u8,
    mt: *const manifest.MoonstoneToml,
) !bool {
    if (mt.build != null) return true;
    if (mt.provides.native_lib.len != 0) return true;

    const src_path = try std.fs.path.join(allocator, &.{ source_path, "src" });
    defer allocator.free(src_path);
    var src_dir = std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer src_dir.close(io);

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        for ([_][]const u8{ ".so", ".dylib", ".dll" }) |extension| {
            if (std.mem.endsWith(u8, entry.basename, extension)) return true;
        }
    }
    return false;
}

/// Whether a linked working tree may join a project running `active_abi`:
/// its manifest ABI matches, or the tree is pure Lua (see
/// `linkedTreeIsAbiBound`).
pub fn linkedTreeAbiAccepted(
    allocator: std.mem.Allocator,
    io: std.Io,
    active_abi: []const u8,
    source_path: []const u8,
    mt: *const manifest.MoonstoneToml,
) !bool {
    if (options_mod.runtimeAbiMatches(active_abi, mt.runtime.abi)) return true;
    return !(try linkedTreeIsAbiBound(allocator, io, source_path, mt));
}

/// Whether a dependency a linked working tree declares joins its consumers'
/// closure. A published package carries only its runtime-facing roles
/// (Ballad exports runtime, helper, optional and external ones); the tree's
/// own `dev`, `build` and `tool` dependencies serve its development and stay
/// out of the consumer's environment, as they do for the registry build.
pub fn linkedDependencyReachesConsumers(role: DependencyRole) bool {
    return switch (role) {
        .dev, .build, .tool => false,
        .runtime, .helper, .external, .optional => true,
    };
}

/// Resolve a package from a local filesystem path.
/// Reads moonstone.toml at the target path to discover name/version/kind.
/// Falls back to directory basename if no moonstone.toml is present.
pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg_name: []const u8,
    _version_range: []const u8,
    _options: options_mod.ResolveOptions,
) !candidate_mod.Candidate {
    _ = _version_range;
    _ = _options;

    const path = pkg_name;
    const abs_path = if (std.fs.path.isAbsolute(path))
        try allocator.dupe(u8, path)
    else
        try std.fs.path.join(allocator, &.{ try std.process.currentPathAlloc(io, allocator), path });
    defer allocator.free(abs_path);

    var source_dir = std.Io.Dir.cwd().openDir(io, abs_path, .{}) catch {
        error_context.setFmt(allocator, "Local path dependency at '{s}' is unavailable. Restore the directory or update the dependency path, then run 'moon sync --update'.", .{abs_path});
        return error.LocalSourceUnavailable;
    };
    source_dir.close(io);

    const mt_path = try std.fs.path.join(allocator, &.{ abs_path, "moonstone.toml" });
    defer allocator.free(mt_path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, mt_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) {
            return candidate_mod.Candidate{
                .name = try allocator.dupe(u8, std.fs.path.basename(path)),
                .version = try allocator.dupe(u8, "0.0.0"),
                .kind = .lib,
                .artifact_hash = try allocator.dupe(u8, "path"),
                .local_path = try allocator.dupe(u8, abs_path),
                .origin = .{ .path = try allocator.dupe(u8, abs_path) },
            };
        }
        return err;
    };
    defer allocator.free(content);

    var mt = try manifest.MoonstoneToml.parse(allocator, content);
    defer mt.deinit(allocator);

    return candidate_mod.Candidate{
        .name = try allocator.dupe(u8, mt.package.name),
        .version = try allocator.dupe(u8, mt.package.version),
        .kind = mt.package.kind,
        .artifact_hash = try allocator.dupe(u8, "path"),
        .local_path = try allocator.dupe(u8, abs_path),
        .origin = .{ .path = try allocator.dupe(u8, abs_path) },
    };
}

test "path lock source is relative to the project and resolves after relocation" {
    const allocator = std.testing.allocator;
    const project_root = if (@import("builtin").os.tag == .windows)
        "C:\\work\\checkout\\app"
    else
        "/work/checkout/app";
    const dependency = if (@import("builtin").os.tag == .windows)
        "C:\\work\\checkout\\packages\\shared"
    else
        "/work/checkout/packages/shared";
    const relocated_root = if (@import("builtin").os.tag == .windows)
        "C:\\other\\clone\\app"
    else
        "/other/clone/app";
    const relocated_dependency = if (@import("builtin").os.tag == .windows)
        "C:\\other\\clone\\packages\\shared"
    else
        "/other/clone/packages/shared";

    const source = try lockSource(allocator, project_root, dependency);
    defer allocator.free(source);
    try std.testing.expect(!std.fs.path.isAbsolute(source));

    const resolved = try resolveLockSource(allocator, relocated_root, source);
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings(relocated_dependency, resolved);
}

test "path lock source preserves legacy absolute replay" {
    const allocator = std.testing.allocator;
    const project_root = if (@import("builtin").os.tag == .windows) "C:\\clone\\app" else "/clone/app";
    const absolute_source = if (@import("builtin").os.tag == .windows) "C:\\legacy\\shared" else "/legacy/shared";

    const resolved = try resolveLockSource(allocator, project_root, absolute_source);
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings(absolute_source, resolved);
}

fn parseTestManifest(allocator: std.mem.Allocator, extra: []const u8) !manifest.MoonstoneToml {
    const content = try std.fmt.allocPrint(allocator,
        \\manifest_version = 2
        \\
        \\[package]
        \\name = "linked"
        \\version = "0.1.0"
        \\kind = "bin"
        \\
        \\[interpreter]
        \\name = "lua"
        \\version = "5.4"
        \\abi = "5.4"
        \\{s}
    , .{extra});
    defer allocator.free(content);
    return manifest.MoonstoneToml.parse(allocator, content);
}

test "pure Lua linked tree is accepted across Lua ABIs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "linked/src/linked");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/src/linked/init.lua", .data = "return {}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "linked", allocator);
    defer allocator.free(root);

    var mt = try parseTestManifest(allocator, "");
    defer mt.deinit(allocator);

    try std.testing.expect(!try linkedTreeIsAbiBound(allocator, io, root, &mt));
    try std.testing.expect(try linkedTreeAbiAccepted(allocator, io, "5.1", root, &mt));
    try std.testing.expect(try linkedTreeAbiAccepted(allocator, io, "5.4", root, &mt));
}

test "linked tree with a compiled Lua C module stays ABI-bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "linked/src/linked");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/src/linked/init.lua", .data = "return require('linked.core')\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/src/linked/core.so", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, "linked", allocator);
    defer allocator.free(root);

    var mt = try parseTestManifest(allocator, "");
    defer mt.deinit(allocator);

    try std.testing.expect(try linkedTreeIsAbiBound(allocator, io, root, &mt));
    try std.testing.expect(!try linkedTreeAbiAccepted(allocator, io, "5.1", root, &mt));
    try std.testing.expect(try linkedTreeAbiAccepted(allocator, io, "5.4", root, &mt));
}

test "linked tree that declares a native build stays ABI-bound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "linked");
    const root = try tmp.dir.realPathFileAlloc(io, "linked", allocator);
    defer allocator.free(root);

    var mt = try parseTestManifest(allocator, "\n[build.env]\nCC = \"cc\"\n");
    defer mt.deinit(allocator);

    try std.testing.expect(try linkedTreeIsAbiBound(allocator, io, root, &mt));
    try std.testing.expect(!try linkedTreeAbiAccepted(allocator, io, "5.1", root, &mt));
}

test "a linked tree's development dependencies stay out of its consumers' closure" {
    try std.testing.expect(linkedDependencyReachesConsumers(.runtime));
    try std.testing.expect(linkedDependencyReachesConsumers(.helper));
    try std.testing.expect(!linkedDependencyReachesConsumers(.tool));
    try std.testing.expect(!linkedDependencyReachesConsumers(.dev));
    try std.testing.expect(!linkedDependencyReachesConsumers(.build));
}
