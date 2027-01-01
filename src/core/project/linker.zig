const std = @import("std");
const builtin = @import("builtin");
const UNIQUE_BUILD_MARKER = "UNIQUE_BUILD_MARKER_20250608_1847";
const manifest = @import("../domain/manifest.zig");
const package_spec = @import("../domain/package_spec.zig");
const driver_mod = @import("../store/driver.zig");
const semver = @import("../domain/semver.zig");
const executable = @import("../platform/executable.zig");
const linked_native_library = @import("linked_native_library.zig");
const native_build = @import("native_build.zig");
const package_root_mod = @import("package_root.zig");
const error_context = @import("../diagnostics/error_context.zig");
const flavor_mod = @import("../platform/flavor.zig");
pub const moonstone_modules = @import("moonstone_modules.zig");

pub const ProjectEnv = struct {
    bin_map: std.array_hash_map.String(struct { path: []const u8, artifact_hash: []const u8 }),
    lua_map: std.array_hash_map.String(struct { path: []const u8, artifact_hash: []const u8 }),
};

pub const LiveLink = struct {
    name: []const u8,
    source_path: []const u8,
    mode: []const u8,
    pkg_name: []const u8,
    pkg_version: []const u8,
    pkg_kind: manifest.Kind,
    role: @import("../domain/dependency_role.zig").DependencyRole = .runtime,
};

pub const ProjectedArtifact = struct {
    name: []const u8,
    version: []const u8,
    kind: @import("../domain/manifest.zig").Kind = .lib,
    constraint: []const u8,
    resolver: ?[]const u8,
    role: @import("../domain/dependency_role.zig").DependencyRole,
    artifact_hash: []const u8,
    lua_abi: ?[]const u8,
    lua_api: ?[]const u8,
    target: ?[]const u8,
    path: ?[]const u8,
    /// Realized for a tool scope on another Lua ABI than the project's (the
    /// lock's `scopes`). Visible to the closures of the scopes that need it;
    /// projected into the environment like any tool dependency only when it
    /// is the sole realization of its package.
    scoped: bool = false,
};

/// Whether an artifact takes part in the environment's own projection
/// (bin/, share/lua*, lib/, libexec/, package roots, dependencies.toml). A
/// tool-scoped realization does not when the project has another realization
/// of the same package: that one is the project's, and this one exists only
/// for a scope's closure.
fn projectsIntoEnvironment(projected_artifacts: []const ProjectedArtifact, index: usize) bool {
    const artifact = projected_artifacts[index];
    if (!artifact.scoped) return true;
    for (projected_artifacts, 0..) |other, other_index| {
        if (other_index == index) continue;
        if (!std.ascii.eqlIgnoreCase(other.name, artifact.name)) continue;
        if (std.mem.eql(u8, other.artifact_hash, artifact.artifact_hash)) continue;
        if (!other.scoped or other_index < index) return false;
    }
    return true;
}

fn runtimeInfoFromLiveLinks(
    allocator: std.mem.Allocator,
    io: std.Io,
    live_links: []const LiveLink,
) !?driver_mod.RuntimeProvision {
    for (live_links) |link| {
        if (link.pkg_kind != .runtime) continue;

        const manifest_path = try std.fs.path.join(allocator, &.{ link.source_path, "moonstone.toml" });
        defer allocator.free(manifest_path);

        const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) continue;
            return err;
        };
        defer allocator.free(content);

        var mt = manifest.MoonstoneToml.parse(allocator, content) catch continue;
        defer mt.deinit(allocator);
        if (mt.package.kind != .runtime) continue;

        return driver_mod.RuntimeProvision{
            .artifact_hash = try allocator.dupe(u8, "link"),
            .name = try allocator.dupe(u8, mt.runtimeName()),
            .version = try allocator.dupe(u8, mt.runtimeVersion()),
            .abi = try allocator.dupe(u8, mt.runtimeAbi()),
        };
    }

    return null;
}

fn runtimeBinPathFromSpec(
    allocator: std.mem.Allocator,
    index: driver_mod.StoreDriver,
    runtime_spec: []const u8,
) !?[]const u8 {
    if (runtime_spec.len == 0) return null;
    var spec = try package_spec.parsePackageSpec(allocator, runtime_spec);
    defer spec.deinit(allocator);

    var runtime_name = package_spec.canonicalOfficialRuntime(spec.name);
    if (std.mem.startsWith(u8, runtime_name, "moonstone/")) {
        runtime_name = runtime_name["moonstone/".len..];
    }
    const runtime_constraint = spec.constraint orelse "*";

    const query_names = [_][]const u8{ runtime_name, try std.fmt.allocPrint(allocator, "moonstone/{s}", .{runtime_name}) };
    defer allocator.free(query_names[1]);

    for (query_names) |query_name| {
        const candidates = try index.findCandidates(.{
            .name = query_name,
            .kind = .runtime,
        });
        defer {
            for (candidates) |candidate| {
                var mut_candidate = candidate;
                mut_candidate.deinit(allocator);
            }
            allocator.free(candidates);
        }

        for (candidates) |candidate| {
            const candidate_name = if (std.mem.startsWith(u8, candidate.name, "moonstone/")) candidate.name["moonstone/".len..] else candidate.name;
            if (std.mem.eql(u8, candidate_name, runtime_name) and semver.matches(candidate.version, runtime_constraint)) {
                return try std.fs.path.join(allocator, &.{ candidate.path, "files", "bin" });
            }
        }
    }
    return null;
}

fn isResolvableRuntimeSpec(runtime_spec: []const u8) bool {
    if (runtime_spec.len == 0) return false;
    if (std.mem.eql(u8, runtime_spec, "lua@unknown")) return false;
    if (std.mem.startsWith(u8, runtime_spec, "table:")) return false;
    if (std.mem.indexOfScalar(u8, runtime_spec, '@')) |at| return at > 0 and at + 1 < runtime_spec.len;
    return true;
}

fn runtimeSpecFromArtifactManifest(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    artifact_hash: []const u8,
) !?[]const u8 {
    const art_path = try index.get_artifact_path(artifact_hash) orelse return null;
    defer allocator.free(art_path);

    const manifest_path = try std.fs.path.join(allocator, &.{ art_path, "manifest.toml" });
    defer allocator.free(manifest_path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer allocator.free(content);

    var store_manifest = try manifest.StoreManifest.parse(allocator, content);
    defer store_manifest.deinit(allocator);

    if (!isResolvableRuntimeSpec(store_manifest.compat.runtime_version)) return null;
    return try allocator.dupe(u8, store_manifest.compat.runtime_version);
}

/// The bin directory of the interpreter a live-linked package runs on: the
/// runtime its own moonstone.toml declares, else the project's.
fn liveLinkRuntimeBinPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    source_path: []const u8,
    project_runtime_bin_path: ?[]const u8,
) !?[]const u8 {
    const linked_manifest_path = try std.fs.path.join(allocator, &.{ source_path, "moonstone.toml" });
    defer allocator.free(linked_manifest_path);
    if (std.Io.Dir.cwd().access(io, linked_manifest_path, .{})) |_| {
        const content = std.Io.Dir.cwd().readFileAlloc(io, linked_manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch null;
        if (content) |c| {
            defer allocator.free(c);
            var linked_mt: ?manifest.MoonstoneToml = manifest.MoonstoneToml.parse(allocator, c) catch null;
            defer if (linked_mt) |*lmt| lmt.deinit(allocator);
            if (linked_mt) |*mt| {
                const rt_spec = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ mt.runtime.name, mt.runtime.version });
                defer allocator.free(rt_spec);
                if (rt_spec.len > 0) {
                    if (try runtimeBinPathFromSpec(allocator, index, rt_spec)) |path| return path;
                }
            }
        }
    } else |_| {}
    if (project_runtime_bin_path) |path| return try allocator.dupe(u8, path);
    return null;
}

fn writeLiveLinkScope(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_dir: std.Io.Dir,
    index: driver_mod.StoreDriver,
    scope_root: []const u8,
    bin_name: []const u8,
    source_path: []const u8,
    lua_ver_dot: []const u8,
    project_runtime_bin_path: ?[]const u8,
    /// For a tool's own executable (`<source>/bin/<name>`, projected as a
    /// link): replace that link with a launcher applying this scope, so the
    /// tool runs on its own interpreter with its `src/` on LUA_PATH from any
    /// caller, as store tools do. Null for script shims, which carry their
    /// own environment, and for helpers.
    launcher: ?struct { entry: ScopeLauncher, target_path: []const u8 },
    /// See writeLiveLinkScriptShim.
    dependency_paths: ModulePaths,
) !void {
    const scope_dir_rel = try std.fs.path.join(allocator, &.{ scope_root, bin_name });
    defer allocator.free(scope_dir_rel);
    try env_dir.createDirPath(io, scope_dir_rel);

    var scope_dir = try env_dir.openDir(io, scope_dir_rel, .{});
    defer scope_dir.close(io);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try aw.writer.print("[env]\n", .{});

    const bin_dir_path = try std.fs.path.join(allocator, &.{ source_path, "bin" });
    defer allocator.free(bin_dir_path);

    const scoped_runtime_bin_path = try liveLinkRuntimeBinPath(allocator, io, index, source_path, project_runtime_bin_path);
    defer if (scoped_runtime_bin_path) |pth| allocator.free(pth);

    if (scoped_runtime_bin_path) |runtime_path| {
        const paths = [_][]const u8{ bin_dir_path, runtime_path };
        try writeScopedPathPrepend(&aw.writer, &paths);
    } else {
        const paths = [_][]const u8{bin_dir_path};
        try writeScopedPathPrepend(&aw.writer, &paths);
    }

    const src_lua_path = try std.fs.path.join(allocator, &.{ source_path, "src", "?.lua" });
    defer allocator.free(src_lua_path);
    const src_init_path = try std.fs.path.join(allocator, &.{ source_path, "src", "?", "init.lua" });
    defer allocator.free(src_init_path);
    const env_lua_path = try std.fmt.allocPrint(allocator, ".moonstone/env/share/lua/{s}/?.lua", .{lua_ver_dot});
    defer allocator.free(env_lua_path);
    const env_init_path = try std.fmt.allocPrint(allocator, ".moonstone/env/share/lua/{s}/?/init.lua", .{lua_ver_dot});
    defer allocator.free(env_init_path);

    var scope_lua_paths = std.ArrayList([]const u8).empty;
    defer scope_lua_paths.deinit(allocator);
    try scope_lua_paths.appendSlice(allocator, &.{ src_lua_path, src_init_path, env_lua_path, env_init_path });
    try scope_lua_paths.appendSlice(allocator, dependency_paths.lua.items);
    try writeTomlPathList(&aw.writer, "lua_path", scope_lua_paths.items);
    if (dependency_paths.c.items.len > 0) try writeTomlPathList(&aw.writer, "lua_cpath", dependency_paths.c.items);
    try aw.writer.flush();

    {
        const file = try scope_dir.createFile(io, "env.toml", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, aw.writer.buffer[0..aw.writer.end]);
    }

    if (comptime builtin.os.tag == .windows) return;
    const tool = launcher orelse return;
    // The launcher adds the project's share/lua and lib/lua itself.
    const path_prepend: []const []const u8 = if (scoped_runtime_bin_path) |runtime_path|
        &.{ bin_dir_path, runtime_path }
    else
        &.{bin_dir_path};
    var launcher_lua_paths = std.ArrayList([]const u8).empty;
    defer launcher_lua_paths.deinit(allocator);
    try launcher_lua_paths.appendSlice(allocator, &.{ src_lua_path, src_init_path });
    try launcher_lua_paths.appendSlice(allocator, dependency_paths.lua.items);
    const content = try renderScopeLauncher(allocator, tool.entry.name, tool.target_path, tool.entry.lua_ver_dot, path_prepend, launcher_lua_paths.items, dependency_paths.c.items);
    defer allocator.free(content);
    try writeScopeLauncher(io, tool.entry, content);
}

fn resolveScopedRuntimeBinPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    artifact_hash: []const u8,
) !?[]const u8 {
    var owner = try index.get_candidate_by_hash(artifact_hash) orelse return null;
    defer owner.deinit(allocator);

    if (owner.runtime_artifact_hash) |runtime_hash| {
        if (runtime_hash.len > 0) {
            if (try runtimeBinPathFromHash(allocator, index, runtime_hash)) |path| return path;
        }
    }

    var manifest_runtime_spec: ?[]const u8 = null;
    defer if (manifest_runtime_spec) |runtime_spec| allocator.free(runtime_spec);

    const runtime_spec = blk: {
        if (owner.runtime) |runtime| {
            if (isResolvableRuntimeSpec(runtime)) break :blk runtime;
        }
        if (try runtimeSpecFromArtifactManifest(allocator, io, index, artifact_hash)) |runtime| {
            manifest_runtime_spec = runtime;
            break :blk runtime;
        }
        return null;
    };

    return try runtimeBinPathFromSpec(allocator, index, runtime_spec);
}

fn runtimeBinPathFromHash(
    allocator: std.mem.Allocator,
    index: driver_mod.StoreDriver,
    runtime_hash: []const u8,
) !?[]const u8 {
    const runtime_payload_path = try index.getArtifactPayloadPath(runtime_hash) orelse return null;
    defer allocator.free(runtime_payload_path);
    return try std.fs.path.join(allocator, &.{ runtime_payload_path, "bin" });
}

fn appendUniqueOwnedPath(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), path: []const u8) !void {
    for (paths.items) |existing| {
        if (std.mem.eql(u8, existing, path)) {
            allocator.free(path);
            return;
        }
    }
    errdefer allocator.free(path);
    try paths.append(allocator, path);
}

/// Whether `libexec/<local_name>/<sub>/<file_name>` is the entry script of
/// one of the package's `bin_lua` provisions and not also its library: a
/// single-file tool whose entry is `<local_name>.lua` stays a module.
fn isBinLuaEntry(
    allocator: std.mem.Allocator,
    bin_luas: []const manifest.FeatureProvision,
    local_name: []const u8,
    sub: []const u8,
    file_name: []const u8,
) !bool {
    if (bin_luas.len == 0) return false;
    const stem = file_name[0 .. file_name.len - ".lua".len];
    if (std.mem.eql(u8, stem, local_name)) return false;
    const rel = try std.fmt.allocPrint(allocator, "libexec/{s}/{s}/{s}", .{ local_name, sub, file_name });
    defer allocator.free(rel);
    for (bin_luas) |provision| {
        const entry = provision.entry_point orelse continue;
        if (std.mem.eql(u8, entry, rel)) return true;
    }
    return false;
}

fn deinitProvisions(allocator: std.mem.Allocator, provisions: anytype) void {
    for (provisions.bins) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.bin_luas) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.headers) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.libs) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.lua_modules) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.lua_cmodules) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.scripts) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.assets) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    for (provisions.ballad_plugins) |provision| {
        var mutable_provision = provision;
        mutable_provision.deinit(allocator);
    }
    allocator.free(provisions.bins);
    allocator.free(provisions.bin_luas);
    allocator.free(provisions.headers);
    allocator.free(provisions.libs);
    allocator.free(provisions.lua_modules);
    allocator.free(provisions.lua_cmodules);
    allocator.free(provisions.scripts);
    allocator.free(provisions.assets);
    allocator.free(provisions.ballad_plugins);
}

fn luaAbiDigits(abi: []const u8) ?u32 {
    var result: u32 = 0;
    var found_digit = false;
    for (abi) |ch| {
        if (std.ascii.isDigit(ch)) {
            found_digit = true;
            result = result * 10 + (ch - '0');
        }
    }
    return if (found_digit) result else null;
}

fn luaAbisCompatible(left: ?[]const u8, right: ?[]const u8) bool {
    const left_abi = left orelse return true;
    const right_abi = right orelse return true;
    if (left_abi.len == 0 or right_abi.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(left_abi, right_abi)) return true;
    const left_digits = luaAbiDigits(left_abi) orelse return false;
    const right_digits = luaAbiDigits(right_abi) orelse return false;
    return left_digits == right_digits;
}

fn scopeArtifactAbiCompatible(owner_abi: ?[]const u8, artifact_abi: ?[]const u8, has_native_lua_modules: bool) bool {
    return luaAbisCompatible(owner_abi, artifact_abi) or !has_native_lua_modules;
}

fn provisionModuleRoot(allocator: std.mem.Allocator, provision: manifest.FeatureProvision) !?[]const u8 {
    // Some publishers (e.g. ballad's `convention.tree` collector, used by
    // several hydronium/* packages) record `name` identical to `path` --
    // already a slash-and-extension file path relative to the artifact's
    // own `files/` root, not a dotted Lua require-name. Treating that as
    // dotted below mangles the extension itself (`"foo/init.lua".replace(
    // ".", "/")` turns the ".lua" into "/lua" too), so the suffix check
    // never matches and every such provision was silently dropped -- latent
    // until a caller actually needed the resulting lua_path/lua_cpath entry
    // (a bin-runtime scope's own transitive closure; a project's own direct
    // dependency happens to be projected by a different, directory-based
    // mechanism instead). When name and path are identical there is no
    // wrapping prefix to strip: the provision is already relative to the
    // artifact root, so that root is the module root.
    if (std.mem.eql(u8, provision.name, provision.path)) return try allocator.dupe(u8, "");

    const module_relative_path = try std.mem.replaceOwned(u8, allocator, provision.name, ".", "/");
    defer allocator.free(module_relative_path);
    const extension = std.fs.path.extension(provision.path);
    const direct_suffix = try std.fmt.allocPrint(allocator, "{s}{s}", .{ module_relative_path, extension });
    defer allocator.free(direct_suffix);
    const init_suffix = try std.fmt.allocPrint(allocator, "{s}/init{s}", .{ module_relative_path, extension });
    defer allocator.free(init_suffix);

    const suffix = if (std.mem.endsWith(u8, provision.path, direct_suffix)) direct_suffix else if (std.mem.endsWith(u8, provision.path, init_suffix)) init_suffix else return null;
    var root_end = provision.path.len - suffix.len;
    if (root_end > 0 and provision.path[root_end - 1] == std.fs.path.sep) root_end -= 1;
    return try allocator.dupe(u8, provision.path[0..root_end]);
}

fn findProjectedArtifact(
    projected_artifacts: []const ProjectedArtifact,
    artifact_hash: []const u8,
) ?*const ProjectedArtifact {
    for (projected_artifacts) |*artifact| {
        if (std.mem.eql(u8, artifact.artifact_hash, artifact_hash)) return artifact;
    }
    return null;
}

/// The realization of `dependency` a scope whose owner runs on `owner_abi`
/// links. A package may be realized more than once when a tool runs on
/// another Lua ABI than the project (see `ProjectedArtifact.scoped`): prefer
/// the realization built for the owner's ABI, then the project's own.
fn findResolvedDependency(
    projected_artifacts: []const ProjectedArtifact,
    dependency: manifest.StoreDependency,
    owner_abi: ?[]const u8,
) ?*const ProjectedArtifact {
    var first: ?*const ProjectedArtifact = null;
    var unscoped: ?*const ProjectedArtifact = null;
    for (projected_artifacts) |*artifact| {
        if (!std.ascii.eqlIgnoreCase(artifact.name, dependency.name)) continue;
        if (first == null) first = artifact;
        if (!artifact.scoped and unscoped == null) unscoped = artifact;
        if (!artifact.scoped) {
            if (luaAbisCompatible(owner_abi, artifact.lua_abi)) return artifact;
        } else if (owner_abi != null and artifact.lua_abi != null and luaAbisCompatible(owner_abi, artifact.lua_abi)) {
            return artifact;
        }
    }
    return unscoped orelse first;
}

test "scope closures pick the realization built for the owner's ABI" {
    const project_lfs = ProjectedArtifact{ .name = "luafilesystem", .version = "1.9.0-1", .constraint = "", .resolver = null, .role = .tool, .artifact_hash = "b3:lfs51", .lua_abi = "5.1", .lua_api = null, .target = null, .path = null };
    var tool_lfs = project_lfs;
    tool_lfs.artifact_hash = "b3:lfs54";
    tool_lfs.lua_abi = "5.4";
    tool_lfs.scoped = true;
    const artifacts = [_]ProjectedArtifact{ project_lfs, tool_lfs };
    const dependency = manifest.StoreDependency{ .name = "luafilesystem", .constraint = "" };
    try std.testing.expectEqualStrings("b3:lfs54", findResolvedDependency(&artifacts, dependency, "5.4").?.artifact_hash);
    try std.testing.expectEqualStrings("b3:lfs54", findResolvedDependency(&artifacts, dependency, "lua54").?.artifact_hash);
    try std.testing.expectEqualStrings("b3:lfs51", findResolvedDependency(&artifacts, dependency, "5.1").?.artifact_hash);
    try std.testing.expectEqualStrings("b3:lfs51", findResolvedDependency(&artifacts, dependency, null).?.artifact_hash);
    // Only the project's realization is projected into the environment.
    try std.testing.expect(projectsIntoEnvironment(&artifacts, 0));
    try std.testing.expect(!projectsIntoEnvironment(&artifacts, 1));
    // A package realized only for a tool scope is projected like a tool dependency.
    const only_tool = [_]ProjectedArtifact{tool_lfs};
    try std.testing.expect(projectsIntoEnvironment(&only_tool, 0));
}

/// A live path/link dependency is projected into the root environment rather
/// than materialized into the store.  A scoped tool inherits that root
/// environment, so it is a valid closure edge even though it has no store
/// artifact to add to the scope's own paths.
fn hasLiveDependency(live_links: []const LiveLink, dependency: manifest.StoreDependency) bool {
    for (live_links) |link| {
        if (std.ascii.eqlIgnoreCase(link.pkg_name, dependency.name)) return true;
    }
    return false;
}

fn appendScopeClosure(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    owner_abi: ?[]const u8,
    artifact: *const ProjectedArtifact,
    visited: *std.StringHashMapUnmanaged(void),
    closure: *std.ArrayList(*const ProjectedArtifact),
) !void {
    const result = try visited.getOrPut(allocator, artifact.artifact_hash);
    if (result.found_existing) return;
    try closure.append(allocator, artifact);

    const artifact_path = try index.get_artifact_path(artifact.artifact_hash) orelse return;
    defer allocator.free(artifact_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ artifact_path, "manifest.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer allocator.free(content);

    var store_manifest = try manifest.StoreManifest.parse(allocator, content);
    defer store_manifest.deinit(allocator);

    // Lua ABI boundaries are mandatory for native modules, but pure Lua
    // dependencies are portable source files. A tool such as Ballad may run
    // under LuaJIT while the hosting project uses Lua 5.4; its pure-Lua
    // transitive dependencies still belong to the tool scope.
    if (!scopeArtifactAbiCompatible(owner_abi, artifact.lua_abi, store_manifest.provides.lua_cmodule.len != 0)) {
        return error.ScopeDependencyAbiMismatch;
    }

    for (store_manifest.dependencies) |dependency| {
        if (dependency.optional) continue;
        const resolved_dependency = findResolvedDependency(projected_artifacts, dependency, owner_abi);
        if (resolved_dependency) |resolved| {
            try appendScopeClosure(allocator, io, index, projected_artifacts, live_links, owner_abi, resolved, visited, closure);
        } else if (!hasLiveDependency(live_links, dependency)) {
            return error.ScopeDependencyNotResolved;
        }
    }
}

/// The Lua and C module search paths of one stored artifact: its
/// `lua_module` roots (or the fallback root of a package without them) and its
/// `lua_cmodule` roots.
fn appendArtifactModulePaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    art_path: []const u8,
    provisions: anytype,
    name: []const u8,
    lua_paths: *std.ArrayList([]const u8),
    lua_cpaths: *std.ArrayList([]const u8),
) !void {
    for (provisions.lua_modules) |provision| {
        const module_root = try provisionModuleRoot(allocator, provision) orelse continue;
        defer allocator.free(module_root);
        const absolute_module_root = try std.fs.path.join(allocator, &.{ art_path, "files", module_root });
        defer allocator.free(absolute_module_root);
        try appendUniqueOwnedPath(allocator, lua_paths, try std.fs.path.join(allocator, &.{ absolute_module_root, "?.lua" }));
        try appendUniqueOwnedPath(allocator, lua_paths, try std.fs.path.join(allocator, &.{ absolute_module_root, "?", "init.lua" }));
    }
    if (provisions.lua_modules.len == 0) {
        if (try fallbackModuleRoot(allocator, io, art_path, name)) |module_root| {
            defer allocator.free(module_root);
            try appendUniqueOwnedPath(allocator, lua_paths, try std.fs.path.join(allocator, &.{ module_root, "?.lua" }));
            try appendUniqueOwnedPath(allocator, lua_paths, try std.fs.path.join(allocator, &.{ module_root, "?", "init.lua" }));
        }
    }
    for (provisions.lua_cmodules) |provision| {
        const module_root = try provisionModuleRoot(allocator, provision) orelse continue;
        defer allocator.free(module_root);
        const absolute_module_root = try std.fs.path.join(allocator, &.{ art_path, "files", module_root });
        defer allocator.free(absolute_module_root);
        for (luaCmoduleExtensions()) |extension| {
            const pattern = try std.fmt.allocPrint(allocator, "?{s}", .{extension});
            defer allocator.free(pattern);
            try appendUniqueOwnedPath(allocator, lua_cpaths, try std.fs.path.join(allocator, &.{ absolute_module_root, pattern }));
        }
    }
}

/// Owned module search paths, freed together.
const ModulePaths = struct {
    lua: std.ArrayList([]const u8) = .empty,
    c: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ModulePaths, allocator: std.mem.Allocator) void {
        for (self.lua.items) |path| allocator.free(path);
        self.lua.deinit(allocator);
        for (self.c.items) |path| allocator.free(path);
        self.c.deinit(allocator);
    }
};

/// The module paths of a live-linked package's runtime dependencies, as this
/// project resolved them. Since 0.11.0 a tool's dependencies are scoped to it
/// (libexec/, not the project's share/lua), so a path tool whose checkout has
/// no synced environment of its own needs them on its own LUA_PATH, as a
/// store tool gets them from its scope. A dependency the project did not
/// resolve is left to the tool's own environment.
fn liveLinkDependencyModulePaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    source_path: []const u8,
) !ModulePaths {
    var paths = ModulePaths{};
    errdefer paths.deinit(allocator);

    const manifest_path = try std.fs.path.join(allocator, &.{ source_path, "moonstone.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch return paths;
    defer allocator.free(content);
    var linked = manifest.MoonstoneToml.parse(allocator, content) catch return paths;
    defer linked.deinit(allocator);

    var closure = std.ArrayList(*const ProjectedArtifact).empty;
    defer closure.deinit(allocator);
    var visited = std.StringHashMapUnmanaged(void).empty;
    defer visited.deinit(allocator);
    for (linked.dependencies.items) |dependency| {
        if (dependency.optional or dependency.role != .runtime) continue;
        const resolved = findResolvedDependency(projected_artifacts, dependency, null) orelse continue;
        appendScopeClosure(allocator, io, index, projected_artifacts, live_links, null, resolved, &visited, &closure) catch |err| switch (err) {
            error.ScopeDependencyNotResolved, error.ScopeDependencyAbiMismatch => continue,
            else => return err,
        };
    }

    for (closure.items) |artifact| {
        const art_path = try index.get_artifact_path(artifact.artifact_hash) orelse continue;
        defer allocator.free(art_path);
        const provisions = try index.get_provisions(artifact.artifact_hash);
        defer deinitProvisions(allocator, provisions);
        try appendArtifactModulePaths(allocator, io, art_path, provisions, artifact.name, &paths.lua, &paths.c);
    }
    return paths;
}

fn collectScopeClosure(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: driver_mod.StoreDriver,
    projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    artifact_hash: []const u8,
) !std.ArrayList(*const ProjectedArtifact) {
    const owner = findProjectedArtifact(projected_artifacts, artifact_hash) orelse return error.ScopeOwnerNotResolved;
    var closure = std.ArrayList(*const ProjectedArtifact).empty;
    errdefer closure.deinit(allocator);
    var visited = std.StringHashMapUnmanaged(void).empty;
    defer visited.deinit(allocator);
    try appendScopeClosure(allocator, io, index, projected_artifacts, live_links, owner.lua_abi, owner, &visited, &closure);
    return closure;
}

fn writeScopedPathPrepend(writer: *std.Io.Writer, paths: []const []const u8) !void {
    try writer.print("path_prepend = [", .{});
    var index = paths.len;
    while (index > 0) {
        index -= 1;
        if (index != paths.len - 1) try writer.print(", ", .{});
        try writeTomlString(writer, paths[index]);
    }
    try writer.print("]\n", .{});
}

fn writeTomlPathList(writer: *std.Io.Writer, key: []const u8, paths: []const []const u8) !void {
    try writer.print("{s} = [", .{key});
    for (paths, 0..) |path, path_index| {
        if (path_index > 0) try writer.print(", ", .{});
        try writeTomlString(writer, path);
    }
    try writer.print("]\n", .{});
}

/// Where a scoped binary is projected in `env/bin`, so its scope can replace
/// the plain projection with a self-contained launcher.
const ScopeLauncher = struct {
    bin_dir: std.Io.Dir,
    /// Entry name in `bin_dir`.
    name: []const u8,
    /// The project's Lua version directory (`5.4`, `5.1`), for its own
    /// share/lua and lib/lua trees.
    lua_ver_dot: []const u8,
};

/// POSIX single-quoted shell word.
fn appendShellQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
}

/// The items joined by `separator`, each followed by one, as shell words that
/// concatenate into a single argument (nothing when empty). Separators stay
/// inside quotes: `;` is a command separator to the shell. Relative entries
/// are relative to the project root and are anchored to `$project_root`, so
/// they do not resolve against the caller's working directory.
fn appendShellQuotedList(allocator: std.mem.Allocator, out: *std.ArrayList(u8), items: []const []const u8, separator: u8) !void {
    var item_text = std.ArrayList(u8).empty;
    defer item_text.deinit(allocator);
    for (items) |item| {
        if (!std.fs.path.isAbsolute(item)) try out.appendSlice(allocator, "\"$project_root\"/");
        item_text.clearRetainingCapacity();
        try item_text.appendSlice(allocator, item);
        try item_text.append(allocator, separator);
        try appendShellQuoted(allocator, out, item_text.items);
    }
}

/// Renders the launcher that `env/bin/<name>` becomes for a scoped binary on
/// POSIX hosts. It applies the same environment `moon exec <name>` would
/// (the binary's scope first, then the project environment, then whatever the
/// caller had) and execs the real binary, so the tool works from any caller:
/// `moon run`, a shell script, an editor, a plain shell with env/bin on PATH.
/// The env root is derived from the launcher's own location, so the file
/// holds no project path; store paths are absolute, as in the scope file.
fn renderScopeLauncher(
    allocator: std.mem.Allocator,
    name: []const u8,
    target_path: []const u8,
    lua_ver_dot: []const u8,
    path_prepend: []const []const u8,
    lua_paths: []const []const u8,
    lua_cpaths: []const []const u8,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "#!/bin/sh\n# Generated by Moonstone (`moon sync`): runs `");
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator,
        \\` with its own environment scope,
        \\# the same one `moon exec` applies. Do not edit.
        \\env_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
        \\project_root=$(dirname -- "$(dirname -- "$env_root")")
        \\PATH=
    );
    try appendShellQuotedList(allocator, &out, path_prepend, ':');
    try out.appendSlice(allocator, "\"$env_root/bin${PATH:+:$PATH}\"\nms_path=");
    try appendShellQuotedList(allocator, &out, lua_paths, ';');
    try out.print(allocator, "\"$env_root/share/lua/{s}/?.lua;$env_root/share/lua/{s}/?/init.lua;\"\nms_cpath=", .{ lua_ver_dot, lua_ver_dot });
    try appendShellQuotedList(allocator, &out, lua_cpaths, ';');
    try out.append(allocator, '"');
    for (luaCmoduleExtensions()) |extension| {
        try out.print(allocator, "$env_root/lib/lua/{s}/?{s};", .{ lua_ver_dot, extension });
    }
    // Lua 5.2+ reads LUA_PATH_5_x before LUA_PATH when it is set (moon exec
    // and moon run set it), so the scope goes in front of both.
    try out.appendSlice(allocator,
        \\"
        \\LUA_PATH="$ms_path${LUA_PATH:-;}"
        \\LUA_CPATH="$ms_cpath${LUA_CPATH:-;}"
        \\export PATH LUA_PATH LUA_CPATH
        \\for v in 5_2 5_3 5_4 5_5; do
        \\  eval "set=\${LUA_PATH_$v+x}"; [ -z "$set" ] || eval "export LUA_PATH_$v=\"\$ms_path\$LUA_PATH_$v\""
        \\  eval "set=\${LUA_CPATH_$v+x}"; [ -z "$set" ] || eval "export LUA_CPATH_$v=\"\$ms_cpath\$LUA_CPATH_$v\""
        \\done
    );
    try out.appendSlice(allocator, "\nexec ");
    try appendShellQuoted(allocator, &out, target_path);
    try out.appendSlice(allocator, " \"$@\"\n");
    return out.toOwnedSlice(allocator);
}

fn writeScopeLauncher(io: std.Io, launcher: ScopeLauncher, content: []const u8) !void {
    // Remove the projected entry first: it is a symlink into the store, and
    // writing through it would modify an immutable artifact.
    launcher.bin_dir.deleteFile(io, launcher.name) catch |err| {
        if (err != error.FileNotFound) return err;
    };
    const file = try launcher.bin_dir.createFile(io, launcher.name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
}

test "scope launchers apply the scope, then the project env, then the caller's" {
    const allocator = std.testing.allocator;
    const text = try renderScopeLauncher(
        allocator,
        "luacheck",
        "/store/luacheck-1.2.0/files/bin/luacheck",
        "5.1",
        &.{"/store/luacheck-1.2.0/files/bin"},
        &.{ "/store/luacheck-1.2.0/files/share/lua/5.1/?.lua", "/store/it's/?.lua", ".moonstone/env/share/lua/5.1/?.lua" },
        &.{"/store/lfs/files/lib/lua/5.1/?.so"},
    );
    defer allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "#!/bin/sh\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "PATH='/store/luacheck-1.2.0/files/bin:'\"$env_root/bin${PATH:+:$PATH}\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ms_path='/store/luacheck-1.2.0/files/share/lua/5.1/?.lua;''/store/it'\\''s/?.lua;'\"$project_root\"/'.moonstone/env/share/lua/5.1/?.lua;'\"$env_root/share/lua/5.1/?.lua;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"$project_root\"/'.moonstone/env/share/lua/5.1/?.lua;'") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ms_cpath='/store/lfs/files/lib/lua/5.1/?.so;'\"$env_root/lib/lua/5.1/?") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "exec '/store/luacheck-1.2.0/files/bin/luacheck' \"$@\"\n"));
}

fn writeRuntimeScope(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_dir: std.Io.Dir,
    index: driver_mod.StoreDriver,
    scope_root: []const u8,
    bin_name: []const u8,
    bin_path: []const u8,
    artifact_hash: []const u8,
    include_module_paths: bool,
    runtime_bin_path: ?[]const u8,
    projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    launcher: ?ScopeLauncher,
) !void {
    const scope_dir_rel = try std.fs.path.join(allocator, &.{ scope_root, bin_name });
    defer allocator.free(scope_dir_rel);
    try env_dir.createDirPath(io, scope_dir_rel);
    var scope_dir = try env_dir.openDir(io, scope_dir_rel, .{});
    defer scope_dir.close(io);

    var scope_aw = std.Io.Writer.Allocating.init(allocator);
    defer scope_aw.deinit();
    try scope_aw.writer.print("[env]\n", .{});

    const bin_dir_path = std.fs.path.dirname(bin_path) orelse bin_path;

    var computed_runtime_bin_path: ?[]const u8 = null;
    defer if (computed_runtime_bin_path) |p| allocator.free(p);
    const effective_runtime_bin_path = if (runtime_bin_path) |p| p else blk: {
        computed_runtime_bin_path = try resolveScopedRuntimeBinPath(allocator, io, index, artifact_hash);
        break :blk computed_runtime_bin_path;
    };

    var scope_closure = try collectScopeClosure(allocator, io, index, projected_artifacts, live_links, artifact_hash);
    defer scope_closure.deinit(allocator);

    var path_prepend = std.ArrayList([]const u8).empty;
    defer {
        for (path_prepend.items) |path| allocator.free(path);
        path_prepend.deinit(allocator);
    }
    try appendUniqueOwnedPath(allocator, &path_prepend, try allocator.dupe(u8, bin_dir_path));

    var lua_paths = std.ArrayList([]const u8).empty;
    defer {
        for (lua_paths.items) |path| allocator.free(path);
        lua_paths.deinit(allocator);
    }
    var lua_cpaths = std.ArrayList([]const u8).empty;
    defer {
        for (lua_cpaths.items) |path| allocator.free(path);
        lua_cpaths.deinit(allocator);
    }

    for (scope_closure.items) |scope_artifact| {
        const art_path = try index.get_artifact_path(scope_artifact.artifact_hash) orelse continue;
        defer allocator.free(art_path);
        const provisions = try index.get_provisions(scope_artifact.artifact_hash);
        defer deinitProvisions(allocator, provisions);

        for (provisions.bins) |provision| {
            const bin_dir = std.fs.path.dirname(provision.path) orelse continue;
            try appendUniqueOwnedPath(allocator, &path_prepend, try std.fs.path.join(allocator, &.{ art_path, "files", bin_dir }));
        }
        if (!include_module_paths) continue;
        try appendArtifactModulePaths(allocator, io, art_path, provisions, scope_artifact.name, &lua_paths, &lua_cpaths);
    }
    if (effective_runtime_bin_path) |runtime_path| {
        try appendUniqueOwnedPath(allocator, &path_prepend, try allocator.dupe(u8, runtime_path));
    }

    try writeScopedPathPrepend(&scope_aw.writer, path_prepend.items);

    if (lua_paths.items.len > 0) try writeTomlPathList(&scope_aw.writer, "lua_path", lua_paths.items);
    if (lua_cpaths.items.len > 0) try writeTomlPathList(&scope_aw.writer, "lua_cpath", lua_cpaths.items);

    try scope_aw.writer.flush();
    const scope_toml_file = try scope_dir.createFile(io, "env.toml", .{});
    defer scope_toml_file.close(io);
    try scope_toml_file.writeStreamingAll(io, scope_aw.writer.buffer[0..scope_aw.writer.end]);

    // A binary that needs Lua module paths or an isolated interpreter cannot
    // run from a plain symlink outside `moon exec`. Windows keeps the plain
    // projection: its launchers are a separate contract (see PROJECT_ENVIRONMENT.md).
    if (comptime builtin.os.tag == .windows) return;
    const scope_launcher = launcher orelse return;
    if (lua_paths.items.len == 0 and lua_cpaths.items.len == 0 and effective_runtime_bin_path == null) return;
    const content = try renderScopeLauncher(allocator, scope_launcher.name, bin_path, scope_launcher.lua_ver_dot, path_prepend.items, lua_paths.items, lua_cpaths.items);
    defer allocator.free(content);
    try writeScopeLauncher(io, scope_launcher, content);
}
fn writeLiveLinkScriptShim(
    allocator: std.mem.Allocator,
    io: std.Io,
    bin_dir: std.Io.Dir,
    bin_name: []const u8,
    source_path: []const u8,
    script_command: []const u8,
    /// The package's own interpreter (see liveLinkRuntimeBinPath), used when
    /// its checkout has no synced environment of its own. Without it the shim
    /// would fall back to whatever `lua` the caller has on PATH.
    runtime_bin_path: ?[]const u8,
    /// The module paths of the package's runtime dependencies as the project
    /// resolved them (liveLinkDependencyModulePaths), searched after the
    /// checkout's own environment.
    dependency_paths: ModulePaths,
) !void {
    const entry = if (std.mem.startsWith(u8, script_command, "lua ")) script_command[4..] else script_command;
    // Appended path lists, each entry led by `;`.
    var dep_lua = std.ArrayList(u8).empty;
    defer dep_lua.deinit(allocator);
    for (dependency_paths.lua.items) |path| {
        try dep_lua.append(allocator, ';');
        try dep_lua.appendSlice(allocator, path);
    }
    var dep_c = std.ArrayList(u8).empty;
    defer dep_c.deinit(allocator);
    for (dependency_paths.c.items) |path| {
        try dep_c.append(allocator, ';');
        try dep_c.appendSlice(allocator, path);
    }
    var posix_lua = std.ArrayList(u8).empty;
    defer posix_lua.deinit(allocator);
    if (dep_lua.items.len > 0) {
        try posix_lua.appendSlice(allocator, "LUA_PATH_STR=\"$LUA_PATH_STR\"");
        try appendShellQuoted(allocator, &posix_lua, dep_lua.items);
        try posix_lua.append(allocator, '\n');
    }
    var posix_c = std.ArrayList(u8).empty;
    defer posix_c.deinit(allocator);
    if (dep_c.items.len > 0) {
        try posix_c.appendSlice(allocator, "LUA_CPATH_STR=\"$LUA_CPATH_STR\"");
        try appendShellQuoted(allocator, &posix_c, dep_c.items);
        try posix_c.append(allocator, '\n');
    }
    const exe_suffix = if (comptime builtin.os.tag == .windows) ".exe" else "";
    var fallback_lua: []const u8 = try std.fmt.allocPrint(allocator, "lua{s}", .{exe_suffix});
    defer allocator.free(fallback_lua);
    if (runtime_bin_path) |runtime_dir| for ([_][]const u8{ "lua", "luajit" }) |interpreter| {
        const candidate = try std.fmt.allocPrint(allocator, "{s}{c}{s}{s}", .{ runtime_dir, std.fs.path.sep, interpreter, exe_suffix });
        if (std.Io.Dir.cwd().access(io, candidate, .{})) |_| {
            allocator.free(fallback_lua);
            fallback_lua = candidate;
            break;
        } else |_| allocator.free(candidate);
    };
    const shim_name = if (comptime builtin.os.tag == .windows)
        try std.fmt.allocPrint(allocator, "{s}.cmd", .{bin_name})
    else
        try allocator.dupe(u8, bin_name);
    defer allocator.free(shim_name);

    const shim = if (comptime builtin.os.tag == .windows) try std.fmt.allocPrint(allocator,
        \\@echo off
        \\setlocal EnableExtensions DisableDelayedExpansion
        \\set "TOOL_ROOT={s}"
        \\set "LUA_BIN=%TOOL_ROOT%\\.moonstone\\env\\bin\\lua.exe"
        \\if not exist "%LUA_BIN%" set "LUA_BIN={s}"
        \\set "LUA_PATH=%TOOL_ROOT%\\src\\?.lua;%TOOL_ROOT%\\src\\?\\init.lua{s};%LUA_PATH%;;"
        \\set "LUA_CPATH=%TOOL_ROOT%\\.moonstone\\env\\lib\\lua\\?.dll{s};%LUA_CPATH%;;"
        \\"%LUA_BIN%" "%TOOL_ROOT%\\{s}" %*
        \\exit /b %ERRORLEVEL%
        \\
    , .{ source_path, fallback_lua, dep_lua.items, dep_c.items, entry }) else try std.fmt.allocPrint(allocator,
        \\#!/usr/bin/env sh
        \\set -eu
        \\TOOL_ROOT="{s}"
        \\LUA_BIN="$TOOL_ROOT/.moonstone/env/bin/lua"
        \\if [ ! -x "$LUA_BIN" ]; then LUA_BIN="{s}"; fi
        \\
        \\LUA_PATH_STR="$TOOL_ROOT/src/?.lua;$TOOL_ROOT/src/?/init.lua"
        \\if [ -d "$TOOL_ROOT/.moonstone/env/share/lua" ]; then
        \\  for d in "$TOOL_ROOT/.moonstone/env/share/lua/"*; do
        \\    if [ -d "$d" ]; then
        \\      V=$(basename "$d")
        \\      LUA_PATH_STR="$LUA_PATH_STR;$TOOL_ROOT/.moonstone/env/share/lua/$V/?.lua;$TOOL_ROOT/.moonstone/env/share/lua/$V/?/init.lua"
        \\    fi
        \\  done
        \\fi
        \\{s}export LUA_PATH="$LUA_PATH_STR;${{LUA_PATH:-}};;"
        \\
        \\LUA_CPATH_STR=""
        \\if [ -d "$TOOL_ROOT/.moonstone/env/lib/lua" ]; then
        \\  for d in "$TOOL_ROOT/.moonstone/env/lib/lua/"*; do
        \\    if [ -d "$d" ]; then
        \\      V=$(basename "$d")
        \\      LUA_CPATH_STR="$LUA_CPATH_STR;$TOOL_ROOT/.moonstone/env/lib/lua/$V/?.so;$TOOL_ROOT/.moonstone/env/lib/lua/$V/?.dylib"
        \\    fi
        \\  done
        \\fi
        \\{s}export LUA_CPATH="${{LUA_CPATH_STR#;}};${{LUA_CPATH:-}};;"
        \\
        \\exec "$LUA_BIN" "$TOOL_ROOT/{s}" "$@"
        \\
    , .{ source_path, fallback_lua, posix_lua.items, posix_c.items, entry });
    defer allocator.free(shim);

    bin_dir.deleteFile(io, shim_name) catch |err| {
        if (err != error.FileNotFound) return err;
    };
    const file = try bin_dir.createFile(io, shim_name, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, shim);
    if (comptime builtin.os.tag != .windows) {
        try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o755));
    }
}

const ProjectionMethod = enum { linked, copied };

/// Zig 0.16's Windows `Dir.symLink` sets the reparse point itself. Its
/// `deviceIoControl(.SET_REPARSE_POINT)` maps `PRIVILEGE_NOT_HELD` and
/// `ACCESS_DENIED` explicitly, but sends every other NTSTATUS through
/// `windows.unexpectedStatus`; that intentionally loses the status and returns
/// `error.Unexpected`. Wine's `STATUS_NOT_SUPPORTED` (0xc00000bb) therefore
/// reaches Moonstone as `Unexpected`, with no status value left to inspect.
///
/// Keep that unavoidable compatibility escape hatch at this exact derived-env
/// projection boundary. Do not apply it to other filesystem operations: their
/// `Unexpected` errors still propagate normally.
fn isWindowsProjectionSymlinkFallback(err: anyerror) bool {
    if (comptime builtin.os.tag != .windows) return false;
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.Unexpected => true,
        else => false,
    };
}

/// `Dir.symLink` creates the destination as a normal entry before attempting
/// to set its Windows reparse point. Remove that partial entry before copying
/// after an unavailable-symlink fallback; otherwise the failed link can block
/// the replacement copy.
fn removeFailedFileSymlinkEntry(io: std.Io, destination_dir: std.Io.Dir, destination_name: []const u8) !void {
    destination_dir.deleteFile(io, destination_name) catch |err| {
        if (err != error.FileNotFound) return err;
    };
}

fn removeFailedDirectorySymlinkEntry(io: std.Io, destination_dir: std.Io.Dir, destination_name: []const u8) !void {
    destination_dir.deleteTree(io, destination_name) catch |err| {
        if (err != error.FileNotFound) return err;
    };
}

/// A package descriptor's public binary name is logical (`lua`), while a
/// Windows store payload is physically suffixed (`lua.exe`, `tool.cmd`, or
/// `tool.bat`). Preserve that physical suffix in the environment so both PATH
/// and explicit environment-bin lookup can execute the projected file.
fn windowsExecutableProjectionExtension(
    logical_name: []const u8,
    source_path: []const u8,
    is_windows: bool,
) ?[]const u8 {
    if (!is_windows or std.fs.path.extension(logical_name).len != 0) return null;
    return executable.windowsExecutableExtension(source_path);
}

fn needsWindowsExeProjection(
    logical_name: []const u8,
    source_path: []const u8,
    is_windows: bool,
) bool {
    return windowsExecutableProjectionExtension(logical_name, source_path, is_windows) != null;
}

fn projectFileWithFallback(
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
    destination_name: []const u8,
) !ProjectionMethod {
    destination_dir.deleteFile(io, destination_name) catch |err| {
        if (err != error.FileNotFound) return err;
    };
    destination_dir.symLink(io, source_path, destination_name, .{}) catch |err| {
        if (!isWindowsProjectionSymlinkFallback(err)) return err;
        // A project environment is derived state, unlike the immutable store.
        // Copy only this projection when Windows cannot create its symlink.
        try removeFailedFileSymlinkEntry(io, destination_dir, destination_name);
        try std.Io.Dir.cwd().copyFile(source_path, destination_dir, destination_name, io, .{ .replace = true });
        return .copied;
    };
    return .linked;
}

fn projectFile(
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
    destination_name: []const u8,
) !void {
    _ = try projectFileWithFallback(io, destination_dir, source_path, destination_name);
}

/// Projected PE launchers need co-located DLLs in the environment. A symlinked
/// launcher resolves those from its store directory, but a copied launcher
/// does not. Copy only immediate sibling DLLs; never recurse or copy arbitrary
/// files. Replacing an existing entry makes rebuilds converge on this source.
fn copySiblingDllsForWindows(
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
    is_windows: bool,
) !void {
    if (!is_windows) return;

    const source_parent = std.fs.path.dirname(source_path) orelse return;
    var source_dir = try std.Io.Dir.cwd().openDir(io, source_parent, .{ .iterate = true });
    defer source_dir.close(io);

    var iterator = source_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.ascii.eqlIgnoreCase(std.fs.path.extension(entry.name), ".dll")) continue;
        // Remove first rather than allowing a replacement copy to follow an
        // old projected symlink. This makes collisions safe and deterministic
        // across environment rebuilds.
        destination_dir.deleteFile(io, entry.name) catch |err| {
            if (err != error.FileNotFound) return err;
        };
        try source_dir.copyFile(entry.name, destination_dir, entry.name, io, .{ .replace = false });
    }
}

fn projectExecutable(
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
    destination_name: []const u8,
    is_windows: bool,
) !void {
    _ = try projectFileWithFallback(io, destination_dir, source_path, destination_name);
    try copySiblingDllsForWindows(io, destination_dir, source_path, is_windows);
}

fn projectTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
) !void {
    var source_dir = std.Io.Dir.openDirAbsolute(io, source_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer source_dir.close(io);

    var iterator = source_dir.iterate();
    while (try iterator.next(io)) |entry| {
        const source_file = try std.fs.path.join(allocator, &.{ source_path, entry.name });
        defer allocator.free(source_file);

        if (entry.kind == .directory) {
            try destination_dir.createDirPath(io, entry.name);
            var child_destination_dir = try destination_dir.openDir(io, entry.name, .{});
            defer child_destination_dir.close(io);
            try projectTree(allocator, io, child_destination_dir, source_file);
        } else {
            try projectFile(io, destination_dir, source_file, entry.name);
        }
    }
}

fn projectDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    destination_dir: std.Io.Dir,
    source_path: []const u8,
    destination_name: []const u8,
) !void {
    destination_dir.deleteTree(io, destination_name) catch |err| {
        if (err != error.FileNotFound) return err;
    };

    destination_dir.symLink(io, source_path, destination_name, .{ .is_directory = true }) catch |err| {
        if (!isWindowsProjectionSymlinkFallback(err)) return err;
        try removeFailedDirectorySymlinkEntry(io, destination_dir, destination_name);
        try destination_dir.createDirPath(io, destination_name);
        var copied_dir = try destination_dir.openDir(io, destination_name, .{});
        defer copied_dir.close(io);
        try projectTree(allocator, io, copied_dir, source_path);
        return;
    };
}

/// Resolve a projected package's real directory.
///
/// `debug.getinfo`-style self-location is only useful if the recorded root is
/// the real one, so the projected path is resolved through any symlink on the
/// way to it. A path that cannot be resolved (a link target removed between
/// resolution and projection) is recorded verbatim rather than failing the
/// sync: the caller has already accepted that directory as the dependency.
fn resolveRealPackageRoot(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    // `realPathFileAlloc` returns a sentinel-terminated `[:0]u8` (its
    // underlying allocation is one byte larger than its reported length).
    // Coercing that directly to the non-sentinel `[]const u8` this function
    // returns would erase the sentinel from the type the eventual
    // `allocator.free` sees, freeing one byte short of what was actually
    // allocated. Re-dupe into a plain allocation whose length matches its
    // own allocation size.
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return try allocator.dupe(u8, path),
    };
    defer allocator.free(real);
    return try allocator.dupe(u8, real);
}

fn appendPackageRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: *std.ArrayList(package_root_mod.PackageRoot),
    package_name: []const u8,
    package_path: []const u8,
    projection: package_root_mod.Projection,
) !void {
    const key = try package_root_mod.environmentKey(allocator, package_name);
    errdefer allocator.free(key);
    const root = try resolveRealPackageRoot(allocator, io, package_path);
    errdefer allocator.free(root);

    for (roots.items, 0..) |existing, index| {
        if (!std.mem.eql(u8, existing.key, key)) continue;

        if (existing.root.len == 0 or std.mem.eql(u8, existing.root, root)) {
            // Already ambiguous, or the same package seen twice — e.g. as a
            // live link and again through a fallback projection.
            allocator.free(key);
            allocator.free(root);
            return;
        }

        if (std.mem.eql(u8, existing.name, package_name)) {
            // One coordinate projected from two directories. Which one owns
            // the name is genuinely unanswerable, so record it as ambiguous
            // and export neither rather than exporting a path that is wrong
            // half the time. This stays additive: dropping a convenience
            // variable must not fail a closure the rest of the linker accepts.
            // An empty slice is a safe replacement: `Allocator.free` returns
            // early for a zero-length slice, so the entry still deinits.
            allocator.free(roots.items[index].root);
            roots.items[index].root = "";
            allocator.free(key);
            allocator.free(root);
            return;
        }

        // Two distinct coordinates normalizing onto one variable name. That is
        // a naming problem in the project, not an ambiguity Moonstone can
        // resolve. `key` and `root` are released by this function's errdefers.
        error_context.setFmt(
            allocator,
            "Packages '{s}' and '{s}' both map to environment variable '{s}'. Rename one package so its projected root is unambiguous.",
            .{ existing.name, package_name, key },
        );
        return error.PackageRootConflict;
    }

    const name = try allocator.dupe(u8, package_name);
    errdefer allocator.free(name);
    try roots.append(allocator, .{
        .name = name,
        .root = root,
        .key = key,
        .projection = projection,
    });
}

/// Packages that publish no `lua_module` provisions -- a `bin_lua` tool such
/// as moonstone/clingy keeps its library under `libexec/clingy/src` -- are
/// still projected into the environment by directory (see the fallbacks in
/// the module projection below). A tool scope that depends on one needs the
/// same directory on its own Lua path, or the tool's `require` fails when it
/// runs through its launcher or `moon exec`. Returns the first directory the
/// projection would use, as an absolute path.
fn fallbackModuleRoot(allocator: std.mem.Allocator, io: std.Io, art_path: []const u8, pkg_name: []const u8) !?[]const u8 {
    const local_name = packageLocalName(pkg_name);
    const candidates = [_][]const []const u8{
        &.{ art_path, "files", "lua" },
        &.{ art_path, "files", "src" },
        &.{ art_path, "files", "libexec", local_name, "src" },
        &.{ art_path, "files", "libexec", local_name, "lua" },
    };
    for (candidates) |parts| {
        const candidate = try std.fs.path.join(allocator, parts);
        var dir = std.Io.Dir.openDirAbsolute(io, candidate, .{}) catch |err| {
            allocator.free(candidate);
            if (err == error.FileNotFound or err == error.NotDir) continue;
            return err;
        };
        dir.close(io);
        return candidate;
    }
    return null;
}

fn packageLocalName(pkg_name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, pkg_name, '/')) |pos| return pkg_name[pos + 1 ..];
    return pkg_name;
}

/// A path/link dependency has no artifact provision index to tell us its Lua
/// module names.  Package names are not a reliable substitute: for example,
/// `hydronium/core` exports `hydronium`, while `hydronium/ink-lab` exports
/// `hydronium_ink_lab`.  Project every top-level Lua module under `src/` so a
/// local development dependency has the same import surface as its packaged
/// artifact.  Existing explicit projections win, which preserves collision
/// precedence for the consuming project.
/// Where a role's Lua modules are projected: the root tree on LUA_PATH, the
/// language-server-only tree for tools, or nowhere.
fn moduleTreeForPolicy(policy: @import("../domain/dependency_role.zig").ProjectionPolicy) ?[]const u8 {
    if (policy.link_lua_modules_to_root) return "share/lua";
    if (policy.expose_tool_scope) return "share/lua-tools";
    return null;
}

fn projectLiveSourceModules(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_dir: std.Io.Dir,
    source_path: []const u8,
    module_tree: []const u8,
    lua_ver_dot: []const u8,
) !void {
    const source_src = try std.fs.path.join(allocator, &.{ source_path, "src" });
    defer allocator.free(source_src);
    // Local path locators may be project-relative after locked replay.  Use
    // the working directory just as the other live-link projections below do;
    // openDirAbsolute asserts on a valid relative locator.
    var source_dir = std.Io.Dir.cwd().openDir(io, source_src, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer source_dir.close(io);
    const tree_root = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot });
    defer allocator.free(tree_root);
    try env_dir.createDirPath(io, tree_root);

    var entries = source_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory and (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".lua"))) continue;
        const destination = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, entry.name });
        defer allocator.free(destination);
        env_dir.access(io, destination, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            const source = try std.fs.path.join(allocator, &.{ source_src, entry.name });
            defer allocator.free(source);
            if (entry.kind == .directory) {
                try env_dir.createDirPath(io, destination);
                var destination_dir = try env_dir.openDir(io, destination, .{});
                defer destination_dir.close(io);
                try projectTree(allocator, io, destination_dir, source);
            } else {
                try projectFile(io, env_dir, source, destination);
            }
        };
    }
}

fn appendUniqueDependency(
    allocator: std.mem.Allocator,
    dependencies: *std.ArrayList(moonstone_modules.Dependency),
    dependency: moonstone_modules.Dependency,
) !void {
    for (dependencies.items) |existing| {
        if (std.mem.eql(u8, existing.name, dependency.name) and std.mem.eql(u8, existing.version, dependency.version)) return;
    }
    try dependencies.append(allocator, dependency);
}

/// Replace each group of flavor-tagged module files (`lexer@lua54.lua`,
/// `lexer@luajit.lua`, optionally `lexer.lua`) with the one file that applies
/// to `flavor`, projected under the plain name. See `platform/flavor.zig`.
///
/// Only real directories are walked. Every Lua tree under `share/lua` is
/// projected file by file, so a symlinked directory here would point into a
/// package's own sources, which must never be renamed in place.
fn resolveModuleVariants(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    relative: []const u8,
    flavor: flavor_mod.Flavor,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var names = std.ArrayList([]const u8).empty;
    var subdirectories = std.ArrayList([]const u8).empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const name = try arena.dupe(u8, entry.name);
        if (entry.kind == .directory) {
            try subdirectories.append(arena, name);
        } else {
            try names.append(arena, name);
        }
    }

    for (subdirectories.items) |name| {
        var child = try dir.openDir(io, name, .{ .iterate = true });
        defer child.close(io);
        const child_relative = if (relative.len == 0) name else try std.fs.path.join(arena, &.{ relative, name });
        try resolveModuleVariants(allocator, io, child, child_relative, flavor);
    }

    // Group variants by the name they would be projected under.
    const Group = struct { variants: std.ArrayList(flavor_mod.Variant) = .empty, files: std.ArrayList([]const u8) = .empty };
    var groups = std.StringArrayHashMapUnmanaged(Group).empty;
    for (names.items) |name| {
        const variant = flavor_mod.parse(name) catch {
            error_context.setFmt(
                allocator,
                "Module variant '{s}{s}{s}' has tags out of order or repeated. Write at most one tag per kind, in the order language, os, arch (for example 'lexer@lua54@linux.lua').",
                .{ relative, if (relative.len == 0) "" else "/", name },
            );
            return error.InvalidModuleVariant;
        } orelse continue;
        const projected = try variant.projectedNameAlloc(arena);
        const slot = try groups.getOrPut(arena, projected);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        try slot.value_ptr.variants.append(arena, variant);
        try slot.value_ptr.files.append(arena, name);
    }

    var group_iterator = groups.iterator();
    while (group_iterator.next()) |group| {
        const projected = group.key_ptr.*;
        const files = group.value_ptr.files.items;
        var has_base = false;
        for (names.items) |name| {
            if (std.mem.eql(u8, name, projected)) has_base = true;
        }

        switch (flavor_mod.select(group.value_ptr.variants.items, has_base, flavor)) {
            .variant => |chosen| {
                try dir.rename(files[chosen], dir, projected, io);
                for (files, 0..) |file, position| {
                    if (position != chosen) try dir.deleteFile(io, file);
                }
            },
            .base, .none => for (files) |file| try dir.deleteFile(io, file),
            .ambiguous => |pair| {
                const flavor_id = try flavor.id(arena);
                error_context.setFmt(
                    allocator,
                    "Module '{s}{s}{s}' has two variants equally specific for {s}: '{s}' and '{s}'. Add a variant tagged for both, or remove one.",
                    .{ relative, if (relative.len == 0) "" else "/", projected, flavor_id, files[pair.first], if (pair.second) |second| files[second] else projected },
                );
                return error.AmbiguousModuleVariant;
            },
        }
    }
}

fn writeTomlString(writer: anytype, value: []const u8) !void {
    return @import("../domain/toml_string.zig").write(writer, value);
}

fn liveLinkScriptCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_path: []const u8,
) !?[]const u8 {
    const main_path = try std.fs.path.join(allocator, &.{ source_path, "src", "main.lua" });
    defer allocator.free(main_path);

    std.Io.Dir.cwd().access(io, main_path, .{}) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };

    return try allocator.dupe(u8, "lua src/main.lua");
}

pub fn link_project_env(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_root: std.Io.Dir,
    index: driver_mod.StoreDriver,
    projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    project_runtime_name: []const u8,
    env_map: *std.process.Environ.Map,
    project: moonstone_modules.Project,
) !void {
    try link_project_env_at(allocator, io, project_root, index, projected_artifacts, live_links, ".moonstone/env", env_map, project_runtime_name, project);
}

pub fn link_project_env_at(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_root: std.Io.Dir,
    index: driver_mod.StoreDriver,
    all_projected_artifacts: []const ProjectedArtifact,
    live_links: []const LiveLink,
    env_path: []const u8,
    env_map: *std.process.Environ.Map,
    project_runtime_name: []const u8,
    project: moonstone_modules.Project,
) !void {
    // Scope closures see every realization; the environment's own projection
    // sees only the artifacts that project into it (see
    // `projectsIntoEnvironment`).
    var environment_artifacts = std.ArrayList(ProjectedArtifact).empty;
    defer environment_artifacts.deinit(allocator);
    for (all_projected_artifacts, 0..) |artifact, artifact_index| {
        if (projectsIntoEnvironment(all_projected_artifacts, artifact_index)) try environment_artifacts.append(allocator, artifact);
    }
    const projected_artifacts = environment_artifacts.items;
    const MapType = struct { path: []const u8, artifact_hash: []const u8, role: @import("../domain/dependency_role.zig").DependencyRole };
    const UnmanagedMap = std.StringArrayHashMapUnmanaged(MapType);

    var public_bin_map = UnmanagedMap.empty;
    defer {
        var it = public_bin_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        public_bin_map.deinit(allocator);
    }

    var tool_bin_map = UnmanagedMap.empty;
    defer {
        var it = tool_bin_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        tool_bin_map.deinit(allocator);
    }

    var helper_bin_map = UnmanagedMap.empty;
    defer {
        var it = helper_bin_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        helper_bin_map.deinit(allocator);
    }

    var lua_map = UnmanagedMap.empty;
    defer {
        var it = lua_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        lua_map.deinit(allocator);
    }

    var cmod_map = UnmanagedMap.empty;
    defer {
        var it = cmod_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        cmod_map.deinit(allocator);
    }

    var native_lib_map = UnmanagedMap.empty;
    defer {
        var it = native_lib_map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.path);
            allocator.free(e.value_ptr.artifact_hash);
        }
        native_lib_map.deinit(allocator);
    }

    var runtime_info: ?driver_mod.RuntimeProvision = null;
    defer if (runtime_info) |*r| r.deinit(allocator);

    var project_runtime_bin_path: ?[]const u8 = null;
    defer if (project_runtime_bin_path) |pth| allocator.free(pth);

    // 2. Query all provisions and check for conflicts
    for (projected_artifacts) |pa| {
        const hash = pa.artifact_hash;
        const policy = pa.role.getProjectionPolicy();

        if (policy.metadata_only) continue;

        // A locally-sourced package (path or link) has no
        // entry in the content-addressed store -- it is live source on disk --
        // but it already carries the path it lives at. Prefer that over a
        // store lookup that can only fail for it.
        const art_path = if (pa.path) |p|
            try allocator.dupe(u8, p)
        else
            try index.get_artifact_path(hash) orelse return error.ArtifactMissingFromStoreIndex;
        defer allocator.free(art_path);

        // Runtime artifacts that are not the project's selected runtime are
        // isolated runtimes pulled in by tool/bin packages. They must not
        // contribute public bins/modules to the root environment (that would
        // conflict with the project runtime), but they remain available for
        // scoped bin-runtime env resolution.
        const is_project_runtime = pa.kind != .runtime or blk: {
            const bare_project = if (std.mem.startsWith(u8, project_runtime_name, "moonstone/")) project_runtime_name["moonstone/".len..] else project_runtime_name;
            const bare_artifact = if (std.mem.startsWith(u8, pa.name, "moonstone/")) pa.name["moonstone/".len..] else pa.name;
            break :blk std.mem.eql(u8, bare_project, bare_artifact);
        };
        if (!is_project_runtime) continue;

        if (try index.get_provision_runtime(hash)) |r| {
            var provision = r;
            // Only treat the artifact as the project runtime if its name matches;
            // other runtimes are isolated runtimes for tool/bin packages.
            const bare_project_rt = if (std.mem.startsWith(u8, project_runtime_name, "moonstone/")) project_runtime_name["moonstone/".len..] else project_runtime_name;
            const bare_provision_rt = if (std.mem.startsWith(u8, provision.name, "moonstone/")) provision.name["moonstone/".len..] else provision.name;
            if (std.mem.eql(u8, bare_provision_rt, bare_project_rt)) {
                if (runtime_info) |existing| {
                    if (!@import("../resolution/options.zig").runtimeAbiMatches(existing.abi, provision.abi)) {
                        provision.deinit(allocator);
                        return error.ABIMismatch;
                    }
                }
                if (runtime_info == null) {
                    runtime_info = provision;
                    if (project_runtime_bin_path) |old_bin| allocator.free(old_bin);
                    project_runtime_bin_path = try std.fs.path.join(allocator, &.{ art_path, "files", "bin" });
                } else {
                    provision.deinit(allocator);
                }
            } else {
                provision.deinit(allocator);
            }
        }

        const provs = try index.get_provisions(hash);
        defer {
            for (provs.bins) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.bin_luas) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.headers) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.libs) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.lua_modules) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.lua_cmodules) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.scripts) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.assets) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            for (provs.ballad_plugins) |p| {
                var mut_p = p;
                mut_p.deinit(allocator);
            }
            allocator.free(provs.bins);
            allocator.free(provs.bin_luas);
            allocator.free(provs.headers);
            allocator.free(provs.libs);
            allocator.free(provs.lua_modules);
            allocator.free(provs.lua_cmodules);
            allocator.free(provs.scripts);
            allocator.free(provs.assets);
            allocator.free(provs.ballad_plugins);
        }

        for (provs.bins) |b| {
            const abs_bin_path = try std.fs.path.join(allocator, &.{ art_path, "files", b.path });
            if (policy.expose_public_bins) {
                if (public_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (public_bin_map.contains(namespaced)) return error.BinConflict;
                        try public_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try public_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            } else if (policy.expose_tool_scope) {
                if (tool_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (tool_bin_map.contains(namespaced)) return error.BinConflict;
                        try tool_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try tool_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            } else if (policy.expose_helper_scope) {
                if (helper_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (helper_bin_map.contains(namespaced)) return error.BinConflict;
                        try helper_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try helper_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            }
        }

        for (provs.bin_luas) |b| {
            const abs_bin_path = try std.fs.path.join(allocator, &.{ art_path, "files", b.path });
            if (policy.expose_public_bins) {
                if (public_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (public_bin_map.contains(namespaced)) return error.BinConflict;
                        try public_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try public_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            } else if (policy.expose_tool_scope) {
                if (tool_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (tool_bin_map.contains(namespaced)) return error.BinConflict;
                        try tool_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try tool_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            } else if (policy.expose_helper_scope) {
                if (helper_bin_map.get(b.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) {
                        const namespaced = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ pa.name, b.name });
                        if (helper_bin_map.contains(namespaced)) return error.BinConflict;
                        try helper_bin_map.put(allocator, namespaced, .{
                            .path = abs_bin_path,
                            .artifact_hash = try allocator.dupe(u8, hash),
                            .role = pa.role,
                        });
                    }
                } else {
                    try helper_bin_map.put(allocator, try allocator.dupe(u8, b.name), .{
                        .path = abs_bin_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            }
        }

        for (provs.lua_modules) |m| {
            if (policy.link_lua_modules_to_root) {
                if (lua_map.get(m.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) return error.ModuleConflict;
                } else {
                    const rel_file = if (std.mem.startsWith(u8, m.path, "${build}/"))
                        m.path["${build}/".len..]
                    else
                        m.name;
                    const abs_lua_path = try std.fs.path.join(allocator, &.{ art_path, "files", rel_file });
                    try lua_map.put(allocator, try allocator.dupe(u8, m.name), .{
                        .path = abs_lua_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            }
        }

        for (provs.lua_cmodules) |m| {
            if (policy.link_cmodules_to_root) {
                if (cmod_map.get(m.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, hash)) return error.ModuleConflict;
                } else {
                    const abs_cmod_path = try std.fs.path.join(allocator, &.{ art_path, "files", m.path });
                    try cmod_map.put(allocator, try allocator.dupe(u8, m.name), .{
                        .path = abs_cmod_path,
                        .artifact_hash = try allocator.dupe(u8, hash),
                        .role = pa.role,
                    });
                }
            }
        }

        for (provs.libs) |library| {
            if (!policy.link_cmodules_to_root) continue;
            if (library.linkage == .static) continue;
            const library_file_name = std.fs.path.basename(library.path);
            if (native_lib_map.get(library_file_name)) |existing| {
                if (!std.mem.eql(u8, existing.artifact_hash, hash)) return error.NativeLibraryConflict;
                continue;
            }
            const absolute_library_path = try std.fs.path.join(allocator, &.{ art_path, "files", library.path });
            try native_lib_map.put(allocator, try allocator.dupe(u8, library_file_name), .{
                .path = absolute_library_path,
                .artifact_hash = try allocator.dupe(u8, hash),
                .role = pa.role,
            });
        }
    }

    // 2b. Collect native libraries a linked working tree declares for itself.
    //
    // A `path:`/`link:` dependency has no artifact manifest and no target
    // matrix: it is one concrete directory on this host, so its own
    // `moonstone.toml` is the declaration site. The entries join the same
    // loader-visible map as artifact provisions, keyed by the same basename,
    // so a collision between a live tree and a store artifact is still an
    // explicit conflict. A live link's owner identity is its source root
    // rather than an artifact hash.
    for (live_links) |live_link| {
        const live_policy = live_link.role.getProjectionPolicy();
        if (live_policy.metadata_only or !live_policy.link_cmodules_to_root) continue;

        const declared = try linked_native_library.collect(allocator, io, live_link.pkg_name, live_link.source_path);
        defer declared.deinit(allocator);

        for (declared.items) |library| {
            // Static archives stay inspectable in the package tree but never
            // enter the loader path, exactly as for artifact provisions.
            if (library.linkage == .static) continue;

            if (native_lib_map.get(library.file_name)) |existing| {
                if (!std.mem.eql(u8, existing.artifact_hash, live_link.source_path)) {
                    error_context.setFmt(
                        allocator,
                        "Native library '{s}' is provided by more than one selected dependency ('{s}' declares '{s}'). Rename one library or drop one of the dependencies, then run 'moon sync'.",
                        .{ library.file_name, live_link.pkg_name, library.source_path },
                    );
                    return error.NativeLibraryConflict;
                }
                continue;
            }

            const projected_name = try allocator.dupe(u8, library.file_name);
            errdefer allocator.free(projected_name);
            const projected_path = try allocator.dupe(u8, library.source_path);
            errdefer allocator.free(projected_path);
            try native_lib_map.put(allocator, projected_name, .{
                .path = projected_path,
                .artifact_hash = try allocator.dupe(u8, live_link.source_path),
                .role = live_link.role,
            });
        }
    }

    // 2b-bis. Build the Lua C modules declared in `[[build.lua_cmodule]]` by
    // the project itself and by live-linked packages, for the host, and
    // project them like artifact C modules (step 4b). See `native_build.zig`.
    // Collect type-stub directories (`[provides] types`) from the same
    // packages; they are linked under `share/types/` after the env is rebuilt.
    var types_links = std.ArrayList(TypesLink).empty;
    defer {
        for (types_links.items) |entry| entry.deinit(allocator);
        types_links.deinit(allocator);
    }
    {
        const root_abs = try project_root.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root_abs);

        const NativeSource = struct { name: []const u8, root: []const u8, role: @import("../domain/dependency_role.zig").DependencyRole };
        var sources = std.ArrayList(NativeSource).empty;
        defer sources.deinit(allocator);
        try sources.append(allocator, .{ .name = project.name, .root = root_abs, .role = .runtime });
        for (live_links) |live_link| {
            const live_policy = live_link.role.getProjectionPolicy();
            if (live_policy.metadata_only or !live_policy.link_cmodules_to_root) continue;
            try sources.append(allocator, .{ .name = live_link.pkg_name, .root = live_link.source_path, .role = live_link.role });
        }

        for (sources.items) |source| {
            try collectDeclaredTypes(allocator, io, source.name, source.root, &types_links);

            if (!native_build.declaresModules(allocator, io, source.root)) continue;
            const built = try native_build.buildDeclared(allocator, io, source.name, source.root, null, env_map);
            defer built.deinit(allocator);
            for (built.items) |module| {
                if (cmod_map.get(module.name)) |existing| {
                    if (!std.mem.eql(u8, existing.artifact_hash, source.root)) {
                        error_context.setFmt(
                            allocator,
                            "Lua C module '{s}' is built by '{s}' and also provided by another selected dependency. Rename one module or drop one of the dependencies, then run 'moon sync'.",
                            .{ module.name, source.name },
                        );
                        return error.ModuleConflict;
                    }
                    continue;
                }
                const key = try allocator.dupe(u8, module.name);
                errdefer allocator.free(key);
                const module_path = try allocator.dupe(u8, module.source_path);
                errdefer allocator.free(module_path);
                try cmod_map.put(allocator, key, .{
                    .path = module_path,
                    .artifact_hash = try allocator.dupe(u8, source.root),
                    .role = source.role,
                });
            }
        }

        // Published artifacts carry stubs at `types/` in their payload.
        for (projected_artifacts) |pa| {
            const policy = pa.role.getProjectionPolicy();
            if (policy.metadata_only or !policy.link_cmodules_to_root or pa.kind == .runtime) continue;
            const art_path = if (pa.path) |p|
                try allocator.dupe(u8, p)
            else
                (try index.get_artifact_path(pa.artifact_hash)) orelse continue;
            defer allocator.free(art_path);
            const types_dir = try std.fs.path.join(allocator, &.{ art_path, "files", "types" });
            defer allocator.free(types_dir);
            var probe = std.Io.Dir.cwd().openDir(io, types_dir, .{}) catch continue;
            probe.close(io);
            try appendTypesLink(allocator, &types_links, pa.name, "types", types_dir);
        }
    }

    // 2c. Record every projected package's real root before the environment is
    // rebuilt, so `run_env` can export it. See `package_root.zig`.
    var package_roots = std.ArrayList(package_root_mod.PackageRoot).empty;
    defer {
        for (package_roots.items) |entry| entry.deinit(allocator);
        package_roots.deinit(allocator);
    }
    for (live_links) |live_link| {
        if (live_link.role.getProjectionPolicy().metadata_only) continue;
        try appendPackageRoot(allocator, io, &package_roots, live_link.pkg_name, live_link.source_path, .live);
    }
    for (projected_artifacts) |pa| {
        if (pa.role.getProjectionPolicy().metadata_only) continue;
        const payload_path = try index.getArtifactPayloadPath(pa.artifact_hash) orelse continue;
        defer allocator.free(payload_path);
        try appendPackageRoot(allocator, io, &package_roots, pa.name, payload_path, .store);
    }

    if (runtime_info == null) {
        runtime_info = try runtimeInfoFromLiveLinks(allocator, io, live_links);
    }
    if (runtime_info == null and live_links.len == 0) return error.MissingRuntime;

    // 3. Create .moonstone/env structure
    project_root.deleteTree(io, env_path) catch |err| {
        if (err != error.FileNotFound) {
            return err;
        }
    };
    project_root.createDirPath(io, env_path) catch |err| {
        return err;
    };
    var env_dir = project_root.openDir(io, env_path, .{ .iterate = true }) catch |err| {
        return err;
    };
    defer env_dir.close(io);

    env_dir.createDirPath(io, "bin") catch |err| {
        return err;
    };
    var bin_dir = env_dir.openDir(io, "bin", .{}) catch |err| {
        return err;
    };
    defer bin_dir.close(io);
    env_dir.createDirPath(io, "libexec") catch |err| {
        return err;
    };
    var libexec_dir = env_dir.openDir(io, "libexec", .{}) catch |err| {
        return err;
    };
    defer libexec_dir.close(io);

    const abi = if (runtime_info) |ri| ri.abi else "lua54";
    var lua_ver_dot: []const u8 = undefined;
    if (std.mem.startsWith(u8, abi, "lua") and abi.len >= 5) {
        if (abi.len == 5) {
            lua_ver_dot = try std.fmt.allocPrint(allocator, "{c}.{c}", .{ abi[3], abi[4] });
        } else if (std.mem.indexOfScalar(u8, abi, '-')) |pos| {
            lua_ver_dot = try allocator.dupe(u8, abi[pos + 1 ..]);
        } else {
            lua_ver_dot = try allocator.dupe(u8, abi[3..]);
        }
    } else lua_ver_dot = try allocator.dupe(u8, abi);
    defer allocator.free(lua_ver_dot);

    // Create lua share dir if we have live links or runtime
    if (live_links.len > 0 or runtime_info != null) {
        const share_lua_path = try std.fs.path.join(allocator, &.{ "share/lua", lua_ver_dot });
        defer allocator.free(share_lua_path);
        try env_dir.createDirPath(io, share_lua_path);
    }

    // 4. Link public binaries from store artifacts
    var bit = public_bin_map.iterator();
    while (bit.next()) |entry| {
        const name = entry.key_ptr.*;
        const provision_path = entry.value_ptr.path;
        var fallback_path: ?[]const u8 = null;
        defer if (fallback_path) |path| allocator.free(path);

        const target_path = blk: {
            std.Io.Dir.cwd().access(io, provision_path, .{}) catch |err| {
                if (err != error.FileNotFound) return err;
                if (std.mem.eql(u8, name, "luac")) continue;
                if (!std.mem.eql(u8, name, "lua")) return err;
                const parent = std.fs.path.dirname(provision_path) orelse return err;
                const luajit_path = try std.fs.path.join(allocator, &.{ parent, "luajit" });
                fallback_path = luajit_path;
                std.Io.Dir.cwd().access(io, luajit_path, .{}) catch |fallback_err| {
                    return fallback_err;
                };
                break :blk luajit_path;
            };
            break :blk provision_path;
        };

        var projected_name: ?[]const u8 = null;
        defer if (projected_name) |value| allocator.free(value);
        if (windowsExecutableProjectionExtension(name, target_path, comptime builtin.os.tag == .windows)) |extension| {
            projected_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, extension });
        }
        try projectExecutable(io, bin_dir, target_path, projected_name orelse name, comptime builtin.os.tag == .windows);

        // Interpreter binaries (lua, luajit, luac) stay plain projections:
        // they are the environment, not a tool that needs one.
        const is_runtime_artifact = blk: {
            var runtime_provision = try index.get_provision_runtime(entry.value_ptr.artifact_hash) orelse break :blk false;
            runtime_provision.deinit(allocator);
            break :blk true;
        };
        const public_launcher: ?ScopeLauncher = if (is_runtime_artifact) null else .{ .bin_dir = bin_dir, .name = projected_name orelse name, .lua_ver_dot = lua_ver_dot };

        // If this public binary comes from a package with an isolated runtime
        // that differs from the project runtime, create a bin-runtime scope so
        // `moon exec` can prepend the correct runtime bin directory.
        const scoped_runtime_bin_path = try resolveScopedRuntimeBinPath(allocator, io, index, entry.value_ptr.artifact_hash);
        defer if (scoped_runtime_bin_path) |p| allocator.free(p);
        const needs_isolated_scope = if (scoped_runtime_bin_path) |srp| blk: {
            if (project_runtime_bin_path) |prp| {
                break :blk !std.mem.eql(u8, prp, srp);
            }
            break :blk true;
        } else false;
        if (needs_isolated_scope) {
            try writeRuntimeScope(allocator, io, env_dir, index, "bin-runtime", name, target_path, entry.value_ptr.artifact_hash, true, scoped_runtime_bin_path, all_projected_artifacts, live_links, public_launcher);
        } else {
            // Runtimes match, so no *isolation* is needed -- but this
            // package's OWN transitive `role=runtime` dependencies still
            // need to be reachable. The project's own `share/lua/` only
            // ever contains the PROJECT's own declared dependencies, never
            // a bin/tool dependency's, so a library needed only
            // transitively by this binary (and not otherwise used by the
            // consuming project) would otherwise be invisible to it. Write
            // that closure to a separate "bin-deps" scope, distinct from
            // "bin-runtime": `--bin-runtime-names`/tool_role_flat_bin.sh's
            // own contract is specifically that a same-runtime tool gets
            // NO bin-runtime scope (it's flat-PATH-discoverable and not
            // "isolated"), so reusing that directory here would wrongly
            // start reporting it as isolated too.
            try writeRuntimeScope(allocator, io, env_dir, index, "bin-deps", name, target_path, entry.value_ptr.artifact_hash, true, null, all_projected_artifacts, live_links, public_launcher);
        }
    }

    // 4a. Link tool binaries flat into bin_dir, same as public binaries, and
    // only isolate them into a bin-runtime scope when their own runtime
    // actually differs from the project's declared interpreter. A role=tool
    // dependency is still a real executable dependency — it should be
    // flat-PATH-discoverable (`which <name>` works, `moon exec <name>` works
    // without needing the isolated-scope special case) whenever its runtime
    // matches the project's own. It still always gets a "bin-deps" scope for
    // its own transitive `role=runtime` closure regardless (see the comment
    // on the public-binary loop above).
    var tit = tool_bin_map.iterator();
    while (tit.next()) |entry| {
        const name = entry.key_ptr.*;
        const provision_path = entry.value_ptr.path;

        var projected_name: ?[]const u8 = null;
        defer if (projected_name) |value| allocator.free(value);
        if (windowsExecutableProjectionExtension(name, provision_path, comptime builtin.os.tag == .windows)) |extension| {
            projected_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, extension });
        }
        try projectExecutable(io, bin_dir, provision_path, projected_name orelse name, comptime builtin.os.tag == .windows);
        const tool_launcher: ScopeLauncher = .{ .bin_dir = bin_dir, .name = projected_name orelse name, .lua_ver_dot = lua_ver_dot };

        // If this tool binary comes from a package with an isolated runtime
        // that differs from the project runtime, create a bin-runtime scope so
        // `moon exec` can prepend the correct runtime bin directory.
        const scoped_runtime_bin_path = try resolveScopedRuntimeBinPath(allocator, io, index, entry.value_ptr.artifact_hash);
        defer if (scoped_runtime_bin_path) |p| allocator.free(p);
        const needs_isolated_scope = if (scoped_runtime_bin_path) |srp| blk: {
            if (project_runtime_bin_path) |prp| {
                break :blk !std.mem.eql(u8, prp, srp);
            }
            break :blk true;
        } else false;
        if (needs_isolated_scope) {
            try writeRuntimeScope(allocator, io, env_dir, index, "bin-runtime", name, provision_path, entry.value_ptr.artifact_hash, true, scoped_runtime_bin_path, all_projected_artifacts, live_links, tool_launcher);
        } else {
            try writeRuntimeScope(allocator, io, env_dir, index, "bin-deps", name, provision_path, entry.value_ptr.artifact_hash, true, null, all_projected_artifacts, live_links, tool_launcher);
        }
    }

    // 4a-bis. Create helper scope directories
    var hit = helper_bin_map.iterator();
    while (hit.next()) |entry| {
        const bin_name = entry.key_ptr.*;
        const bin_info = entry.value_ptr.*;
        try writeRuntimeScope(allocator, io, env_dir, index, "bin-helper", bin_name, bin_info.path, bin_info.artifact_hash, true, null, all_projected_artifacts, live_links, null);
    }

    // 4b. Link C modules from store artifacts
    var cit = cmod_map.iterator();
    while (cit.next()) |entry| {
        const mod_name = entry.key_ptr.*;
        const target_path = entry.value_ptr.path;

        const search_str = try std.fmt.allocPrint(allocator, "lib/lua/{s}/", .{lua_ver_dot});
        defer allocator.free(search_str);

        // Old Windows artifacts can contain PE modules with a .so spelling.
        // Keep the immutable source untouched and project the loadable .dll name.
        const preserve_layout = builtin.os.tag != .windows and std.mem.indexOf(u8, target_path, search_str) != null;
        const final_dest_rel = if (preserve_layout) blk: {
            const pos = std.mem.indexOf(u8, target_path, search_str).?;
            break :blk target_path[pos..];
        } else blk: {
            const cmodule_extension = luaCmoduleExtension();
            const clean_name = luaCmoduleLogicalName(mod_name);
            const slash_name = try std.mem.replaceOwned(u8, allocator, clean_name, ".", "/");
            defer allocator.free(slash_name);
            break :blk try std.fmt.allocPrint(allocator, "lib/lua/{s}/{s}{s}", .{ lua_ver_dot, slash_name, cmodule_extension });
        };
        const is_owned = !preserve_layout;
        defer if (is_owned) allocator.free(final_dest_rel);

        const dest_dir_rel = std.fs.path.dirname(final_dest_rel).?;
        const dest_name = std.fs.path.basename(final_dest_rel);
        env_dir.createDirPath(io, dest_dir_rel) catch |err| {
            return err;
        };
        var dest_dir = env_dir.openDir(io, dest_dir_rel, .{}) catch |err| {
            return err;
        };
        defer dest_dir.close(io);

        try projectFile(io, dest_dir, target_path, dest_name);
    }

    // 4c. Type stubs for editors: share/types/<package>/<dir>. Never on
    // LUA_PATH, so a `---@meta` stub cannot shadow the module it describes.
    for (types_links.items) |link| {
        const parent = std.fs.path.dirname(link.rel).?;
        const parent_rel = try std.fmt.allocPrint(allocator, "share/types/{s}", .{parent});
        defer allocator.free(parent_rel);
        try env_dir.createDirPath(io, parent_rel);
        var parent_dir = try env_dir.openDir(io, parent_rel, .{});
        defer parent_dir.close(io);
        const leaf = std.fs.path.basename(link.rel);
        parent_dir.deleteFile(io, leaf) catch {};
        parent_dir.symLink(io, link.source, leaf, .{ .is_directory = true }) catch |err| {
            // Without symlink privilege on Windows the stubs are simply not
            // projected; they are editor metadata, never runtime input.
            if (!isWindowsProjectionSymlinkFallback(err)) return err;
        };
    }

    // 4b-bis. Link runtime native libraries for the host dynamic loader.
    if (native_lib_map.count() > 0) {
        try env_dir.createDirPath(io, "lib/native");
        var native_lib_dir = try env_dir.openDir(io, "lib/native", .{});
        defer native_lib_dir.close(io);
        var native_iterator = native_lib_map.iterator();
        while (native_iterator.next()) |entry| {
            const destination_name = entry.key_ptr.*;
            if (std.fs.path.dirname(destination_name)) |parent| try native_lib_dir.createDirPath(io, parent);
            if (std.fs.path.dirname(destination_name)) |parent| {
                var destination_dir = try native_lib_dir.openDir(io, parent, .{});
                defer destination_dir.close(io);
                try projectFile(io, destination_dir, entry.value_ptr.path, std.fs.path.basename(destination_name));
            } else {
                try projectFile(io, native_lib_dir, entry.value_ptr.path, destination_name);
            }
        }
    }

    // 4c. Link Lua modules from store artifacts
    var lit = lua_map.iterator();
    while (lit.next()) |entry| {
        const mod_name = entry.key_ptr.*;
        const target_path = entry.value_ptr.path;

        const is_dir = blk: {
            const target_dir_path = std.fs.path.dirname(target_path).?;
            var target_dir = std.Io.Dir.openDirAbsolute(io, target_dir_path, .{}) catch |err| {
                if (err == error.FileNotFound) break :blk null;
                return err;
            };
            defer target_dir.close(io);
            const stat = target_dir.statFile(io, std.fs.path.basename(target_path), .{}) catch |err| {
                if (err == error.FileNotFound) break :blk null;
                return err;
            };
            break :blk stat.kind == .directory;
        };

        if (is_dir == null) continue;

        const search_str = try std.fmt.allocPrint(allocator, "share/lua/{s}/", .{lua_ver_dot});
        defer allocator.free(search_str);

        const final_dest_rel = if (std.mem.indexOf(u8, target_path, search_str) != null) blk: {
            const pos = std.mem.indexOf(u8, target_path, search_str).?;
            break :blk target_path[pos..];
        } else blk: {
            if (std.mem.indexOfScalar(u8, mod_name, '/') != null) {
                break :blk try std.fmt.allocPrint(allocator, "share/lua/{s}/{s}", .{ lua_ver_dot, mod_name });
            } else {
                const ext = if (std.mem.endsWith(u8, mod_name, ".lua")) @as(usize, 4) else @as(usize, 0);
                const clean_name = mod_name[0 .. mod_name.len - ext];
                const slash_name = try std.mem.replaceOwned(u8, allocator, clean_name, ".", "/");
                defer allocator.free(slash_name);
                if (is_dir.?) {
                    break :blk try std.fmt.allocPrint(allocator, "share/lua/{s}/{s}", .{ lua_ver_dot, slash_name });
                } else {
                    break :blk try std.fmt.allocPrint(allocator, "share/lua/{s}/{s}.lua", .{ lua_ver_dot, slash_name });
                }
            }
        };
        const is_owned = std.mem.indexOf(u8, target_path, search_str) == null;
        defer if (is_owned) allocator.free(final_dest_rel);

        const dest_dir_rel = std.fs.path.dirname(final_dest_rel).?;
        const dest_name = std.fs.path.basename(final_dest_rel);
        env_dir.createDirPath(io, dest_dir_rel) catch |err| {
            return err;
        };
        var dest_dir = env_dir.openDir(io, dest_dir_rel, .{}) catch |err| {
            return err;
        };
        defer dest_dir.close(io);

        try projectFile(io, dest_dir, target_path, dest_name);
    }

    // 5. Link live dependencies
    for (live_links) |ll| {
        const policy = ll.role.getProjectionPolicy();
        var live_dependency_paths: ModulePaths = if (policy.expose_tool_scope or policy.expose_helper_scope)
            try liveLinkDependencyModulePaths(allocator, io, index, all_projected_artifacts, live_links, ll.source_path)
        else
            .{};
        defer live_dependency_paths.deinit(allocator);
        if (ll.pkg_kind == .bin) {
            // A bin package's Lua modules are part of what it provides, as in
            // its registry artifact: project them for roles that link modules
            // into the project (a `runtime` path dependency on a CLI package
            // that is also a library, such as Clingy). A tool's modules go to
            // share/lua-tools only (language server, never LUA_PATH).
            if (!policy.metadata_only) {
                if (moduleTreeForPolicy(policy)) |module_tree| {
                    try projectLiveSourceModules(allocator, io, env_dir, ll.source_path, module_tree, lua_ver_dot);
                }
            }

            // For binary packages, link binaries from source project's bin/ or specified path
            const src_bin_path = try std.fs.path.join(allocator, &.{ ll.source_path, "bin" });
            defer allocator.free(src_bin_path);

            var src_bin_dir = std.Io.Dir.openDirAbsolute(io, src_bin_path, .{ .iterate = true }) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            defer src_bin_dir.close(io);

            var it = src_bin_dir.iterate();
            while (try it.next(io)) |sub_entry| {
                if (sub_entry.kind != .file) continue;
                const src_file = try std.fs.path.join(allocator, &.{ src_bin_path, sub_entry.name });
                defer allocator.free(src_file);
                try projectFile(io, bin_dir, src_file, sub_entry.name);
                if (policy.expose_tool_scope) {
                    try writeLiveLinkScope(allocator, io, env_dir, index, "bin-runtime", sub_entry.name, ll.source_path, lua_ver_dot, project_runtime_bin_path, .{
                        .entry = .{ .bin_dir = bin_dir, .name = sub_entry.name, .lua_ver_dot = lua_ver_dot },
                        .target_path = src_file,
                    }, live_dependency_paths);
                } else if (policy.expose_helper_scope) {
                    try writeLiveLinkScope(allocator, io, env_dir, index, "bin-helper", sub_entry.name, ll.source_path, lua_ver_dot, project_runtime_bin_path, null, live_dependency_paths);
                }
            }
        } else if (ll.pkg_kind == .lib or ll.pkg_kind == .script) {
            if (ll.pkg_kind == .script and (ll.role == .dev or ll.role == .tool or ll.role == .helper)) {
                const bin_name = packageLocalName(ll.pkg_name);
                if (try liveLinkScriptCommand(allocator, io, ll.source_path)) |script_command| {
                    defer allocator.free(script_command);
                    const shim_runtime = try liveLinkRuntimeBinPath(allocator, io, index, ll.source_path, project_runtime_bin_path);
                    defer if (shim_runtime) |path| allocator.free(path);
                    try writeLiveLinkScriptShim(allocator, io, bin_dir, bin_name, ll.source_path, script_command, shim_runtime, live_dependency_paths);
                    if (policy.expose_tool_scope) {
                        try writeLiveLinkScope(allocator, io, env_dir, index, "bin-runtime", bin_name, ll.source_path, lua_ver_dot, project_runtime_bin_path, null, live_dependency_paths);
                    } else if (policy.expose_helper_scope) {
                        try writeLiveLinkScope(allocator, io, env_dir, index, "bin-helper", bin_name, ll.source_path, lua_ver_dot, project_runtime_bin_path, null, live_dependency_paths);
                    }
                }
            }

            // A tool's modules reach it through its shim and bin-runtime scope;
            // for the project they go to share/lua-tools (language server only).
            const module_tree = moduleTreeForPolicy(policy) orelse continue;

            // For library packages, link lua modules from source project's src/
            const local_name = packageLocalName(ll.pkg_name);
            const module_name_hyphen = try allocator.dupe(u8, local_name);
            defer allocator.free(module_name_hyphen);
            const module_name_underscore = try allocator.dupe(u8, local_name);
            defer allocator.free(module_name_underscore);
            for (module_name_underscore) |*c| {
                if (c.* == '-') c.* = '_';
            }

            const names = [_][]const u8{ module_name_hyphen, module_name_underscore };
            const names_slice = if (std.mem.eql(u8, module_name_hyphen, module_name_underscore)) names[0..1] else names[0..2];

            for (names_slice) |name| {
                const module_dir_name = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ module_tree, lua_ver_dot, name });
                defer allocator.free(module_dir_name);

                const module_lua_name = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}.lua", .{ module_tree, lua_ver_dot, name });
                defer allocator.free(module_lua_name);

                const module_subdir_path = try std.fs.path.join(allocator, &.{ ll.source_path, "src", name });
                defer allocator.free(module_subdir_path);

                const module_single_path = try std.fmt.allocPrint(allocator, "{s}/src/{s}.lua", .{ ll.source_path, name });
                defer allocator.free(module_single_path);

                // 1. Preferred layout: <source>/src/<module>/...  (directory of files)
                if (std.Io.Dir.cwd().access(io, module_subdir_path, .{})) |_| {
                    env_dir.createDirPath(io, module_dir_name) catch |err| {
                        return err;
                    };
                    var ddir = env_dir.openDir(io, module_dir_name, .{}) catch |err| {
                        return err;
                    };
                    defer ddir.close(io);
                    try projectTree(allocator, io, ddir, module_subdir_path);
                } else |err| {
                    if (err != error.FileNotFound) return err;
                }

                // 2. Single-file layout: <source>/src/<module>.lua  (e.g. "moon init --template lib" output)
                // Link the entry point even when a subdirectory also exists (e.g. ballad.lua + ballad/)
                if (std.Io.Dir.cwd().access(io, module_single_path, .{})) |_| {
                    const share_lua_dir = std.fs.path.dirname(module_lua_name) orelse module_tree;
                    env_dir.createDirPath(io, share_lua_dir) catch |create_err| {
                        return create_err;
                    };
                    try projectFile(io, env_dir, module_single_path, module_lua_name);
                } else |err| {
                    if (err != error.FileNotFound) return err;
                }
            }

            try projectLiveSourceModules(allocator, io, env_dir, ll.source_path, module_tree, lua_ver_dot);
        }
    }

    // 5b. Collect non-metadata live dependencies for libexec/ (mounted with
    // the store packages below, so name conflicts are resolved across both).
    var libexec_mounts = std.ArrayList(LibexecMount).empty;
    defer {
        for (libexec_mounts.items) |mount| {
            allocator.free(mount.alias);
            allocator.free(mount.source);
        }
        libexec_mounts.deinit(allocator);
    }
    var libexec_conflicts = std.ArrayList(LibexecAliasConflict).empty;
    defer {
        for (libexec_conflicts.items) |conflict| conflict.deinit(allocator);
        libexec_conflicts.deinit(allocator);
    }
    for (live_links) |ll| {
        const ll_policy = ll.role.getProjectionPolicy();
        if (ll_policy.metadata_only) continue;
        try libexec_mounts.append(allocator, .{
            .name = ll.pkg_name,
            .alias = try allocator.dupe(u8, packageLocalName(ll.pkg_name)),
            .source = try allocator.dupe(u8, ll.source_path),
        });
    }

    // 6. Fallback linking for artifacts without successful module metadata linking
    for (projected_artifacts) |pa| {
        const hash = pa.artifact_hash;
        const policy = pa.role.getProjectionPolicy();

        if (policy.metadata_only) continue;
        // Modules of roles linked to the root go to share/lua (LUA_PATH).
        // A tool's modules reach the tool through its bin-deps/bin-runtime
        // scope; they are projected to share/lua-tools only, a tree that is
        // on no search path and exists for the language server (.luarc.json),
        // so project code and hosts that read share/lua never see them.
        const module_tree = moduleTreeForPolicy(policy) orelse continue;

        const art_path = try index.get_artifact_path(hash) orelse continue;
        defer allocator.free(art_path);
        const tree_root = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot });
        defer allocator.free(tree_root);
        try env_dir.createDirPath(io, tree_root);

        const share_lua_files_path = try std.fs.path.join(allocator, &.{ art_path, "files", "share", "lua", lua_ver_dot });
        defer allocator.free(share_lua_files_path);
        if (std.Io.Dir.openDirAbsolute(io, share_lua_files_path, .{ .iterate = true })) |share_lua_dir| {
            defer share_lua_dir.close(io);
            var it = share_lua_dir.iterate();
            while (try it.next(io)) |sub_entry| {
                const mod_dest = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, sub_entry.name });
                defer allocator.free(mod_dest);
                const full_dest = try std.fs.path.join(allocator, &.{ env_path, mod_dest });
                defer allocator.free(full_dest);

                if (std.Io.Dir.cwd().access(io, full_dest, .{})) |_| {
                    continue;
                } else |_| {
                    const mod_src = try std.fs.path.join(allocator, &.{ share_lua_files_path, sub_entry.name });
                    defer allocator.free(mod_src);
                    if (sub_entry.kind == .directory) {
                        try env_dir.createDirPath(io, mod_dest);
                        var ddir = try env_dir.openDir(io, mod_dest, .{});
                        defer ddir.close(io);
                        try projectTree(allocator, io, ddir, mod_src);
                    } else if (sub_entry.kind == .file) {
                        try projectFile(io, env_dir, mod_src, mod_dest);
                    }
                }
            }
            continue;
        } else |err| {
            if (err != error.FileNotFound) return err;
        }

        // Try files/lua/ first
        const lua_files_path = try std.fs.path.join(allocator, &.{ art_path, "files", "lua" });
        defer allocator.free(lua_files_path);

        var lua_dir: ?std.Io.Dir = null;
        if (std.Io.Dir.openDirAbsolute(io, lua_files_path, .{ .iterate = true })) |dir| {
            lua_dir = dir;
        } else |err| {
            if (err != error.FileNotFound) return err;
        }

        if (lua_dir) |d| {
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |sub_entry| {
                const mod_dest = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, sub_entry.name });
                defer allocator.free(mod_dest);
                const full_dest = try std.fs.path.join(allocator, &.{ env_path, mod_dest });
                defer allocator.free(full_dest);

                if (std.Io.Dir.cwd().access(io, full_dest, .{})) |_| {
                    continue; // Already linked
                } else |_| {
                    const mod_src = try std.fs.path.join(allocator, &.{ lua_files_path, sub_entry.name });
                    defer allocator.free(mod_src);
                    if (sub_entry.kind == .directory) {
                        try env_dir.createDirPath(io, mod_dest);
                        var ddir = try env_dir.openDir(io, mod_dest, .{});
                        defer ddir.close(io);
                        try projectTree(allocator, io, ddir, mod_src);
                    } else if (sub_entry.kind == .file and std.mem.endsWith(u8, sub_entry.name, ".lua")) {
                        try projectFile(io, env_dir, mod_src, mod_dest);
                    }
                }
            }
            continue;
        }

        // Fallback 1: files/src/
        const src_files_path = try std.fs.path.join(allocator, &.{ art_path, "files", "src" });
        defer allocator.free(src_files_path);
        if (std.Io.Dir.openDirAbsolute(io, src_files_path, .{ .iterate = true })) |src_dir| {
            defer src_dir.close(io);
            var it = src_dir.iterate();
            while (try it.next(io)) |sub_entry| {
                if (sub_entry.kind != .directory) continue;
                const mod_src = try std.fs.path.join(allocator, &.{ src_files_path, sub_entry.name });
                defer allocator.free(mod_src);
                const mod_dest = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, sub_entry.name });
                defer allocator.free(mod_dest);

                const full_dest = try std.fs.path.join(allocator, &.{ env_path, mod_dest });
                defer allocator.free(full_dest);

                if (std.Io.Dir.cwd().access(io, full_dest, .{})) |_| {
                    continue; // Already linked
                } else |_| {
                    try env_dir.createDirPath(io, mod_dest);
                    var ddir = try env_dir.openDir(io, mod_dest, .{});
                    defer ddir.close(io);
                    try projectTree(allocator, io, ddir, mod_src);
                }
            }
        } else |err| {
            if (err != error.FileNotFound) return err;
        }

        // A `bin_lua` tool's entry script (e.g. libexec/valua/src/main.lua)
        // sits beside its library; it is not a module, so the libexec
        // fallbacks below skip it rather than project a top-level `main`.
        const provs = try index.get_provisions(hash);
        defer deinitProvisions(allocator, provs);

        // Fallback 2: files/libexec/<local_name>/src/
        const local_name = packageLocalName(pa.name);
        const libexec_src_path = try std.fs.path.join(allocator, &.{ art_path, "files", "libexec", local_name, "src" });
        defer allocator.free(libexec_src_path);
        if (std.Io.Dir.openDirAbsolute(io, libexec_src_path, .{ .iterate = true })) |libexec_src_dir| {
            defer libexec_src_dir.close(io);
            var libexec_it = libexec_src_dir.iterate();
            while (try libexec_it.next(io)) |sub_entry| {
                const mod_src = try std.fs.path.join(allocator, &.{ libexec_src_path, sub_entry.name });
                defer allocator.free(mod_src);
                const mod_dest = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, sub_entry.name });
                defer allocator.free(mod_dest);

                const full_dest = try std.fs.path.join(allocator, &.{ env_path, mod_dest });
                defer allocator.free(full_dest);

                if (std.Io.Dir.cwd().access(io, full_dest, .{})) |_| {
                    continue;
                } else |_| {
                    if (sub_entry.kind == .directory) {
                        try env_dir.createDirPath(io, mod_dest);
                        var ddir = try env_dir.openDir(io, mod_dest, .{});
                        defer ddir.close(io);
                        try projectTree(allocator, io, ddir, mod_src);
                    } else if (sub_entry.kind == .file and std.mem.endsWith(u8, sub_entry.name, ".lua")) {
                        if (try isBinLuaEntry(allocator, provs.bin_luas, local_name, "src", sub_entry.name)) continue;
                        try projectFile(io, env_dir, mod_src, mod_dest);
                    }
                }
            }
            continue;
        } else |err| {
            if (err != error.FileNotFound) return err;
        }

        // Fallback 3: files/libexec/<local_name>/lua/
        const libexec_lua_path = try std.fs.path.join(allocator, &.{ art_path, "files", "libexec", local_name, "lua" });
        defer allocator.free(libexec_lua_path);
        if (std.Io.Dir.openDirAbsolute(io, libexec_lua_path, .{ .iterate = true })) |libexec_lua_dir| {
            defer libexec_lua_dir.close(io);
            var libexec_it = libexec_lua_dir.iterate();
            while (try libexec_it.next(io)) |sub_entry| {
                const mod_src = try std.fs.path.join(allocator, &.{ libexec_lua_path, sub_entry.name });
                defer allocator.free(mod_src);
                const mod_dest = try std.fs.path.join(allocator, &.{ module_tree, lua_ver_dot, sub_entry.name });
                defer allocator.free(mod_dest);

                const full_dest = try std.fs.path.join(allocator, &.{ env_path, mod_dest });
                defer allocator.free(full_dest);

                if (std.Io.Dir.cwd().access(io, full_dest, .{})) |_| {
                    continue;
                } else |_| {
                    if (sub_entry.kind == .directory) {
                        try env_dir.createDirPath(io, mod_dest);
                        var ddir = try env_dir.openDir(io, mod_dest, .{});
                        defer ddir.close(io);
                        try projectTree(allocator, io, ddir, mod_src);
                    } else if (sub_entry.kind == .file and std.mem.endsWith(u8, sub_entry.name, ".lua")) {
                        if (try isBinLuaEntry(allocator, provs.bin_luas, local_name, "lua", sub_entry.name)) continue;
                        try projectFile(io, env_dir, mod_src, mod_dest);
                    }
                }
            }
        } else |err| {
            if (err != error.FileNotFound) return err;
        }
    }

    // 6a. Every module is projected: pick one file per flavor-variant group,
    // then add the generated `moonstone` modules beside them.
    const runtime_identity: moonstone_modules.Runtime = if (runtime_info) |ri|
        .{ .name = ri.name, .version = ri.version, .abi = ri.abi }
    else
        .{ .name = project_runtime_name, .version = "unknown", .abi = abi };
    const flavor = flavor_mod.fromRuntime(runtime_identity.name, runtime_identity.abi);
    if (live_links.len > 0 or runtime_info != null) {
        const share_lua_path = try std.fs.path.join(allocator, &.{ "share/lua", lua_ver_dot });
        defer allocator.free(share_lua_path);
        var share_dir = try env_dir.openDir(io, share_lua_path, .{ .iterate = true });
        defer share_dir.close(io);
        try resolveModuleVariants(allocator, io, share_dir, "", flavor);

        var dependencies = std.ArrayList(moonstone_modules.Dependency).empty;
        defer dependencies.deinit(allocator);
        for (projected_artifacts) |pa| {
            try appendUniqueDependency(allocator, &dependencies, .{ .name = pa.name, .version = pa.version, .role = pa.role.toString() });
        }
        for (live_links) |ll| {
            try appendUniqueDependency(allocator, &dependencies, .{ .name = ll.pkg_name, .version = ll.pkg_version, .role = ll.role.toString() });
        }
        try moonstone_modules.write(allocator, io, share_dir, flavor, runtime_identity, project, dependencies.items);
    }

    // 6b. Mount non-metadata store packages into libexec/ for stable references.
    for (projected_artifacts) |pa2| {
        const pa_policy = pa2.role.getProjectionPolicy();
        if (pa_policy.metadata_only) continue;
        const payload_path = try index.getArtifactPayloadPath(pa2.artifact_hash) orelse continue;
        defer allocator.free(payload_path);
        const pa_local = packageLocalName(pa2.name);
        const libexec_source = try storePackageLibexecRoot(allocator, io, payload_path, pa_local);
        defer allocator.free(libexec_source);
        // storePackageLibexecRoot may have resolved to a libexec child named
        // differently than pa_local (see its own doc comment -- a package's
        // build can publish its self-contained runtime under any name it
        // likes). The mounted symlink's OWN name must match that real name,
        // not pa_local, since every one of that package's own launcher
        // scripts hardcodes `$ROOT/libexec/<that real name>` at build time.
        // Only the "no libexec dir at all" fallback (source == payload_path
        // itself) still wants pa_local -- there is no real name to recover
        // there, and this preserves this project's own existing dependency
        // alias as the mount point in that case, same as before this
        // distinction existed.
        const libexec_link_name = if (std.mem.eql(u8, libexec_source, payload_path))
            pa_local
        else
            std.fs.path.basename(libexec_source);
        try libexec_mounts.append(allocator, .{
            .name = pa2.name,
            // Both slices point into libexec_source, freed at the end of this
            // iteration: the mount list owns its own copies.
            .alias = try allocator.dupe(u8, libexec_link_name),
            .source = try allocator.dupe(u8, libexec_source),
        });
    }
    // Namespaced mounts first; leaf aliases only where they are unambiguous.
    try mountLibexec(allocator, io, libexec_dir, libexec_mounts.items, &libexec_conflicts);

    // 7. Generate env.toml
    const env_toml_file = try env_dir.createFile(io, "env.toml", .{});
    defer env_toml_file.close(io);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try aw.writer.print("[runtime]\n", .{});
    if (runtime_info) |rt| {
        try aw.writer.print("name = \"{s}\"\n", .{rt.name});
        try aw.writer.print("version = \"{s}\"\n", .{rt.version});
        try aw.writer.print("abi = \"{s}\"\n", .{rt.abi});
    } else {
        try aw.writer.print("name = \"unknown\"\n", .{});
        try aw.writer.print("version = \"unknown\"\n", .{});
        try aw.writer.print("abi = \"unknown\"\n", .{});
    }

    // The flavor this environment was linked for; `run_env` exports `id` as
    // MOONSTONE_TARGET and `moonstone.target` carries the same values.
    {
        const flavor_id = try flavor.id(allocator);
        defer allocator.free(flavor_id);
        try aw.writer.print("\n[target]\nid = ", .{});
        try writeTomlString(&aw.writer, flavor_id);
        try aw.writer.print("\nfamily = ", .{});
        try writeTomlString(&aw.writer, flavor.family.asString());
        try aw.writer.print("\nlevel = {d}\nos = ", .{flavor.level});
        try writeTomlString(&aw.writer, flavor.os);
        try aw.writer.print("\narch = ", .{});
        try writeTomlString(&aw.writer, flavor.arch);
        try aw.writer.print("\n", .{});
    }

    // Real package roots, exported by `run_env` so a projected package can
    // find its own non-Lua assets without resolving symlinks itself.
    for (package_roots.items) |entry| {
        // An ambiguous root was recorded with no value; it is not exported.
        if (entry.root.len == 0) continue;
        try aw.writer.print("\n[[package]]\nname = ", .{});
        try writeTomlString(&aw.writer, entry.name);
        try aw.writer.print("\nroot = ", .{});
        try writeTomlString(&aw.writer, entry.root);
        try aw.writer.print("\nprojection = ", .{});
        try writeTomlString(&aw.writer, entry.projection.asString());
        try aw.writer.print("\nenv = ", .{});
        try writeTomlString(&aw.writer, entry.key);
        try aw.writer.print("\n", .{});
    }

    // A compatibility alias two packages claim is not created; record it so
    // tooling can explain the missing `libexec/<alias>`.
    for (libexec_conflicts.items) |conflict| {
        try aw.writer.print("\n[[libexec_alias_conflict]]\nalias = ", .{});
        try writeTomlString(&aw.writer, conflict.alias);
        try aw.writer.print("\npackages = [", .{});
        for (conflict.packages, 0..) |name, position| {
            if (position > 0) try aw.writer.print(", ", .{});
            try writeTomlString(&aw.writer, name);
        }
        try aw.writer.print("]\n", .{});
    }

    try aw.writer.flush();
    try env_toml_file.writeStreamingAll(io, aw.writer.buffer[0..aw.writer.end]);

    // 7b. Generate dependencies.toml
    const deps_toml_file = try env_dir.createFile(io, "dependencies.toml", .{});
    defer deps_toml_file.close(io);

    var deps_aw = std.Io.Writer.Allocating.init(allocator);
    defer deps_aw.deinit();
    for (projected_artifacts) |pa| {
        try deps_aw.writer.print("[[dependencies]]\n", .{});
        try deps_aw.writer.print("name = ", .{});
        try writeTomlString(&deps_aw.writer, pa.name);
        try deps_aw.writer.print("\nversion = ", .{});
        try writeTomlString(&deps_aw.writer, pa.version);
        try deps_aw.writer.print("\nrole = ", .{});
        try writeTomlString(&deps_aw.writer, @tagName(pa.role));
        if (pa.constraint.len > 0) {
            try deps_aw.writer.print("\nconstraint = ", .{});
            try writeTomlString(&deps_aw.writer, pa.constraint);
        }
        if (pa.resolver) |r| {
            try deps_aw.writer.print("\nresolver = ", .{});
            try writeTomlString(&deps_aw.writer, r);
        }
        try deps_aw.writer.print("\nartifact_hash = ", .{});
        try writeTomlString(&deps_aw.writer, pa.artifact_hash);
        if (pa.lua_abi) |l_abi| {
            try deps_aw.writer.print("\nlua_abi = ", .{});
            try writeTomlString(&deps_aw.writer, l_abi);
        }
        if (pa.lua_api) |api| {
            try deps_aw.writer.print("\nlua_api = ", .{});
            try writeTomlString(&deps_aw.writer, api);
        }
        if (pa.target) |t| {
            try deps_aw.writer.print("\ntarget = ", .{});
            try writeTomlString(&deps_aw.writer, t);
        }
        if (pa.path) |p| {
            try deps_aw.writer.print("\npath = ", .{});
            try writeTomlString(&deps_aw.writer, p);
        }
        try deps_aw.writer.print("\n", .{});
    }
    for (live_links) |ll| {
        try deps_aw.writer.print("[[dependencies]]\n", .{});
        try deps_aw.writer.print("name = ", .{});
        try writeTomlString(&deps_aw.writer, ll.pkg_name);
        try deps_aw.writer.print("\nversion = ", .{});
        try writeTomlString(&deps_aw.writer, ll.pkg_version);
        try deps_aw.writer.print("\nrole = ", .{});
        try writeTomlString(&deps_aw.writer, @tagName(ll.role));
        try deps_aw.writer.print("\nresolver = ", .{});
        try writeTomlString(&deps_aw.writer, ll.mode);
        try deps_aw.writer.print("\nartifact_hash = ", .{});
        try writeTomlString(&deps_aw.writer, ll.mode);
        try deps_aw.writer.print("\npath = ", .{});
        try writeTomlString(&deps_aw.writer, ll.source_path);
        try deps_aw.writer.print("\n", .{});
    }
    try deps_aw.writer.flush();
    try deps_toml_file.writeStreamingAll(io, deps_aw.writer.buffer[0..deps_aw.writer.end]);

    if (std.mem.eql(u8, env_path, ".moonstone/env")) refreshLspConfig(allocator, io, project_root, lua_ver_dot);
}

pub fn refreshLspConfig(allocator: std.mem.Allocator, io: std.Io, project_root: std.Io.Dir, lua_ver_dot: []const u8) void {
    const content = project_root.readFileAlloc(io, ".luarc.json", allocator, std.Io.Limit.limited(1024 * 1024)) catch return;
    defer allocator.free(content);

    var updated = allocator.dupe(u8, content) catch return;
    defer allocator.free(updated);
    var changed = false;

    const legacy_path = ".moonstone/env/lua/";
    if (std.mem.indexOf(u8, updated, legacy_path) != null) {
        const migrated = std.mem.replaceOwned(u8, allocator, updated, legacy_path, ".moonstone/env/share/lua/") catch return;
        allocator.free(updated);
        updated = migrated;
        changed = true;
    }

    const libexec_ignore_entry = "\".moonstone/env/libexec\"";
    if (std.mem.indexOf(u8, updated, libexec_ignore_entry) == null) {
        const include_ignore_entry = "\".moonstone/env/include\",";
        if (std.mem.indexOf(u8, updated, include_ignore_entry) != null) {
            const with_libexec_ignored = std.mem.replaceOwned(
                u8,
                allocator,
                updated,
                include_ignore_entry,
                "\".moonstone/env/include\",\n      \".moonstone/env/libexec\",",
            ) catch return;
            allocator.free(updated);
            updated = with_libexec_ignored;
            changed = true;
        }
    }

    const managed_path_prefix = ".moonstone/env/share/lua/";
    const known_lua_versions = [_][]const u8{ "5.1", "5.2", "5.3", "5.4", "5.5" };
    for (known_lua_versions) |known_version| {
        if (std.mem.eql(u8, known_version, lua_ver_dot)) continue;

        const old_path = std.fmt.allocPrint(allocator, "{s}{s}", .{ managed_path_prefix, known_version }) catch return;
        defer allocator.free(old_path);
        if (std.mem.indexOf(u8, updated, old_path) == null) continue;

        const new_path = std.fmt.allocPrint(allocator, "{s}{s}", .{ managed_path_prefix, lua_ver_dot }) catch return;
        defer allocator.free(new_path);
        const migrated = std.mem.replaceOwned(u8, allocator, updated, old_path, new_path) catch return;
        allocator.free(updated);
        updated = migrated;
        changed = true;
    }

    if (changed) {
        const file = project_root.createFile(io, ".luarc.json", .{}) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, updated) catch return;
        return;
    }

    const file = project_root.openFile(io, ".luarc.json", .{ .mode = .read_write }) catch return;
    defer file.close(io);
    file.setTimestampsNow(io) catch {};
}

/// One package to expose under `.moonstone/env/libexec/`.
const LibexecMount = struct {
    /// Full package name, e.g. `moonstone/meteorite` or a namespace-less rock.
    name: []const u8,
    /// Compatibility name: the package's local name, or the name its build
    /// published its runtime under (see storePackageLibexecRoot). Owned by
    /// the collecting list.
    alias: []const u8,
    /// Directory to link (owned by the collecting list).
    source: []const u8,
};

const LibexecAliasConflict = struct {
    alias: []const u8,
    packages: []const []const u8,

    fn deinit(self: LibexecAliasConflict, allocator: std.mem.Allocator) void {
        allocator.free(self.alias);
        for (self.packages) |name| allocator.free(name);
        allocator.free(self.packages);
    }
};

fn packageNamespace(pkg_name: []const u8) ?[]const u8 {
    const pos = std.mem.lastIndexOfScalar(u8, pkg_name, '/') orelse return null;
    return pkg_name[0..pos];
}

/// Mount every package at a path no other package can claim:
///
///   libexec/<namespace>/<name>   namespaced packages (moonstone/meteorite)
///   libexec/<name>               namespace-less packages (LuaRocks)
///
/// Then add the historical `libexec/<alias>` path for namespaced packages as a
/// compatibility link, but only when exactly one package claims that alias and
/// it does not name a namespace directory. Before this, every package was
/// mounted at `libexec/<alias>` and the last one silently replaced any other
/// with the same alias (e.g. hydronium/meteorite vs moonstone/meteorite), so
/// which package a path reached depended on projection order. An ambiguous
/// alias is now absent (and recorded in env.toml), never wrong.
fn mountLibexec(
    allocator: std.mem.Allocator,
    io: std.Io,
    libexec_dir: std.Io.Dir,
    mounts: []const LibexecMount,
    conflicts: *std.ArrayList(LibexecAliasConflict),
) !void {
    // Namespace directories are reserved names at the top of libexec/.
    var namespaces = std.StringHashMap(void).init(allocator);
    defer namespaces.deinit();
    for (mounts) |mount| {
        if (packageNamespace(mount.name)) |namespace| try namespaces.put(namespace, {});
    }

    for (mounts) |mount| {
        if (packageNamespace(mount.name)) |namespace| {
            try libexec_dir.createDirPath(io, namespace);
            const mounted = try std.fs.path.join(allocator, &.{ namespace, packageLocalName(mount.name) });
            defer allocator.free(mounted);
            try linkPackageIntoLibexec(allocator, io, libexec_dir, mounted, mount.source);
        } else if (!namespaces.contains(mount.name)) {
            try linkPackageIntoLibexec(allocator, io, libexec_dir, mount.name, mount.source);
        }
    }

    // Top-level names in use: namespace-less packages plus aliases claimed.
    for (mounts) |mount| {
        if (packageNamespace(mount.name) == null) continue;
        var claimants = std.ArrayList([]const u8).empty;
        defer claimants.deinit(allocator);
        for (mounts) |other| {
            const other_top = if (packageNamespace(other.name) == null) other.name else other.alias;
            if (std.mem.eql(u8, other_top, mount.alias)) {
                var seen = false;
                for (claimants.items) |name| {
                    if (std.mem.eql(u8, name, other.name)) seen = true;
                }
                if (!seen) try claimants.append(allocator, other.name);
            }
        }
        if (claimants.items.len == 1 and !namespaces.contains(mount.alias)) {
            try linkPackageIntoLibexec(allocator, io, libexec_dir, mount.alias, mount.source);
            continue;
        }
        // Record each conflicting alias once.
        var recorded = false;
        for (conflicts.items) |conflict| {
            if (std.mem.eql(u8, conflict.alias, mount.alias)) recorded = true;
        }
        if (recorded) continue;
        const names = try allocator.alloc([]const u8, claimants.items.len);
        for (claimants.items, 0..) |name, index| names[index] = try allocator.dupe(u8, name);
        std.mem.sort([]const u8, names, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        try conflicts.append(allocator, .{ .alias = try allocator.dupe(u8, mount.alias), .packages = names });
    }
}

fn linkPackageIntoLibexec(
    allocator: std.mem.Allocator,
    io: std.Io,
    libexec_dir: std.Io.Dir,
    local_name: []const u8,
    src_path: []const u8,
) !void {
    try projectDirectory(allocator, io, libexec_dir, src_path, local_name);
}

/// Resolve the root mounted at `.moonstone/env/libexec/<package>`.
///
/// A Ballad executable artifact keeps its self-contained runtime beneath
/// `<payload>/libexec/<package>`.  Other package layouts expose their payload
/// directly.  Normalize that difference here rather than making callers infer
/// the CAS or archive layout themselves.
///
/// `<package>` here is usually `local_name` (the package name with any
/// `namespace/` prefix stripped -- see packageLocalName), but a package's own
/// build is free to publish its self-contained runtime under a DIFFERENT
/// name than that (Ballad's own `layout.exec`/`layout.libexec` take an
/// explicit `name`/`bin` option a package can set to anything, e.g.
/// hydronium/create ships as `libexec/hydronium-create`, not
/// `libexec/create`, deliberately choosing a more distinctive global command
/// name than its own bare package name would give it) -- so a `local_name`
/// miss falls back to whatever the ONE actual entry under `libexec/` is,
/// rather than silently mounting the whole payload root (which is missing
/// the `libexec/<real-name>` prefix every one of that package's own launcher
/// scripts unconditionally expects, e.g. `LIBEXEC="$ROOT/libexec/hydronium-
/// create"` -- baked into the artifact at build time, unaware of whatever
/// alias this project happens to depend on it under).
fn storePackageLibexecRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    payload_root: []const u8,
    local_name: []const u8,
) ![]const u8 {
    const layout_root = try std.fs.path.join(allocator, &.{ payload_root, "libexec", local_name });
    if (std.Io.Dir.openDirAbsolute(io, layout_root, .{})) |dir| {
        dir.close(io);
        return layout_root;
    } else |err| {
        if (err != error.FileNotFound) {
            allocator.free(layout_root);
            return err;
        }
    }
    allocator.free(layout_root);

    if (try soleLibexecChildRoot(allocator, io, payload_root)) |sole_root| return sole_root;

    return try allocator.dupe(u8, payload_root);
}

/// If `<payload_root>/libexec` exists and has EXACTLY one entry, returns its
/// full path (owned, caller frees) -- unambiguously the package's own
/// self-contained runtime root under whatever name its build actually chose,
/// regardless of what this project's dependency declaration calls it.
/// Returns null (not an error) for "no libexec dir", "empty", or "more than
/// one entry, genuinely ambiguous which one a caller wants" -- all of which
/// fall through to storePackageLibexecRoot's own plain-payload-root fallback.
fn soleLibexecChildRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    payload_root: []const u8,
) !?[]const u8 {
    const libexec_dir_path = try std.fs.path.join(allocator, &.{ payload_root, "libexec" });
    defer allocator.free(libexec_dir_path);

    var libexec_dir = std.Io.Dir.openDirAbsolute(io, libexec_dir_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer libexec_dir.close(io);

    var it = libexec_dir.iterate();
    var sole_name: ?[]const u8 = null;
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (sole_name != null) return null; // more than one candidate: ambiguous
        sole_name = entry.name;
    }
    const name = sole_name orelse return null;
    return try std.fs.path.join(allocator, &.{ payload_root, "libexec", name });
}

test "store package libexec mount prefers the executable layout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "payload/libexec/valua");
    const payload_root = try tmp.dir.realPathFileAlloc(io, "payload", allocator);
    defer allocator.free(payload_root);

    const executable_root = try storePackageLibexecRoot(allocator, io, payload_root, "valua");
    defer allocator.free(executable_root);
    const expected = try std.fs.path.join(allocator, &.{ payload_root, "libexec", "valua" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, executable_root);
}

test "store package libexec mount falls back to the payload root when there is no libexec dir at all" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "payload");
    const payload_root = try tmp.dir.realPathFileAlloc(io, "payload", allocator);
    defer allocator.free(payload_root);

    const fallback_root = try storePackageLibexecRoot(allocator, io, payload_root, "plain-library");
    defer allocator.free(fallback_root);
    try std.testing.expectEqualStrings(payload_root, fallback_root);
}

test "store package libexec mount uses the sole libexec entry when the dependency's own name doesn't match it" {
    // A package's OWN build is free to publish its self-contained runtime
    // under a name that differs from whatever a dependent project's own
    // moonstone.toml happens to call it -- e.g. hydronium/create ships as
    // `libexec/hydronium-create`, deliberately choosing a more distinctive
    // global command name than its bare package name ("create") would give
    // it. storePackageLibexecRoot must still find it via `local_name`
    // mismatching, not silently fall back to the whole payload root (which
    // is missing the `libexec/hydronium-create` prefix every one of that
    // package's own launcher scripts unconditionally expects).
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "payload/libexec/hydronium-create");
    const payload_root = try tmp.dir.realPathFileAlloc(io, "payload", allocator);
    defer allocator.free(payload_root);

    const executable_root = try storePackageLibexecRoot(allocator, io, payload_root, "create");
    defer allocator.free(executable_root);
    const expected = try std.fs.path.join(allocator, &.{ payload_root, "libexec", "hydronium-create" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, executable_root);
}

test "store package libexec mount falls back to the payload root when libexec has more than one entry and none match" {
    // Genuinely ambiguous: refuse to guess which of several libexec
    // children this unrelated dependency name is supposed to mean.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "payload/libexec/foo");
    try tmp.dir.createDirPath(io, "payload/libexec/bar");
    const payload_root = try tmp.dir.realPathFileAlloc(io, "payload", allocator);
    defer allocator.free(payload_root);

    const fallback_root = try storePackageLibexecRoot(allocator, io, payload_root, "plain-library");
    defer allocator.free(fallback_root);
    try std.testing.expectEqualStrings(payload_root, fallback_root);
}

fn expectLinkTarget(io: std.Io, dir: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.readLink(io, name, &buffer);
    try std.testing.expectEqualStrings(expected, buffer[0..len]);
}

test "libexec mounts packages under their namespace and never lets one shadow another" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "libexec");
    var libexec = try tmp.dir.openDir(io, "libexec", .{});
    defer libexec.close(io);

    const mounts = [_]LibexecMount{
        .{ .name = "moonstone/meteorite", .alias = "meteorite", .source = "/store/moonstone-meteorite" },
        .{ .name = "hydronium/meteorite", .alias = "meteorite", .source = "/store/hydronium-meteorite" },
        .{ .name = "hydronium/create", .alias = "hydronium-create", .source = "/store/hydronium-create" },
        .{ .name = "moonstone/luajit", .alias = "luajit", .source = "/store/luajit" },
        .{ .name = "lua-cjson", .alias = "lua-cjson", .source = "/store/lua-cjson" },
    };
    var conflicts = std.ArrayList(LibexecAliasConflict).empty;
    defer {
        for (conflicts.items) |conflict| conflict.deinit(allocator);
        conflicts.deinit(allocator);
    }
    try mountLibexec(allocator, io, libexec, &mounts, &conflicts);

    // Canonical namespaced paths, one per package.
    try expectLinkTarget(io, libexec, "moonstone/meteorite", "/store/moonstone-meteorite");
    try expectLinkTarget(io, libexec, "hydronium/meteorite", "/store/hydronium-meteorite");
    try expectLinkTarget(io, libexec, "hydronium/create", "/store/hydronium-create");
    try expectLinkTarget(io, libexec, "lua-cjson", "/store/lua-cjson");
    // Unambiguous compatibility aliases keep existing references working.
    try expectLinkTarget(io, libexec, "luajit", "/store/luajit");
    try expectLinkTarget(io, libexec, "hydronium-create", "/store/hydronium-create");
    // The contested alias is absent (never the wrong package) and recorded.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, libexec.readLink(io, "meteorite", &buffer));
    try std.testing.expectEqual(@as(usize, 1), conflicts.items.len);
    try std.testing.expectEqualStrings("meteorite", conflicts.items[0].alias);
    try std.testing.expectEqualStrings("hydronium/meteorite", conflicts.items[0].packages[0]);
    try std.testing.expectEqualStrings("moonstone/meteorite", conflicts.items[0].packages[1]);
}

test "libexec aliases never replace a namespace directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "libexec");
    var libexec = try tmp.dir.openDir(io, "libexec", .{});
    defer libexec.close(io);

    // `acme/hydronium` would alias to `hydronium`, the directory holding
    // hydronium/*'s namespaced mounts.
    const mounts = [_]LibexecMount{
        .{ .name = "hydronium/core", .alias = "core", .source = "/store/core" },
        .{ .name = "acme/hydronium", .alias = "hydronium", .source = "/store/acme-hydronium" },
    };
    var conflicts = std.ArrayList(LibexecAliasConflict).empty;
    defer {
        for (conflicts.items) |conflict| conflict.deinit(allocator);
        conflicts.deinit(allocator);
    }
    try mountLibexec(allocator, io, libexec, &mounts, &conflicts);
    try expectLinkTarget(io, libexec, "hydronium/core", "/store/core");
    try expectLinkTarget(io, libexec, "acme/hydronium", "/store/acme-hydronium");
    try expectLinkTarget(io, libexec, "core", "/store/core");
    try std.testing.expectEqual(@as(usize, 1), conflicts.items.len);
    try std.testing.expectEqualStrings("hydronium", conflicts.items[0].alias);
}

test "package roots deduplicate and refuse ambiguous variable names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var roots = std.ArrayList(package_root_mod.PackageRoot).empty;
    defer {
        for (roots.items) |entry| entry.deinit(allocator);
        roots.deinit(allocator);
    }

    // A path that does not exist keeps its declared spelling rather than
    // failing the projection.
    try appendPackageRoot(allocator, io, &roots, "hydronium-ink", "/workspace/hydronium/ink", .live);
    try std.testing.expectEqual(@as(usize, 1), roots.items.len);
    try std.testing.expectEqualStrings("MOONSTONE_PACKAGE_ROOT_HYDRONIUM_INK", roots.items[0].key);
    try std.testing.expectEqualStrings("/workspace/hydronium/ink", roots.items[0].root);

    // The same package seen twice (live link plus fallback projection) is one
    // entry, not a conflict.
    try appendPackageRoot(allocator, io, &roots, "hydronium-ink", "/workspace/hydronium/ink", .live);
    try std.testing.expectEqual(@as(usize, 1), roots.items.len);

    try appendPackageRoot(allocator, io, &roots, "moonstone/ballad", "/store/b3/aa/files", .store);
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);

    // One coordinate projected from two directories is ambiguous: the entry is
    // retained with no root and is never exported, and a later occurrence does
    // not resurrect it.
    try appendPackageRoot(allocator, io, &roots, "moonstone/ballad", "/store/b3/bb/files", .store);
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqual(@as(usize, 0), roots.items[1].root.len);
    try appendPackageRoot(allocator, io, &roots, "moonstone/ballad", "/store/b3/cc/files", .store);
    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqual(@as(usize, 0), roots.items[1].root.len);

    // `a-b/c` and `a/b-c` normalize onto one variable name.
    try appendPackageRoot(allocator, io, &roots, "a-b/c", "/workspace/left", .live);
    try std.testing.expectError(
        error.PackageRootConflict,
        appendPackageRoot(allocator, io, &roots, "a/b-c", "/workspace/right", .live),
    );
    const diagnostic = error_context.take(allocator).?;
    defer allocator.free(diagnostic);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic, "both map to environment variable") != null);
}

test "package roots resolve through symlinked directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "real/package");
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_root);
    const real_package = try std.fs.path.join(allocator, &.{ tmp_root, "real", "package" });
    defer allocator.free(real_package);
    tmp.dir.symLink(io, real_package, "linked-package", .{ .is_directory = true }) catch |err| switch (err) {
        // Windows may refuse a directory symlink without the privilege; the
        // resolution behavior under test is then unobservable.
        error.AccessDenied, error.PermissionDenied, error.Unexpected => return,
        else => return err,
    };
    const linked_package = try std.fs.path.join(allocator, &.{ tmp_root, "linked-package" });
    defer allocator.free(linked_package);

    var roots = std.ArrayList(package_root_mod.PackageRoot).empty;
    defer {
        for (roots.items) |entry| entry.deinit(allocator);
        roots.deinit(allocator);
    }

    try appendPackageRoot(allocator, io, &roots, "linked", linked_package, .live);
    try std.testing.expectEqualStrings(real_package, roots.items[0].root);
}

test "link_project_env basic" {
    // This is an integration test that requires filesystem setup.
    // We verify the struct compiles correctly.
    _ = LiveLink{ .name = "test", .source_path = "/tmp", .mode = "live", .pkg_name = "test", .pkg_version = "0.1.0", .pkg_kind = .lib };
}

test "Windows binary projection retains the executable suffix" {
    try std.testing.expect(needsWindowsExeProjection("lua", "C:\\store\\files\\bin\\lua.exe", true));
    try std.testing.expect(!needsWindowsExeProjection("lua.exe", "C:\\store\\files\\bin\\lua.exe", true));
    try std.testing.expect(!needsWindowsExeProjection("lua", "/store/files/bin/lua", true));
    try std.testing.expect(!needsWindowsExeProjection("lua", "C:\\store\\files\\bin\\lua.exe", false));
    try std.testing.expectEqualStrings(".cmd", windowsExecutableProjectionExtension("tool", "C:\\store\\files\\bin\\tool.cmd", true).?);
    try std.testing.expectEqualStrings(".bat", windowsExecutableProjectionExtension("tool", "C:\\store\\files\\bin\\tool.bat", true).?);
}

test "Windows executable projection retains sibling DLLs for linked launchers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "source", .default_dir);
    try tmp.dir.createDir(io, "destination", .default_dir);

    var source = try tmp.dir.openDir(io, "source", .{});
    defer source.close(io);
    const launcher = try source.createFile(io, "lua.exe", .{});
    launcher.close(io);
    const sibling = try source.createFile(io, "lua54.DLL", .{});
    defer sibling.close(io);
    try sibling.writeStreamingAll(io, "runtime dependency");
    const unrelated = try source.createFile(io, "README.txt", .{});
    unrelated.close(io);

    const source_root = try tmp.dir.realPathFileAlloc(io, "source", std.testing.allocator);
    defer std.testing.allocator.free(source_root);
    const launcher_path = try std.fs.path.join(std.testing.allocator, &.{ source_root, "lua.exe" });
    defer std.testing.allocator.free(launcher_path);
    var destination = try tmp.dir.openDir(io, "destination", .{});
    defer destination.close(io);

    try projectExecutable(io, destination, launcher_path, "lua.exe", true);
    try destination.access(io, "lua.exe", .{});
    try destination.access(io, "lua54.DLL", .{});
    try std.testing.expectError(error.FileNotFound, destination.access(io, "README.txt", .{}));

    const stale = try destination.createFile(io, "lua54.DLL", .{});
    try stale.writeStreamingAll(io, "stale projection");
    stale.close(io);
    try copySiblingDllsForWindows(io, destination, launcher_path, true);
    const projected = try destination.readFileAlloc(io, "lua54.DLL", std.testing.allocator, std.Io.Limit.limited(4096));
    defer std.testing.allocator.free(projected);
    try std.testing.expectEqualStrings("runtime dependency", projected);
}

test "live-link shim uses the target launcher without hardcoded Lua versions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeLiveLinkScriptShim(allocator, io, tmp.dir, "dummy_bin", "/fake/source", "lua src/main.lua", null, .{});

    const shim_name = if (comptime builtin.os.tag == .windows) "dummy_bin.cmd" else "dummy_bin";
    const content = try tmp.dir.readFileAlloc(io, shim_name, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(content);

    if (comptime builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, content, "@echo off") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, "?.dll") != null);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, content, "for d in \"$TOOL_ROOT/.moonstone/env/share/lua/\"*; do") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, "share/lua/5.1/") == null);
        try std.testing.expect(std.mem.indexOf(u8, content, "share/lua/5.4/") == null);
        try std.testing.expect(std.mem.indexOf(u8, content, "then LUA_BIN=\"lua\"; fi") != null);
    }
}

test "live-link shim falls back to the package's own interpreter, not the caller's lua" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A LuaJIT runtime ships `luajit` and no `lua`.
    const interpreter = if (comptime builtin.os.tag == .windows) "runtime/luajit.exe" else "runtime/luajit";
    try tmp.dir.createDirPath(io, "runtime");
    try tmp.dir.writeFile(io, .{ .sub_path = interpreter, .data = "" });
    try tmp.dir.createDirPath(io, "bin");
    const runtime_dir = try tmp.dir.realPathFileAlloc(io, "runtime", allocator);
    defer allocator.free(runtime_dir);
    var bin_dir = try tmp.dir.openDir(io, "bin", .{});
    defer bin_dir.close(io);

    try writeLiveLinkScriptShim(allocator, io, bin_dir, "tool", "/fake/source", "lua src/main.lua", runtime_dir, .{});

    const shim_name = if (comptime builtin.os.tag == .windows) "tool.cmd" else "tool";
    const content = try bin_dir.readFileAlloc(io, shim_name, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(content);
    const expected = try std.fs.path.join(allocator, &.{ runtime_dir, std.fs.path.basename(interpreter) });
    defer allocator.free(expected);
    try std.testing.expect(std.mem.indexOf(u8, content, expected) != null);
}

test "live-link shim searches the tool's resolved dependencies after its own environment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    var bin_dir = try tmp.dir.openDir(io, "bin", .{});
    defer bin_dir.close(io);

    var deps = ModulePaths{};
    defer deps.deinit(allocator);
    try deps.lua.append(allocator, try allocator.dupe(u8, "/store/clingy/files/libexec/clingy/src/?.lua"));
    try deps.c.append(allocator, try allocator.dupe(u8, "/store/lfs/files/lib/lua/5.4/?.so"));

    try writeLiveLinkScriptShim(allocator, io, bin_dir, "tool", "/fake/source", "lua src/main.lua", null, deps);

    const shim_name = if (comptime builtin.os.tag == .windows) "tool.cmd" else "tool";
    const content = try bin_dir.readFileAlloc(io, shim_name, allocator, std.Io.Limit.limited(8192));
    defer allocator.free(content);
    if (comptime builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.indexOf(u8, content, "init.lua;/store/clingy/files/libexec/clingy/src/?.lua;%LUA_PATH%") != null);
        try std.testing.expect(std.mem.indexOf(u8, content, "?.dll;/store/lfs/files/lib/lua/5.4/?.so;%LUA_CPATH%") != null);
    } else {
        const own_env = std.mem.indexOf(u8, content, "for d in \"$TOOL_ROOT/.moonstone/env/share/lua/\"*; do").?;
        const dep_line = std.mem.indexOf(u8, content, "LUA_PATH_STR=\"$LUA_PATH_STR\"';/store/clingy/files/libexec/clingy/src/?.lua'\n").?;
        const export_line = std.mem.indexOf(u8, content, "export LUA_PATH=").?;
        try std.testing.expect(own_env < dep_line and dep_line < export_line);
        try std.testing.expect(std.mem.indexOf(u8, content, "LUA_CPATH_STR=\"$LUA_CPATH_STR\"';/store/lfs/files/lib/lua/5.4/?.so'\n") != null);
    }
}

test "scope module roots preserve dotted Lua module paths" {
    const allocator = std.testing.allocator;

    const lua_root = (try provisionModuleRoot(allocator, .{
        .name = "compiler.frontend.parse",
        .path = "share/lua/5.4/compiler/frontend/parse.lua",
    })).?;
    defer allocator.free(lua_root);
    try std.testing.expectEqualStrings("share/lua/5.4", lua_root);

    const c_root = (try provisionModuleRoot(allocator, .{
        .name = "platform.core",
        .path = "lib/lua/5.4/platform/core.so",
    })).?;
    defer allocator.free(c_root);
    try std.testing.expectEqualStrings("lib/lua/5.4", c_root);
}

test "scope module roots resolve provisions whose name equals path" {
    // Some publishers (ballad's `convention.tree` collector, used by several
    // hydronium/* packages, and the synthetic-make-module/synthetic-cmake
    // test fixtures' own lua_cmodule entries) record `name` identical to
    // `path` -- already a slash-and-extension file path relative to the
    // artifact's own `files/` root, not a dotted Lua require-name. Before
    // this test's fix, treating that as dotted mangled the extension itself
    // ("hydronium_ink/init.lua".replace(".", "/") turns the ".lua" into
    // "/lua" too), so the suffix check never matched and the provision was
    // silently dropped -- latent until a caller actually needed the
    // resulting lua_path/lua_cpath entry.
    const allocator = std.testing.allocator;

    const root = (try provisionModuleRoot(allocator, .{
        .name = "hydronium_ink/init.lua",
        .path = "hydronium_ink/init.lua",
    })).?;
    defer allocator.free(root);
    try std.testing.expectEqualStrings("", root);

    const submodule_root = (try provisionModuleRoot(allocator, .{
        .name = "hydronium_ink/clock.lua",
        .path = "hydronium_ink/clock.lua",
    })).?;
    defer allocator.free(submodule_root);
    try std.testing.expectEqualStrings("", submodule_root);
}

test "scope closures permit pure Lua dependencies across ABI boundaries" {
    try std.testing.expect(scopeArtifactAbiCompatible("lua51", "lua54", false));
    try std.testing.expect(!scopeArtifactAbiCompatible("lua51", "lua54", true));
    try std.testing.expect(scopeArtifactAbiCompatible("lua54", "lua54", true));
}
const TypesLink = struct {
    /// Path under `share/types/`: `<package>/<dir basename>`.
    rel: []const u8,
    /// Absolute directory of `---@meta` files.
    source: []const u8,

    fn deinit(self: TypesLink, allocator: std.mem.Allocator) void {
        allocator.free(self.rel);
        allocator.free(self.source);
    }
};

fn typesPackageDirName(package_name: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, package_name, '/')) |slash| package_name[slash + 1 ..] else package_name;
}

fn appendTypesLink(allocator: std.mem.Allocator, links: *std.ArrayList(TypesLink), package_name: []const u8, dir: []const u8, source: []const u8) !void {
    const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ typesPackageDirName(package_name), std.fs.path.basename(dir) });
    errdefer allocator.free(rel);
    for (links.items) |existing| {
        if (std.mem.eql(u8, existing.rel, rel)) {
            allocator.free(rel);
            return;
        }
    }
    try links.append(allocator, .{ .rel = rel, .source = try allocator.dupe(u8, source) });
}

/// `[provides] types` of a live package: each declared directory must exist.
fn collectDeclaredTypes(allocator: std.mem.Allocator, io: std.Io, package_name: []const u8, package_root: []const u8, links: *std.ArrayList(TypesLink)) !void {
    const manifest_path = try std.fs.path.join(allocator, &.{ package_root, "moonstone.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch return;
    defer allocator.free(content);
    var parsed = manifest.MoonstoneToml.parse(allocator, content) catch return;
    defer parsed.deinit(allocator);
    for (parsed.provides.types) |dir| {
        const source = try std.fs.path.join(allocator, &.{ package_root, dir });
        defer allocator.free(source);
        var probe = std.Io.Dir.cwd().openDir(io, source, .{}) catch {
            error_context.setFmt(allocator, "'{s}' declares type stubs in '{s}' ([provides] types), but {s} is not a directory.", .{ package_name, dir, source });
            return error.DeclaredTypesMissing;
        };
        probe.close(io);
        try appendTypesLink(allocator, links, package_name, dir, source);
    }
}

fn luaCmoduleExtension() []const u8 {
    return switch (builtin.os.tag) {
        .windows => ".dll",
        .macos => ".dylib",
        else => ".so",
    };
}

fn luaCmoduleLogicalName(name: []const u8) []const u8 {
    const known_extensions = [_][]const u8{ ".dylib", ".dll", ".so" };
    for (known_extensions) |extension| {
        if (std.mem.endsWith(u8, name, extension)) return name[0 .. name.len - extension.len];
    }
    return name;
}

fn luaCmoduleExtensions() []const []const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{".dll"},
        .macos => &.{ ".dylib", ".so" },
        else => &.{".so"},
    };
}

test "native module projection ignores source-library suffixes" {
    try std.testing.expectEqualStrings("synthetic_make_module", luaCmoduleLogicalName("synthetic_make_module.so"));
    try std.testing.expectEqualStrings("platform.core", luaCmoduleLogicalName("platform.core.dylib"));
    try std.testing.expectEqualStrings("platform.core", luaCmoduleLogicalName("platform.core.dll"));
}

test "binary scope path lists round trip Windows paths through TOML" {
    const toml = @import("toml");
    const paths = [_][]const u8{ "C:\\Users\\Lua ü\\bin", "C:\\source\\\"quoted\"" };
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try writeScopedPathPrepend(&output.writer, &paths);
    try writeTomlPathList(&output.writer, "lua_path", &paths);
    var parser = toml.Parser(toml.Table).init(std.testing.allocator);
    defer parser.deinit();
    var parsed = try parser.parseString(output.writer.buffered());
    defer parsed.deinit();
    for (paths, 0..) |path, i| {
        try std.testing.expectEqualStrings(path, parsed.value.get("lua_path").?.array.items[i].string);
        try std.testing.expectEqualStrings(path, parsed.value.get("path_prepend").?.array.items[paths.len - 1 - i].string);
    }
}
