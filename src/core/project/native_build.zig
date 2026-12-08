// SPDX-License-Identifier: Apache-2.0

//! Builds the Lua C modules a package declares in `[[build.lua_cmodule]]`.
//!
//! ```toml
//! [[build.lua_cmodule]]
//! name = "libsql_native"   # require() name; the library exports luaopen_libsql_native
//! builder = "cargo"
//! manifest = "Cargo.toml"  # default
//! lib = "libsql_native"    # Cargo [lib] name, default = name
//! profile = "release"      # default
//! ```
//!
//! Moonstone runs the builder and takes exactly the library the builder
//! reports for the declared target: for Cargo, the `cdylib` filename of the
//! `compiler-artifact` message whose target name is `lib`
//! (`--message-format=json-render-diagnostics`). Nothing in the working tree
//! is swept, and a declared module the builder did not produce is an error.
//!
//! Two callers:
//! - `moon sync` builds for the host when the package is the project itself
//!   or a `path:`/`link:` dependency, and projects the result into
//!   `.moonstone/env/lib/lua/<abi>/<name>.<ext>` (see `linker.zig`). A live
//!   source is always realized for the host target, so no `--target` is
//!   passed and Cargo uses its host default.
//! - `moon build --target <triple>` builds for one release target and copies
//!   the result to `<out>/<target>/lib/<name>.<ext>` for packaging into a
//!   per-target registry artifact.
//!
//! The builder inherits the caller's environment (PATH, rustup, linker
//! configuration in `.cargo/config.toml` or `CARGO_TARGET_<TRIPLE>_LINKER`).
//! Moonstone does not choose cross linkers: that stays builder configuration.
//! Cargo's diagnostics and progress go to stderr unchanged.

const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("../domain/manifest.zig");
const error_context = @import("../diagnostics/error_context.zig");
const process = @import("../platform/process.zig");

pub const BuiltModule = struct {
    /// The `require` name.
    name: []const u8,
    /// Absolute path of the library the builder produced.
    source_path: []const u8,

    pub fn deinit(self: BuiltModule, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.source_path);
    }
};

pub const BuiltModules = struct {
    items: []const BuiltModule = &.{},

    pub fn deinit(self: BuiltModules, allocator: std.mem.Allocator) void {
        for (self.items) |item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

/// Rust target triple for a Moonstone target identity (`platform/target.zig`).
pub fn rustTriple(target: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "x86_64-linux-gnu", "x86_64-unknown-linux-gnu" },
        .{ "aarch64-linux-gnu", "aarch64-unknown-linux-gnu" },
        .{ "riscv64-linux-gnu", "riscv64gc-unknown-linux-gnu" },
        .{ "x86_64-macos", "x86_64-apple-darwin" },
        .{ "aarch64-macos", "aarch64-apple-darwin" },
        .{ "x86_64-windows-gnu", "x86_64-pc-windows-gnu" },
        .{ "aarch64-windows-gnu", "aarch64-pc-windows-gnullvm" },
        .{ "x86_64-windows-msvc", "x86_64-pc-windows-msvc" },
        .{ "aarch64-windows-msvc", "aarch64-pc-windows-msvc" },
        .{ "x86_64-freebsd", "x86_64-unknown-freebsd" },
        .{ "aarch64-freebsd", "aarch64-unknown-freebsd" },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], target)) return entry[1];
    }
    return null;
}

/// File extension a Lua C module carries in a per-target artifact and in the
/// environment: `.dll` on Windows, `.so` everywhere else (Lua's own
/// `package.cpath` convention, also on macOS).
pub fn moduleExtensionForTarget(target: []const u8) []const u8 {
    if (std.mem.indexOf(u8, target, "windows") != null) return ".dll";
    return ".so";
}

fn isLibraryFileFor(file_name: []const u8, lib: []const u8) bool {
    // cdylib names: lib<lib>.so (ELF), lib<lib>.dylib (Mach-O), <lib>.dll (PE).
    // Import libraries (.dll.a, .dll.lib) and debug files are not modules.
    const candidates = [_]struct { []const u8, []const u8 }{
        .{ "lib", ".so" },
        .{ "lib", ".dylib" },
        .{ "", ".dll" },
    };
    for (candidates) |c| {
        if (file_name.len != c[0].len + lib.len + c[1].len) continue;
        if (!std.mem.startsWith(u8, file_name, c[0])) continue;
        if (!std.mem.endsWith(u8, file_name, c[1])) continue;
        if (std.mem.eql(u8, file_name[c[0].len .. c[0].len + lib.len], lib)) return true;
    }
    return false;
}

/// Find the cdylib Cargo reported for `lib` in its JSON message stream.
pub fn findCargoArtifact(allocator: std.mem.Allocator, messages: []const u8, lib: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, messages, '\n');
    var found: ?[]const u8 = null;
    errdefer if (found) |f| allocator.free(f);
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] != '{') continue;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch continue;
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) continue;
        const reason = root.object.get("reason") orelse continue;
        if (reason != .string or !std.mem.eql(u8, reason.string, "compiler-artifact")) continue;
        const target = root.object.get("target") orelse continue;
        if (target != .object) continue;
        const name = target.object.get("name") orelse continue;
        if (name != .string or !std.mem.eql(u8, name.string, lib)) continue;
        const filenames = root.object.get("filenames") orelse continue;
        if (filenames != .array) continue;
        for (filenames.array.items) |item| {
            if (item != .string) continue;
            if (isLibraryFileFor(std.fs.path.basename(item.string), lib)) {
                if (found) |f| allocator.free(f);
                found = try allocator.dupe(u8, item.string);
            }
        }
    }
    return found;
}

fn readManifest(allocator: std.mem.Allocator, io: std.Io, package_root: []const u8) !?manifest.MoonstoneToml {
    const manifest_path = try std.fs.path.join(allocator, &.{ package_root, "moonstone.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir) return null;
        return err;
    };
    defer allocator.free(content);
    return try manifest.MoonstoneToml.parse(allocator, content);
}

/// Whether the package at `package_root` declares any `[[build.lua_cmodule]]`.
/// An unreadable or unparseable manifest declares nothing here (the
/// resolver reports manifest errors where they belong).
pub fn declaresModules(allocator: std.mem.Allocator, io: std.Io, package_root: []const u8) bool {
    var parsed = (readManifest(allocator, io, package_root) catch return false) orelse return false;
    defer parsed.deinit(allocator);
    const b = parsed.build orelse return false;
    return b.lua_cmodule.len > 0;
}

/// Build every module `<package_root>/moonstone.toml` declares, for `target`
/// (a Moonstone target identity) or for the builder's host default when null.
pub fn buildDeclared(
    allocator: std.mem.Allocator,
    io: std.Io,
    package_name: []const u8,
    package_root: []const u8,
    target: ?[]const u8,
) !BuiltModules {
    var parsed = (readManifest(allocator, io, package_root) catch |err| {
        error_context.setFmt(allocator, "Could not read the manifest of '{s}' at {s} to build its Lua C modules: {s}.", .{ package_name, package_root, @errorName(err) });
        return err;
    }) orelse return .{};
    defer parsed.deinit(allocator);
    const build_cfg = parsed.build orelse return .{};
    if (build_cfg.lua_cmodule.len == 0) return .{};

    var built = std.ArrayList(BuiltModule).empty;
    errdefer {
        for (built.items) |item| item.deinit(allocator);
        built.deinit(allocator);
    }
    for (build_cfg.lua_cmodule) |module| {
        const source_path = switch (module.builder) {
            .cargo => try buildCargo(allocator, io, package_name, package_root, module, target),
        };
        errdefer allocator.free(source_path);
        try built.append(allocator, .{ .name = try allocator.dupe(u8, module.name), .source_path = source_path });
    }
    return .{ .items = try built.toOwnedSlice(allocator) };
}

fn buildCargo(
    allocator: std.mem.Allocator,
    io: std.Io,
    package_name: []const u8,
    package_root: []const u8,
    module: manifest.MoonstoneToml.LuaCModuleBuild,
    target: ?[]const u8,
) ![]const u8 {
    const cargo_manifest = try std.fs.path.join(allocator, &.{ package_root, module.manifest });
    defer allocator.free(cargo_manifest);

    std.Io.Dir.cwd().access(io, cargo_manifest, .{}) catch {
        error_context.setFmt(allocator, "'{s}' declares the Lua C module '{s}' built by cargo, but its Cargo manifest {s} does not exist. Fix `manifest` in [[build.lua_cmodule]].", .{ package_name, module.name, cargo_manifest });
        return error.NativeBuildManifestMissing;
    };

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "cargo", "build", "--manifest-path", cargo_manifest, "--lib", "--profile", module.profile, "--message-format=json-render-diagnostics" });
    if (target) |t| {
        const triple = rustTriple(t) orelse {
            error_context.setFmt(allocator, "Moonstone has no Rust target triple for '{s}' (Lua C module '{s}' of '{s}').", .{ t, module.name, package_name });
            return error.UnsupportedNativeBuildTarget;
        };
        try argv.appendSlice(allocator, &.{ "--target", triple });
    }

    std.debug.print("Building Lua C module {s} ({s}) with cargo{s}{s}...\n", .{ module.name, package_name, if (target != null) " for " else "", target orelse "" });

    var child = process.spawnOwned(io, .{
        .argv = argv.items,
        .cwd = .{ .path = package_root },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    }) catch |err| {
        if (err == error.FileNotFound) {
            error_context.setFmt(allocator, "'{s}' builds the Lua C module '{s}' with cargo, but cargo is not on PATH. Install a Rust toolchain (https://rustup.rs) and run 'moon sync' again.", .{ package_name, module.name });
            return error.NativeBuilderNotFound;
        }
        return err;
    };
    defer process.killTree(&child, io);

    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = child.child.stdout.?.readerStreaming(io, &read_buffer);
    const messages = try reader.interface.allocRemaining(allocator, std.Io.Limit.limited(256 * 1024 * 1024));
    defer allocator.free(messages);
    const term = try child.wait(io);

    const succeeded = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!succeeded) {
        error_context.setFmt(allocator, "cargo failed to build the Lua C module '{s}' of '{s}' (see cargo's output above). Command: cargo build --manifest-path {s} --lib --profile {s}{s}{s}", .{ module.name, package_name, cargo_manifest, module.profile, if (target != null) " --target " else "", if (target) |t| rustTriple(t) orelse t else "" });
        return error.NativeBuildFailed;
    }

    const artifact = try findCargoArtifact(allocator, messages, module.lib) orelse {
        error_context.setFmt(allocator, "cargo built '{s}' but reported no dynamic library for lib target '{s}' (Lua C module '{s}'). Set crate-type = [\"cdylib\"] in [lib] and check `lib` in [[build.lua_cmodule]].", .{ cargo_manifest, module.lib, module.name });
        return error.NativeBuildOutputMissing;
    };
    return artifact;
}

test "rustTriple maps Moonstone targets" {
    try std.testing.expectEqualStrings("x86_64-unknown-linux-gnu", rustTriple("x86_64-linux-gnu").?);
    try std.testing.expectEqualStrings("aarch64-apple-darwin", rustTriple("aarch64-macos").?);
    try std.testing.expectEqualStrings("x86_64-pc-windows-gnu", rustTriple("x86_64-windows-gnu").?);
    try std.testing.expect(rustTriple("any") == null);
    try std.testing.expectEqualStrings(".dll", moduleExtensionForTarget("x86_64-windows-msvc"));
    try std.testing.expectEqualStrings(".so", moduleExtensionForTarget("aarch64-macos"));
}

test "findCargoArtifact picks the cdylib of the declared lib target" {
    const allocator = std.testing.allocator;
    const messages =
        \\{"reason":"compiler-artifact","target":{"name":"libc","kind":["lib"]},"filenames":["/t/release/deps/liblibc.rlib"]}
        \\not json
        \\{"reason":"compiler-artifact","target":{"name":"libsql_native","kind":["cdylib"]},"filenames":["/t/release/liblibsql_native.so"]}
        \\{"reason":"build-finished","success":true}
    ;
    const found = (try findCargoArtifact(allocator, messages, "libsql_native")).?;
    defer allocator.free(found);
    try std.testing.expectEqualStrings("/t/release/liblibsql_native.so", found);

    const windows_messages =
        \\{"reason":"compiler-artifact","target":{"name":"probe","kind":["cdylib"]},"filenames":["C:/t/probe.dll","C:/t/libprobe.dll.a"]}
    ;
    const dll = (try findCargoArtifact(allocator, windows_messages, "probe")).?;
    defer allocator.free(dll);
    try std.testing.expectEqualStrings("C:/t/probe.dll", dll);

    try std.testing.expect((try findCargoArtifact(allocator, messages, "missing")) == null);
}
