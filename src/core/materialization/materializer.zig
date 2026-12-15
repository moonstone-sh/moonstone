const owned_process = @import("../platform/process.zig");
const std = @import("std");
const manifest = @import("../domain/manifest.zig");
const registry = @import("../registry/registry.zig");
const fs = @import("../platform/fs.zig");
const platform_target = @import("../platform/target.zig");
const store = @import("../store.zig");
const store_driver = @import("../store/driver.zig");
const resolver = @import("../resolution/root.zig");
const package_spec = @import("../domain/package_spec.zig");
const error_context = @import("../diagnostics/error_context.zig");
const archive = @import("../archive/root.zig");

var materialization_workspace_counter: std.atomic.Value(u64) = .init(0);

fn setMissingExternalPathContext(
    allocator: std.mem.Allocator,
    package: []const u8,
    version: []const u8,
    requirements: []const @import("external_input.zig").PathRequirement,
    env: *const std.process.Environ.Map,
) void {
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    output.writer.print("Package {s}@{s} requires external development files. Missing environment variables:", .{ package, version }) catch return;
    for (requirements) |requirement| {
        const value = env.get(requirement.variable);
        if (value != null and value.?.len > 0) continue;
        const kind = switch (requirement.kind) {
            .include => "include directory (headers)",
            .library => "library directory",
        };
        output.writer.print("\n  {s} — {s} for {s}", .{ requirement.variable, kind, requirement.dependency }) catch return;
    }
    output.writer.flush() catch return;
    error_context.setOwned(allocator, output.writer.buffer[0..output.writer.end]);
}

fn descriptorDependencies(allocator: std.mem.Allocator, desc: manifest.RemotePackageDescriptor) ![]manifest.StoreDependency {
    var dependencies = std.ArrayList(manifest.StoreDependency).empty;
    errdefer {
        for (dependencies.items) |*dependency| dependency.deinit(allocator);
        dependencies.deinit(allocator);
    }

    for (desc.dependencies) |dep| {
        try dependencies.append(allocator, .{
            .name = try allocator.dupe(u8, dep.name),
            .constraint = try allocator.dupe(u8, dep.constraint),
            .resolver = if (dep.resolver) |r| try allocator.dupe(u8, r) else null,
            .registry = if (dep.registry) |r| try allocator.dupe(u8, r) else null,
            .role = dep.role,
            .optional = dep.optional,
        });
    }

    return try dependencies.toOwnedSlice(allocator);
}

fn collectedNativeLibProvides(
    allocator: std.mem.Allocator,
    collected: []const manifest.FeatureProvision,
) ![]const manifest.FeatureProvision {
    var provisions = std.ArrayList(manifest.FeatureProvision).empty;
    errdefer {
        for (provisions.items) |provision| provision.deinit(allocator);
        provisions.deinit(allocator);
    }
    for (collected) |provision| {
        const name = try allocator.dupe(u8, std.fs.path.basename(provision.name));
        errdefer allocator.free(name);
        const provision_path = try allocator.dupe(u8, provision.name);
        errdefer allocator.free(provision_path);
        try provisions.append(allocator, .{
            .name = name,
            .path = provision_path,
            .linkage = provision.linkage,
        });
    }
    return try provisions.toOwnedSlice(allocator);
}

pub const MaterializeResult = struct {
    path: []const u8,
    artifact_hash: []const u8,

    pub fn deinit(self: MaterializeResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.artifact_hash);
    }
};

/// The runtime's identity in a build recipe: the BLAKE3 hash of its store
/// manifest, without the `[origin] registry` line. That line (added in
/// Moonstone 0.11.4) records which registry URL served the runtime on this
/// machine, provenance that differs between mirrors and machines; hashing it
/// changed the recipe hash of every source-built package and broke their
/// locks. Without it the bytes are those an older Moonstone wrote.
fn runtimeManifestHash(allocator: std.mem.Allocator, io: std.Io, runtime_path: []const u8) ![]u8 {
    const manifest_path = try std.fs.path.join(allocator, &.{ runtime_path, "manifest.toml" });
    defer allocator.free(manifest_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(50 * 1024 * 1024));
    defer allocator.free(content);
    const identity = try withoutOriginRegistry(allocator, content);
    defer allocator.free(identity);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(identity, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, "b3:{s}", .{&hex});
}

fn withoutOriginRegistry(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var in_origin = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var first = true;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "[")) in_origin = std.mem.eql(u8, trimmed, "[origin]");
        if (in_origin and std.mem.startsWith(u8, trimmed, "registry") and
            std.mem.startsWith(u8, std.mem.trimStart(u8, trimmed["registry".len..], " \t"), "=")) continue;
        if (!first) try out.append(allocator, '\n');
        first = false;
        try out.appendSlice(allocator, line);
    }
    return out.toOwnedSlice(allocator);
}

test "runtime manifest identity ignores only the origin registry line" {
    const allocator = std.testing.allocator;
    const before =
        \\[artifact]
        \\name = "moonstone/lua"
        \\
        \\[origin]
        \\resolver = "moonstone"
        \\source = "blobs/b3/aa.tar.gz"
        \\
        \\[[dependencies]]
        \\name = "x"
        \\registry = "moonstone"
        \\
    ;
    const after =
        \\[artifact]
        \\name = "moonstone/lua"
        \\
        \\[origin]
        \\resolver = "moonstone"
        \\source = "blobs/b3/aa.tar.gz"
        \\registry = "https://registry.moonstone.sh/registry/v0"
        \\
        \\[[dependencies]]
        \\name = "x"
        \\registry = "moonstone"
        \\
    ;
    const stripped = try withoutOriginRegistry(allocator, after);
    defer allocator.free(stripped);
    try std.testing.expectEqualStrings(before, stripped);
    const unchanged = try withoutOriginRegistry(allocator, before);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(before, unchanged);
}

pub const Materializer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    runtime_path: ?[]const u8 = null,
    on_event: ?resolver.ResolveCallback = null,
    on_event_context: ?*anyopaque = null,
    /// The target this materialization is being locked/resolved for, when
    /// the caller is `moon sync` (and therefore knows one) -- null for
    /// callers with no such notion (e.g. a one-off artifact export). Used
    /// only by the "command" materializer kind below: unlike a real
    /// cross-compilation toolchain, a "command" materializer just runs a
    /// declared shell command on WHATEVER machine is doing the resolving,
    /// so its result (and the recipe hash recorded for it) is only valid
    /// for that machine's own real host target, never a foreign one.
    lock_target: ?[]const u8 = null,

    fn sourcePayloadOptions(
        self: *Materializer,
        client: *registry.RegistryClient,
        descriptor_path: []const u8,
        desc: manifest.RemotePackageDescriptor,
        art: manifest.RemoteArtifact,
        blob_path: []const u8,
        tmp_path: []const u8,
    ) !store.SourcePayloadOptions {
        if (desc.source) |src| {
            if (src.url) |source_url| {
                const source_blob = try client.fetch_blob(descriptor_path, source_url);
                defer self.allocator.free(source_blob);

                const actual_hash = blk: {
                    var hash_buf: [32]u8 = undefined;
                    std.crypto.hash.Blake3.hash(source_blob, &hash_buf, .{});
                    const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
                    break :blk try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
                };
                defer self.allocator.free(actual_hash);

                if (src.hash.len > 0 and !std.mem.eql(u8, actual_hash, src.hash)) return error.HashMismatch;

                const payload_name = try std.fmt.allocPrint(self.allocator, "source.{s}", .{src.format});
                defer self.allocator.free(payload_name);
                const payload_path = try std.fs.path.join(self.allocator, &.{ tmp_path, payload_name });
                const payload_file = try std.Io.Dir.cwd().createFile(self.io, payload_path, .{});
                try payload_file.writeStreamingAll(self.io, source_blob);
                payload_file.close(self.io);

                return .{
                    .source_kind = src.kind,
                    .source_payload_path = payload_path,
                    .source_url = source_url,
                };
            }
        }

        if (std.mem.eql(u8, art.kind, "source") or art.materialize != null) {
            return .{
                .source_kind = if (art.materialize) |config| config.kind else art.kind,
                .source_payload_path = blob_path,
                .source_url = art.source_url,
            };
        }

        return .{};
    }

    pub fn materialize_remote(
        self: *Materializer,
        registry_url: []const u8,
        token: ?[]const u8,
        descriptor_path: []const u8,
        desc: manifest.RemotePackageDescriptor,
        artifact_idx: usize,
    ) !MaterializeResult {
        const art = desc.artifact[artifact_idx];
        const is_source = std.mem.eql(u8, art.kind, "source");

        if (art.materialize) |config| {
            for (config.external_paths) |requirement| {
                const value = self.environ_map.get(requirement.variable);
                if (value == null or value.?.len == 0) {
                    setMissingExternalPathContext(self.allocator, desc.package.name, desc.package.version, config.external_paths, self.environ_map);
                    return error.ExternalDependencyPathRequired;
                }
            }
        }

        // Fast path: Check if the artifact hash already exists in the local store and is healthy
        if (art.hash.len > 7 and std.mem.startsWith(u8, art.hash, "b3:")) {
            const paths = try fs.resolve_moonstone(self.allocator, self.environ_map, self.io);
            defer {
                var p = paths;
                p.deinit(self.allocator);
            }
            const art_hash = art.hash[3..];
            if (art_hash.len >= 4) {
                const h0h1 = art_hash[0..2];
                const h2h3 = art_hash[2..4];
                const shard_path = try std.fs.path.join(self.allocator, &.{ paths.store, "b3", h0h1, h2h3 });
                defer self.allocator.free(shard_path);
                const art_folder_name = try std.fmt.allocPrint(self.allocator, "{s}-{s}-{s}", .{ art_hash, desc.package.name, desc.package.version });
                defer self.allocator.free(art_folder_name);
                const final_art_path = try std.fs.path.join(self.allocator, &.{ shard_path, art_folder_name });
                defer self.allocator.free(final_art_path);

                if (try store.isCompleteArtifact(self.allocator, self.io, final_art_path, art.hash)) {
                    try store.registerCompleteArtifact(self.allocator, self.io, paths.index, final_art_path);
                    return MaterializeResult{
                        .path = try self.allocator.dupe(u8, final_art_path),
                        .artifact_hash = try self.allocator.dupe(u8, art.hash),
                    };
                }
            }
        }

        var client = registry.RegistryClient.init(self.allocator, self.io, registry_url, token, self.environ_map);
        client.on_event = self.on_event;
        client.on_event_context = self.on_event_context;
        defer client.deinit();

        // 1. Download blob
        const blob = try client.fetch_blob(descriptor_path, art.url);
        defer self.allocator.free(blob);

        // 2. Verify BLAKE3 hash
        const actual_hash = blk: {
            var hash_buf: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(blob, &hash_buf, .{});
            const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
            break :blk try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
        };
        defer self.allocator.free(actual_hash);

        if (art.hash.len > 0) {
            if (!std.mem.eql(u8, actual_hash, art.hash)) {
                return error.HashMismatch;
            }
        }

        // 3. Setup tmp path and unpack
        const paths = try fs.resolve_moonstone(self.allocator, self.environ_map, self.io);
        defer {
            var p = paths;
            p.deinit(self.allocator);
        }

        const tmp_dir_name = try std.fmt.allocPrint(self.allocator, "unpack-{s}-{d}-{d}", .{
            actual_hash[3..15],
            std.Thread.getCurrentId(),
            materialization_workspace_counter.fetchAdd(1, .monotonic),
        });
        defer self.allocator.free(tmp_dir_name);

        const tmp_path = try std.fs.path.join(self.allocator, &.{ paths.tmp, tmp_dir_name });
        defer self.allocator.free(tmp_path);

        try std.Io.Dir.cwd().createDirPath(self.io, tmp_path);

        // For runtime packages, use the extracted source as the effective runtime path
        // since there is no pre-existing runtime when building the runtime itself.
        const had_runtime = self.runtime_path != null;
        if (self.runtime_path == null and desc.package.kind == .runtime) {
            self.runtime_path = tmp_path;
        }

        // Write blob to tmp for unpacking
        if (!std.mem.eql(u8, art.format, "tar.gz") and !std.mem.eql(u8, art.format, "tar.zst") and !std.mem.eql(u8, art.format, "zip")) return error.UnsupportedArchiveFormat;
        const blob_name = try std.fmt.allocPrint(self.allocator, "blob.{s}", .{art.format});
        defer self.allocator.free(blob_name);
        const blob_path = try std.fs.path.join(self.allocator, &.{ tmp_path, blob_name });
        defer self.allocator.free(blob_path);
        const blob_file = try std.Io.Dir.cwd().createFile(self.io, blob_path, .{});
        try blob_file.writeStreamingAll(self.io, blob);
        blob_file.close(self.io);

        var source_payloads = try self.sourcePayloadOptions(&client, descriptor_path, desc, art, blob_path, tmp_path);
        source_payloads.registry = registry_url;
        defer if (source_payloads.source_payload_path) |payload_path| {
            if (!std.mem.eql(u8, payload_path, blob_path)) self.allocator.free(payload_path);
        };
        const source_origin = if (desc.source) |src| (src.url orelse art.url) else art.url;
        const source_hash = if (desc.source) |src| src.hash else if (art.source_hash.len > 0) art.source_hash else if (source_payloads.source_payload_path != null) art.hash else "";

        // Unpack using unified backend-neutral archive abstraction
        archive.unpackArchive(self.allocator, self.io, blob_path, tmp_path, .{
            .strip_components = art.layout.strip_components,
        }) catch |err| {
            error_context.setFmt(
                self.allocator,
                "failed to unpack {s} package artifact for {s}@{s}\narchive: {s}\nerror: {s}",
                .{ art.format, desc.package.name, desc.package.version, blob_path, @errorName(err) },
            );
            return error.UnpackError;
        };

        var final_art = art;
        final_art.source_hash = source_hash;

        // 4. Handle Materialization
        if (is_source and art.materialize != null) {
            const m = art.materialize.?;

            const build_out_dir_name = try std.fmt.allocPrint(self.allocator, "build-{s}-{d}-{d}", .{
                actual_hash[3..15],
                std.Thread.getCurrentId(),
                materialization_workspace_counter.fetchAdd(1, .monotonic),
            });
            defer self.allocator.free(build_out_dir_name);
            const build_out_path = try std.fs.path.join(self.allocator, &.{ paths.tmp, build_out_dir_name });
            defer self.allocator.free(build_out_path);
            try std.Io.Dir.cwd().createDirPath(self.io, build_out_path);

            const host_target = try self.get_host_target();
            defer self.allocator.free(host_target);

            var build_env_items = std.ArrayList([]const u8).empty;
            defer {
                for (build_env_items.items) |b| self.allocator.free(b);
                build_env_items.deinit(self.allocator);
            }
            if (m.env.len > 0) {
                for (m.env) |pair| {
                    const env_str = try std.fmt.allocPrint(self.allocator, "{s}={s}", .{ pair.key, pair.value });
                    try build_env_items.append(self.allocator, env_str);
                }
            }
            for (m.external_paths) |requirement| {
                const value = self.environ_map.get(requirement.variable) orelse return error.ExternalDependencyPathRequired;
                if (value.len == 0) return error.ExternalDependencyPathRequired;
                const env_str = try std.fmt.allocPrint(self.allocator, "{s}={s}", .{ requirement.variable, value });
                try build_env_items.append(self.allocator, env_str);
            }

            if (std.mem.eql(u8, m.kind, "native_cmodule")) {
                if (self.runtime_path) |rt_path| {
                    const zig_version_res = try owned_process.run(self.allocator, self.io, .{ .argv = &.{ "zig", "version" } });
                    defer self.allocator.free(zig_version_res.stdout);
                    defer self.allocator.free(zig_version_res.stderr);
                    const zig_version = std.mem.trim(u8, zig_version_res.stdout, " \n\r");

                    const runtime_hash = if (had_runtime)
                        try runtimeManifestHash(self.allocator, self.io, rt_path)
                    else
                        "";
                    defer if (had_runtime) self.allocator.free(runtime_hash);

                    const recipe_hash = try store.computeRecipeHash(self.allocator, .{
                        .kind = @tagName(desc.package.kind),
                        .name = desc.package.name,
                        .version = desc.package.version,
                        .source_hash = art.hash,
                        .materializer = m.kind,
                        .strategy = m.strategy.?,
                        .zig_version = zig_version,
                        .runtime_hash = runtime_hash,
                        .lua_abi = art.lua_abi,
                        .target = host_target,
                        .sources = m.input.?.sources,
                        .output_module = if (m.output != null) m.output.?.module else "",
                        .output_path = if (m.output != null) m.output.?.path else "",
                        .build_env = build_env_items.items,
                    });
                    defer self.allocator.free(recipe_hash);

                    const log_name_sanitized = try self.allocator.dupe(u8, desc.package.name);
                    defer self.allocator.free(log_name_sanitized);
                    std.mem.replaceScalar(u8, log_name_sanitized, '/', '-');
                    const hash_short_len = @min(8, recipe_hash.len);
                    const log_file_name = try std.fmt.allocPrint(self.allocator, "{s}-{s}-{s}.log", .{ log_name_sanitized, desc.package.version, recipe_hash[0..hash_short_len] });
                    defer self.allocator.free(log_file_name);

                    const native_cmodule = @import("materializers/native_cmodule.zig");
                    const runtime_c_api = @import("../runtime/c_api.zig").fromRuntime(art.runtime, art.lua_api, art.lua_abi);
                    try native_cmodule.build(self.allocator, self.io, self.environ_map, tmp_path, build_out_path, rt_path, runtime_c_api, m, host_target, log_file_name, self.on_event, self.on_event_context);

                    var new_provides = art.provides;
                    var cmodules = std.ArrayList(manifest.FeatureProvision).empty;
                    try cmodules.append(self.allocator, .{
                        .name = try self.allocator.dupe(u8, std.fs.path.basename(m.output.?.path)),
                        .path = try self.allocator.dupe(u8, m.output.?.path),
                    });
                    new_provides.lua_cmodule = try cmodules.toOwnedSlice(self.allocator);

                    // Windows cannot publish/rename an output tree while its
                    // hashing directory handle remains open.
                    const art_hash_raw = blk: {
                        const build_files_dir = try std.Io.Dir.cwd().openDir(self.io, build_out_path, .{ .iterate = true });
                        defer build_files_dir.close(self.io);
                        break :blk try @import("../identity/hash.zig").artifact_hash(self.allocator, self.io, build_files_dir);
                    };
                    defer self.allocator.free(art_hash_raw);
                    const art_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{art_hash_raw});
                    defer self.allocator.free(art_hash);

                    final_art.target = host_target;
                    final_art.provides = new_provides;
                    final_art.recipe_hash = recipe_hash;
                    final_art.hash = art_hash;

                    const dependencies = try descriptorDependencies(self.allocator, desc);
                    defer {
                        for (dependencies) |*dependency| dependency.deinit(self.allocator);
                        self.allocator.free(dependencies);
                    }
                    const final_path = try store.commit_to_store_with_sources(self.allocator, self.io, self.environ_map, build_out_path, desc, final_art, "moonstone", source_origin, dependencies, source_payloads);
                    return MaterializeResult{ .path = final_path, .artifact_hash = try self.allocator.dupe(u8, art_hash) };
                } else return error.MissingRuntimePath;
            } else if (std.mem.eql(u8, m.kind, "cmake")) {
                if (self.runtime_path) |rt_path| {
                    const cmake_version_res = try owned_process.run(self.allocator, self.io, .{ .argv = &.{ "cmake", "--version" } });
                    defer self.allocator.free(cmake_version_res.stdout);
                    defer self.allocator.free(cmake_version_res.stderr);
                    const cmake_version = std.mem.trim(u8, cmake_version_res.stdout, " \n\r");

                    const runtime_hash = if (had_runtime)
                        try runtimeManifestHash(self.allocator, self.io, rt_path)
                    else
                        "";
                    defer if (had_runtime) self.allocator.free(runtime_hash);

                    const recipe_hash = try store.computeRecipeHash(self.allocator, .{
                        .kind = @tagName(desc.package.kind),
                        .name = desc.package.name,
                        .version = desc.package.version,
                        .source_hash = art.hash,
                        .materializer = m.kind,
                        .cmake_version = cmake_version,
                        .ldflags = m.ldflags,
                        .runtime_hash = runtime_hash,
                        .lua_abi = art.lua_abi,
                        .target = host_target,
                        .collect = m.collect,
                        .build_env = build_env_items.items,
                    });
                    defer self.allocator.free(recipe_hash);

                    const log_name_sanitized = try self.allocator.dupe(u8, desc.package.name);
                    defer self.allocator.free(log_name_sanitized);
                    std.mem.replaceScalar(u8, log_name_sanitized, '/', '-');
                    const hash_short_len = @min(8, recipe_hash.len);
                    const log_file_name = try std.fmt.allocPrint(self.allocator, "{s}-{s}-{s}.log", .{ log_name_sanitized, desc.package.version, recipe_hash[0..hash_short_len] });
                    defer self.allocator.free(log_file_name);

                    const cmake = @import("materializers/cmake.zig");
                    try cmake.build(self.allocator, self.io, self.environ_map, tmp_path, build_out_path, rt_path, art.lua_abi, m, log_file_name, .cleanup, self.on_event, self.on_event_context);

                    var new_provides = try art.provides.clone(self.allocator);
                    defer new_provides.deinit(self.allocator);

                    // Update provides from collect config only if category was empty
                    if (new_provides.lua_cmodule.len == 0 and m.collect.lua_cmodules.len > 0) {
                        var cmodules = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.lua_cmodules) |p| {
                            const rel_path = if (std.mem.startsWith(u8, p.path, "${build}/"))
                                p.path["${build}/".len..]
                            else if (std.mem.eql(u8, p.path, "${build}"))
                                "."
                            else
                                p.path;
                            try cmodules.append(self.allocator, .{
                                .name = try self.allocator.dupe(u8, p.name),
                                .path = try self.allocator.dupe(u8, rel_path),
                            });
                        }
                        new_provides.lua_cmodule = try cmodules.toOwnedSlice(self.allocator);
                    }

                    // Windows cannot publish/rename an output tree while its
                    // hashing directory handle remains open.
                    const art_hash_raw = blk: {
                        const build_files_dir = try std.Io.Dir.cwd().openDir(self.io, build_out_path, .{ .iterate = true });
                        defer build_files_dir.close(self.io);
                        break :blk try @import("../identity/hash.zig").artifact_hash(self.allocator, self.io, build_files_dir);
                    };
                    defer self.allocator.free(art_hash_raw);
                    const art_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{art_hash_raw});
                    defer self.allocator.free(art_hash);

                    final_art.target = host_target;
                    final_art.provides = new_provides;
                    final_art.recipe_hash = recipe_hash;
                    final_art.hash = art_hash;

                    const dependencies = try descriptorDependencies(self.allocator, desc);
                    defer {
                        for (dependencies) |*dependency| dependency.deinit(self.allocator);
                        self.allocator.free(dependencies);
                    }
                    const final_path = try store.commit_to_store_with_sources(self.allocator, self.io, self.environ_map, build_out_path, desc, final_art, "moonstone", source_origin, dependencies, source_payloads);
                    return MaterializeResult{ .path = final_path, .artifact_hash = try self.allocator.dupe(u8, art_hash) };
                } else return error.MissingRuntimePath;
            } else if (std.mem.eql(u8, m.kind, "command")) {
                // A "command" materializer has no cross-compilation concept:
                // it just runs a declared shell command on whatever machine
                // is doing the resolving, and the recipe hash it records
                // (including `target`) describes THAT machine's real host,
                // not whichever target this lock is being written for. Cross-
                // locking it for a foreign target (e.g. `moon sync --update
                // --target x86_64-linux-gnu` run on an aarch64-macos host)
                // silently produces a lock entry whose recorded recipe can
                // never match what that foreign host computes when it later
                // replays the same lock -- refuse loudly instead of writing
                // that inconsistency.
                if (self.lock_target) |requested_target| {
                    if (!std.mem.eql(u8, requested_target, host_target)) {
                        @import("../diagnostics/error_context.zig").setFmt(
                            self.allocator,
                            "{s}@{s} uses a \"command\" materializer, which runs locally and cannot be cross-locked for `{s}` from this `{s}` host. Run `moon sync --update --target {s}` from an actual `{s}` host (e.g. in CI, or a matching container) instead.",
                            .{ desc.package.name, desc.package.version, requested_target, host_target, requested_target, requested_target },
                        );
                        return error.CannotCrossLockCommandMaterializer;
                    }
                }
                if (self.runtime_path) |rt_path| {
                    const runtime_hash = if (had_runtime)
                        try runtimeManifestHash(self.allocator, self.io, rt_path)
                    else
                        "";
                    defer if (had_runtime) self.allocator.free(runtime_hash);

                    var direct_command_step: [1]manifest.CommandStep = undefined;
                    const build_steps: []const manifest.CommandStep = if (m.steps.len > 0)
                        m.steps
                    else blk: {
                        direct_command_step[0] = .{
                            .command = m.command orelse return error.MissingCommand,
                            .args = m.args,
                        };
                        break :blk direct_command_step[0..];
                    };

                    const recipe_hash = try store.computeRecipeHash(self.allocator, .{
                        .kind = @tagName(desc.package.kind),
                        .name = desc.package.name,
                        .version = desc.package.version,
                        .source_hash = art.hash,
                        .materializer = m.kind,
                        .strategy = if (m.command) |c| c else "multi-step",
                        .runtime_hash = runtime_hash,
                        .lua_abi = art.lua_abi,
                        .target = host_target,
                        .collect = m.collect,
                        .build_steps = build_steps,
                        .build_env = build_env_items.items,
                    });
                    defer self.allocator.free(recipe_hash);

                    const log_name_sanitized = try self.allocator.dupe(u8, desc.package.name);
                    defer self.allocator.free(log_name_sanitized);
                    std.mem.replaceScalar(u8, log_name_sanitized, '/', '-');
                    const hash_short_len = @min(8, recipe_hash.len);
                    const log_file_name = try std.fmt.allocPrint(self.allocator, "{s}-{s}-{s}.log", .{ log_name_sanitized, desc.package.version, recipe_hash[0..hash_short_len] });
                    defer self.allocator.free(log_file_name);

                    const command_mat = @import("materializers/command.zig");
                    try command_mat.build(self.allocator, self.io, self.environ_map, tmp_path, build_out_path, rt_path, art.lua_abi, m, log_file_name, self.on_event, self.on_event_context);

                    var new_provides = try art.provides.clone(self.allocator);
                    defer new_provides.deinit(self.allocator);

                    // Update provides from collect config only if category was empty.
                    // When using 'command' materializer, files are collected into out_path
                    // at locations specified by 'name' in the collect config.
                    if (new_provides.lua_cmodule.len == 0 and m.collect.lua_cmodules.len > 0) {
                        var clist = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.lua_cmodules) |p| try clist.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, std.fs.path.basename(p.name)),
                            .path = try self.allocator.dupe(u8, p.name),
                        });
                        new_provides.lua_cmodule = try clist.toOwnedSlice(self.allocator);
                    }
                    if (new_provides.lua_module.len == 0 and m.collect.lua_modules.len > 0) {
                        var clist = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.lua_modules) |p| try clist.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, p.name),
                            .path = try self.allocator.dupe(u8, p.name),
                        });
                        new_provides.lua_module = try clist.toOwnedSlice(self.allocator);
                    }
                    if (new_provides.bin.len == 0 and m.collect.bins.len > 0) {
                        var clist = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.bins) |p| try clist.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, std.fs.path.basename(p.name)),
                            .path = try self.allocator.dupe(u8, p.name),
                        });
                        new_provides.bin = try clist.toOwnedSlice(self.allocator);
                    }
                    if (new_provides.headers.len == 0 and m.collect.headers.len > 0) {
                        var clist = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.headers) |p| try clist.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, p.name),
                            .path = try self.allocator.dupe(u8, p.name),
                        });
                        new_provides.headers = try clist.toOwnedSlice(self.allocator);
                    }
                    if (new_provides.native_lib.len == 0 and m.collect.native_lib.len > 0) {
                        new_provides.native_lib = try collectedNativeLibProvides(self.allocator, m.collect.native_lib);
                    }
                    if (new_provides.asset.len == 0 and m.collect.assets.len > 0) {
                        var clist = std.ArrayList(manifest.FeatureProvision).empty;
                        for (m.collect.assets) |p| try clist.append(self.allocator, .{
                            .name = try self.allocator.dupe(u8, p.name),
                            .path = try self.allocator.dupe(u8, p.name),
                        });
                        new_provides.asset = try clist.toOwnedSlice(self.allocator);
                    }

                    // Windows cannot publish/rename an output tree while its
                    // hashing directory handle remains open.
                    const art_hash_raw = blk: {
                        const build_files_dir = try std.Io.Dir.cwd().openDir(self.io, build_out_path, .{ .iterate = true });
                        defer build_files_dir.close(self.io);
                        break :blk try @import("../identity/hash.zig").artifact_hash(self.allocator, self.io, build_files_dir);
                    };
                    defer self.allocator.free(art_hash_raw);
                    const art_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{art_hash_raw});
                    defer self.allocator.free(art_hash);

                    final_art.target = host_target;
                    final_art.provides = new_provides;
                    final_art.recipe_hash = recipe_hash;
                    final_art.hash = art_hash;

                    const dependencies = try descriptorDependencies(self.allocator, desc);
                    defer {
                        for (dependencies) |*dependency| dependency.deinit(self.allocator);
                        self.allocator.free(dependencies);
                    }
                    const final_path = try store.commit_to_store_with_sources(self.allocator, self.io, self.environ_map, build_out_path, desc, final_art, "moonstone", source_origin, dependencies, source_payloads);
                    return MaterializeResult{ .path = final_path, .artifact_hash = try self.allocator.dupe(u8, art_hash) };
                } else return error.MissingRuntimePath;
            }
        }

        // 5. Move to sharded store (Default prebuilt path)
        const default_recipe_hash = if (final_art.recipe_hash.len == 0)
            try store.computeRecipeHash(self.allocator, .{
                .kind = @tagName(desc.package.kind),
                .name = desc.package.name,
                .version = desc.package.version,
                .source_hash = source_hash,
                .materializer = if (art.materialize) |config| config.kind else "prebuilt",
                .strategy = if (art.materialize) |config| config.strategy orelse "default" else "registry",
                .lua_abi = art.lua_abi,
                .target = art.target,
            })
        else
            null;
        defer if (default_recipe_hash) |recipe_hash| self.allocator.free(recipe_hash);
        if (default_recipe_hash) |recipe_hash| final_art.recipe_hash = recipe_hash;

        const dependencies = try descriptorDependencies(self.allocator, desc);
        defer {
            for (dependencies) |*dependency| dependency.deinit(self.allocator);
            self.allocator.free(dependencies);
        }
        const final_path = try store.commit_to_store_with_sources(self.allocator, self.io, self.environ_map, tmp_path, desc, final_art, "moonstone", source_origin, dependencies, source_payloads);
        return MaterializeResult{ .path = final_path, .artifact_hash = try self.allocator.dupe(u8, art.hash) };
    }

    fn get_host_target(self: Materializer) ![]const u8 {
        return platform_target.hostTarget(self.allocator);
    }

    /// Enriches an already-materialized store artifact with source provenance
    /// from the registry descriptor. Called for store hits during sync to
    /// ensure source_payload_path and source_kind are updated when the
    /// registry descriptor gains source provenance after the initial download.
    ///
    /// Enrichment Invariant Contract:
    ///
    ///   Store artifact content is immutable.
    ///   Store manifest provenance may be enriched only when it does not change:
    ///     - files/ directory (artifact content)
    ///     - artifact_hash (immutable identity)
    ///     - recipe_hash (build reproducibility identity)
    ///     - target, ABI, runtime identity
    ///
    ///   Enrichment may update only:
    ///     - origin.source_kind  (e.g. "runtime" → "puc_lua_source")
    ///     - origin.source_payload  (relative path: "sources/source.tar.gz")
    ///     - origin.source_url  (registry URL for re-fetching)
    ///     - artifact.source_hash  (content hash of the source archive)
    ///
    ///   Absolute paths may appear in query/hydration outputs, never in portable
    ///   manifests or lockfiles. The manifest stores only relative payload paths.
    ///   The store query computes absolute paths at read time for execution.
    ///
    ///   Provenance chain:
    ///     registry descriptor
    ///       → source payload cached under store artifact sources/
    ///       → manifest enriched with portable relative provenance
    ///       → lockfile captures portable provenance
    ///       → Ballad hydrates absolute execution path
    ///       → Meteorite release copies source into release-relative runtime/source/
    pub fn enrich_source_provenance(
        self: *Materializer,
        store_path: []const u8,
        registry_url: []const u8,
        token: ?[]const u8,
        descriptor_path: []const u8,
        desc: manifest.RemotePackageDescriptor,
        artifact_idx: usize,
    ) !void {
        const art = desc.artifact[artifact_idx];

        // No source URL in the descriptor → nothing to enrich
        if (art.source_url.len == 0) return;

        // Read existing manifest
        const manifest_path = try std.fs.path.join(self.allocator, &.{ store_path, "manifest.toml" });
        defer self.allocator.free(manifest_path);

        const manifest_content = std.Io.Dir.cwd().readFileAlloc(self.io, manifest_path, self.allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer self.allocator.free(manifest_content);

        var existing = try manifest.StoreManifest.parse(self.allocator, manifest_content);
        defer existing.deinit(self.allocator);

        // Already has non-"runtime" source_kind → already enriched
        if (existing.origin.source_kind.len > 0 and
            !std.mem.eql(u8, existing.origin.source_kind, "runtime"))
        {
            return;
        }

        // Fetch the source blob from the registry
        var client = registry.RegistryClient.init(self.allocator, self.io, registry_url, token, self.environ_map);
        defer client.deinit();

        const source_blob = try client.fetch_blob(descriptor_path, art.source_url);
        defer self.allocator.free(source_blob);

        // Verify hash if source_hash is set
        if (art.source_hash.len > 0) {
            var hash_buf: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(source_blob, &hash_buf, .{});
            const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
            const actual_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
            defer self.allocator.free(actual_hash);
            if (!std.mem.eql(u8, actual_hash, art.source_hash)) return error.HashMismatch;
        }

        // Determine the source format and payload name
        const source_format = if (art.source_format.len > 0) art.source_format else "tar.gz";
        const payload_name = try std.fmt.allocPrint(self.allocator, "source.{s}", .{source_format});
        defer self.allocator.free(payload_name);

        // Write the source blob to the store's sources/ directory
        const sources_dir = try std.fs.path.join(self.allocator, &.{ store_path, "sources" });
        defer self.allocator.free(sources_dir);
        try std.Io.Dir.cwd().createDirPath(self.io, sources_dir);

        const payload_dest = try std.fs.path.join(self.allocator, &.{ sources_dir, payload_name });
        defer self.allocator.free(payload_dest);

        const payload_file = try std.Io.Dir.cwd().createFile(self.io, payload_dest, .{});
        try payload_file.writeStreamingAll(self.io, source_blob);
        payload_file.close(self.io);

        // Update the manifest with new source provenance
        const new_source_kind = if (art.source_kind.len > 0) art.source_kind else art.kind;
        const new_source_payload = try std.fmt.allocPrint(self.allocator, "sources/{s}", .{payload_name});
        defer self.allocator.free(new_source_payload);
        const new_source_hash = if (art.source_hash.len > 0) art.source_hash else art.hash;

        // Free old origin strings that we are about to replace
        self.allocator.free(existing.origin.source_kind);
        self.allocator.free(existing.origin.source_payload);
        self.allocator.free(existing.origin.source_url);
        self.allocator.free(existing.artifact.source_hash);

        // Set new values (serialize will read these)
        existing.origin.source_kind = try self.allocator.dupe(u8, new_source_kind);
        existing.origin.source_payload = try self.allocator.dupe(u8, new_source_payload);
        existing.origin.source_url = try self.allocator.dupe(u8, art.source_url);
        existing.artifact.source_hash = try self.allocator.dupe(u8, new_source_hash);

        // Serialize and write the updated manifest
        var aw = std.Io.Writer.Allocating.init(self.allocator);
        defer aw.deinit();
        try existing.serialize(self.allocator, &aw.writer);
        try aw.writer.flush();

        const manifest_file = try std.Io.Dir.cwd().createFile(self.io, manifest_path, .{});
        defer manifest_file.close(self.io);
        try manifest_file.writeStreamingAll(self.io, aw.writer.buffer[0..aw.writer.end]);
    }
};

test "materializer reuses a healthy CAS artifact and restores its index without fetching" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("MOONSTONE_HOME", home);

    const unpacked = try std.fs.path.join(allocator, &.{ home, "unpacked" });
    defer allocator.free(unpacked);
    try std.Io.Dir.cwd().createDirPath(io, unpacked);
    const module_path = try std.fs.path.join(allocator, &.{ unpacked, "module.lua" });
    defer allocator.free(module_path);
    const module_file = try std.Io.Dir.cwd().createFile(io, module_path, .{});
    defer module_file.close(io);
    try module_file.writeStreamingAll(io, "return 'cached'\n");

    const artifact: manifest.RemoteArtifact = .{
        .url = "https://registry.invalid/should-not-be-fetched.tar.gz",
        .hash = "b3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        .format = "tar.gz",
    };
    const descriptor: manifest.RemotePackageDescriptor = .{
        .package = .{ .name = "cached-materializer", .version = "1.0.0", .kind = .lib },
        .compat = .{},
        .artifact = &.{artifact},
    };

    const committed = try store.commit_to_store(allocator, io, &env, unpacked, descriptor, artifact, "moonstone", "test", &.{});
    defer allocator.free(committed);

    const paths = try fs.resolve_moonstone(allocator, &env, io);
    defer {
        var owned_paths = paths;
        owned_paths.deinit(allocator);
    }
    const index_path = try std.fs.path.join(allocator, &.{ paths.index, "index.sqlite" });
    defer allocator.free(index_path);
    try std.Io.Dir.cwd().deleteFile(io, index_path);

    var materializer = Materializer{
        .allocator = allocator,
        .io = io,
        .environ_map = &env,
    };
    // The invalid URL is an observable no-fetch boundary: if the healthy CAS
    // fast path is missed, this call cannot succeed by downloading anything.
    const reused = try materializer.materialize_remote("not a registry URL", null, "descriptor.toml", descriptor, 0);
    defer reused.deinit(allocator);
    try std.testing.expectEqualStrings(committed, reused.path);
    try std.testing.expectEqualStrings(artifact.hash, reused.artifact_hash);

    const index_path_z = try allocator.dupeZ(u8, index_path);
    defer allocator.free(index_path_z);
    var index = try store_driver.StoreDriver.init(allocator, index_path_z);
    defer index.deinit();
    var candidate = (try index.get_candidate_by_hash(artifact.hash)) orelse return error.TestUnexpectedResult;
    defer candidate.deinit(allocator);
    try std.testing.expectEqualStrings(committed, candidate.path);
}

test "command materializer promotes collected native libraries to artifact provisions" {
    const allocator = std.testing.allocator;
    const collected = [_]manifest.FeatureProvision{
        .{ .name = "lib/native/libyogacore.dylib", .path = "native/selected/libyogacore.dylib", .linkage = .shared },
        .{ .name = "lib/native/libstatic.a", .path = "native/selected/libstatic.a", .linkage = .static },
    };

    const provisions = try collectedNativeLibProvides(allocator, &collected);
    defer {
        for (provisions) |provision| provision.deinit(allocator);
        allocator.free(provisions);
    }

    try std.testing.expectEqual(@as(usize, 2), provisions.len);
    try std.testing.expectEqualStrings("libyogacore.dylib", provisions[0].name);
    try std.testing.expectEqualStrings("lib/native/libyogacore.dylib", provisions[0].path);
    try std.testing.expectEqual(manifest.NativeLibraryLinkage.shared, provisions[0].linkage);
    try std.testing.expectEqual(manifest.NativeLibraryLinkage.static, provisions[1].linkage);
}
