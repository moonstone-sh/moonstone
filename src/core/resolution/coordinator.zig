const std = @import("std");
const manifest = @import("../domain/manifest.zig");
const registry = @import("../registry/registry.zig");
const driver_mod = @import("../store/driver.zig");
const semver = @import("../domain/semver.zig");
const fs = @import("../platform/fs.zig");
const platform_target = @import("../platform/target.zig");

const root = @import("root.zig");
const options_mod = @import("options.zig");
const candidate_mod = @import("candidate.zig");
const request_mod = @import("request.zig");

const moonstone_resolver = @import("sources/moonstone_registry.zig");
const rocks_resolver = @import("sources/luarocks.zig");
const path_resolver = @import("sources/path.zig");
const link_resolver = @import("sources/link.zig");
const artifact_resolver = @import("sources/artifact_hash.zig");
const workspace_mod = @import("sources/workspace.zig");

pub const CoordinatorKind = enum {
    moonstone,
    rocks,
    path,
    link,
    artifact,

    pub fn fromString(s: []const u8) !CoordinatorKind {
        if (std.mem.eql(u8, s, "moonstone")) return .moonstone;
        if (std.mem.eql(u8, s, "rocks")) return .rocks;
        if (std.mem.eql(u8, s, "path")) return .path;
        if (std.mem.eql(u8, s, "link")) return .link;
        if (std.mem.eql(u8, s, "artifact")) return .artifact;
        return error.UnknownResolverKind;
    }

    pub fn asString(self: CoordinatorKind) []const u8 {
        return @tagName(self);
    }
};

pub const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Declared orbit members of the current workspace, if any. Empty for a
    /// standalone project, which makes every path below behave exactly as it
    /// did before workspace resolution existed.
    workspace: workspace_mod.Members = .{ .items = &.{} },

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Coordinator {
        return .{
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn resolve(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        index: driver_mod.StoreDriver,
        registries: []const registry.ResolvedRegistry,
        options: options_mod.ResolveOptions,
        environ_map: *std.process.Environ.Map,
    ) !candidate_mod.Candidate {

        // 0. A declared workspace member wins over everything else.
        //
        // Before the store, before links, before any registry: inside a
        // workspace the orbit declaration IS the location, and a member must
        // never be shadowed by a stale copy that happens to sit in the store
        // or by a published artifact of the same name. The constraint is
        // checked against the member's own manifest and a mismatch is fatal --
        // it does NOT fall through to the registry, because a workspace whose
        // members disagree with their declared constraints is internally
        // inconsistent, and quietly substituting a published copy would make
        // one machine's checkout mean something different from another's.
        if (self.workspace.find(pkg_name)) |member| {
            return workspace_mod.candidateFor(self.allocator, member, constraint);
        }

        // 1. Try local store first
        if (try self.tryResolveFromStore(pkg_name, constraint, .moonstone, index, options, registries, null)) |cand| {
            return cand;
        }

        // 1.5 Try links
        if (try self.tryResolveFromLinks(pkg_name, constraint, index, options)) |cand| {
            return cand;
        }

        return self.resolveFromRegistries(pkg_name, constraint, registries, options, environ_map);
    }

    fn resolveFromRegistries(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        registries: []const registry.ResolvedRegistry,
        options: options_mod.ResolveOptions,
        environ_map: *std.process.Environ.Map,
    ) !candidate_mod.Candidate {
        if (options.offline) return error.OfflineMode;

        for (registries) |reg| {
            if (!std.mem.eql(u8, reg.resolver, "moonstone")) continue;
            const res = moonstone_resolver.resolve_remote(self.allocator, self.io, pkg_name, constraint, reg.url, reg.token, options, environ_map) catch |err| {
                if (err == error.PackageNotFound) continue;
                return err;
            };

            const art = res.desc.artifact[res.artifact_idx];
            return candidate_mod.Candidate{
                .name = try self.allocator.dupe(u8, res.desc.package.name),
                .version = try self.allocator.dupe(u8, res.desc.package.version),
                .kind = res.desc.package.kind,
                .artifact_hash = try self.allocator.dupe(u8, art.hash),
                .runtime = try self.allocator.dupe(u8, art.runtime),
                .runtime_artifact_hash = try self.allocator.dupe(u8, art.runtime_artifact_hash),
                .lua_abi = try self.allocator.dupe(u8, art.lua_abi),
                .lua_api = try self.allocator.dupe(u8, art.lua_api),
                .origin = .{
                    .moonstone_registry = .{
                        .url = try self.allocator.dupe(u8, reg.url),
                        .token = if (reg.token) |t| try self.allocator.dupe(u8, t) else null,
                        .descriptor_path = try self.allocator.dupe(u8, res.descriptor_path),
                        .artifact_idx = res.artifact_idx,
                    },
                },
                .remote_desc = res.desc,
                .registry_name = try self.allocator.dupe(u8, reg.name),
                .registry_url = try self.allocator.dupe(u8, reg.url),
                .registry_token = if (reg.token) |t| try self.allocator.dupe(u8, t) else null,
                .descriptor_path = try self.allocator.dupe(u8, res.descriptor_path),
                .artifact_idx = res.artifact_idx,
                .location = .remote,
            };
        }

        return error.PackageNotFound;
    }

    fn storeCandidateDependenciesValid(
        allocator: std.mem.Allocator,
        io: std.Io,
        cand_path: []const u8,
        registries: []const registry.ResolvedRegistry,
    ) !bool {
        const manifest_path = try std.fs.path.join(allocator, &.{ cand_path, "manifest.toml" });
        defer allocator.free(manifest_path);
        const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer allocator.free(content);

        var sm = manifest.StoreManifest.parse(allocator, content) catch return false;
        defer sm.deinit(allocator);
        if (!sm.hasCompleteDependencies() and std.mem.eql(u8, sm.origin.resolver, "moonstone")) return false;

        for (sm.dependencies) |dep| {
            const raw_spec = try dep.toSpecString(allocator);
            defer allocator.free(raw_spec);
            const spec = try @import("../domain/package_spec.zig").parsePackageSpec(allocator, raw_spec);
            defer spec.deinit(allocator);

            if (spec.registry) |identity| {
                if (std.mem.eql(u8, identity, "moonstone") or std.mem.eql(u8, identity, "rocks")) continue;
                var found = false;
                for (registries) |reg| {
                    if (std.mem.eql(u8, reg.name, identity)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            }
        }
        return true;
    }

    /// Check the local artifact store for a compatible candidate.
    /// Returns null if no compatible artifact is found.
    pub fn tryResolveFromStore(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        kind: CoordinatorKind,
        index: driver_mod.StoreDriver,
        options: options_mod.ResolveOptions,
        registries: []const registry.ResolvedRegistry,
        requested_registry: ?[]const u8,
    ) !?candidate_mod.Candidate {
        const resolver_str: ?[]const u8 = switch (kind) {
            .moonstone => "moonstone",
            .rocks => "rocks",
            .artifact => null,
            else => return null, // path and link skip store
        };

        var query = driver_mod.ArtifactQuery{
            .name = pkg_name,
            .case_insensitive_name = kind == .rocks,
            .resolver = if (kind == .rocks) resolver_str else null,
            .target = options.target orelse platform_target.hostTargetLiteral(),
        };
        var candidates = try index.findCandidates(query);
        if (candidates.len == 0 and kind == .moonstone and std.mem.startsWith(u8, pkg_name, "moonstone/")) {
            self.allocator.free(candidates);
            query.name = pkg_name["moonstone/".len..];
            candidates = try index.findCandidates(query);
        }
        defer {
            for (candidates) |*c| c.deinit(self.allocator);
            self.allocator.free(candidates);
        }

        var best_candidate: ?driver_mod.Candidate = null;
        var best_version: ?semver.Version = null;

        for (candidates) |cand| {
            if (resolver_str) |rs| {
                if (cand.resolver) |cr| {
                    if (cr.len == 0 and !std.mem.eql(u8, rs, "moonstone")) continue;
                    if (cr.len > 0 and !std.mem.eql(u8, cr, rs)) continue;
                } else if (!std.mem.eql(u8, rs, "moonstone")) {
                    continue;
                }
            }
            if (!registry.artifactFromRequestedRegistry(cand.registry, requested_registry, registries)) continue;
            const is_rocks = kind == .rocks or (if (cand.resolver) |cr| std.mem.eql(u8, cr, "rocks") else false);
            if (is_rocks) {
                if (!semver.matchesScheme(cand.version, constraint, .luarocks)) continue;
            } else {
                if (!semver.matches(cand.version, constraint)) continue;
            }

            // 2. ABI compatibility (if applicable)
            if (options.runtime) |active_abi| {
                if (cand.kind != .runtime) {
                    // If the candidate declares its own isolated runtime, it doesn't need to match the project runtime
                    const has_isolated_runtime = if (cand.runtime) |r| r.len > 0 else false;
                    if (!has_isolated_runtime) {
                        if (cand.lua_abi) |candidate_abi| {
                            if (!options_mod.runtimeAbiMatches(active_abi, candidate_abi)) continue;
                        }
                    }
                }
            }

            // For native artifacts, runtime_artifact_hash must match if specified
            if (cand.runtime_artifact_hash) |rah| {
                if (rah.len > 0) {
                    if (options.runtime_artifact_hash) |expected_rah| {
                        if (!std.mem.eql(u8, rah, expected_rah)) continue;
                    }
                }
            }

            // Verify the artifact path actually exists on disk
            std.Io.Dir.cwd().access(self.io, cand.path, .{}) catch |err| {
                if (err == error.FileNotFound) {
                    // Remove stale index entry so future lookups don't keep hitting it
                    index.delete_artifact(cand.artifact_hash) catch {};
                    continue;
                }
                return err;
            };

            const deps_valid = try storeCandidateDependenciesValid(self.allocator, self.io, cand.path, registries);
            if (!deps_valid) continue;

            const cand_version = if (is_rocks)
                semver.Version.parseLuaRocks(cand.version) catch continue
            else
                semver.Version.parse(cand.version) catch (semver.Version.parseLuaRocks(cand.version) catch continue);

            if (best_candidate == null) {
                best_candidate = cand;
                best_version = cand_version;
            } else {
                const cmp = if (is_rocks)
                    cand_version.compareLuaRocks(best_version.?)
                else
                    cand_version.compare(best_version.?);
                if (cmp > 0) {
                    best_candidate = cand;
                    best_version = cand_version;
                }
            }
        }

        if (best_candidate) |best| {
            const origin: candidate_mod.Origin = .{ .artifact_hash = try self.allocator.dupe(u8, best.artifact_hash) };

            return candidate_mod.Candidate{
                .name = try self.allocator.dupe(u8, best.name),
                .version = try self.allocator.dupe(u8, best.version),
                .kind = best.kind,
                .artifact_hash = try self.allocator.dupe(u8, best.artifact_hash),
                .lua_abi = if (best.lua_abi) |a| try self.allocator.dupe(u8, a) else null,
                .lua_api = if (best.lua_api) |a| try self.allocator.dupe(u8, a) else null,
                .runtime = if (best.runtime) |r| try self.allocator.dupe(u8, r) else null,
                .runtime_artifact_hash = if (best.runtime_artifact_hash) |h| try self.allocator.dupe(u8, h) else "",
                .local_path = try self.allocator.dupe(u8, best.path),
                .origin = origin,
                .location = .local_store,
            };
        }

        return null;
    }

    pub fn tryResolveFromLinks(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        index: driver_mod.StoreDriver,
        options: options_mod.ResolveOptions,
    ) !?candidate_mod.Candidate {
        const links_store_mod = @import("../store/links.zig");
        var ls = links_store_mod.LinkStore.init(@constCast(&index));
        const entries = try ls.findByName(pkg_name);
        defer {
            for (entries) |*e| {
                var mut_e = e.*;
                mut_e.deinit(self.allocator);
            }
            self.allocator.free(entries);
        }

        for (entries) |entry| {
            if (!semver.matches(entry.version, constraint)) continue;

            // Runtime ABI compatibility check
            if (options.runtime != null) {
                if (entry.kind != .runtime) {
                    // Links don't currently store lua_abi in the links table,
                    // but we could check the manifest if needed.
                    // For now assume live links are compatible if the user registered them.
                }
            }

            return candidate_mod.Candidate{
                .name = try self.allocator.dupe(u8, entry.name),
                .version = try self.allocator.dupe(u8, entry.version),
                .kind = entry.kind,
                .artifact_hash = try self.allocator.dupe(u8, "link"),
                .local_path = try self.allocator.dupe(u8, entry.path),
                .origin = .{ .link = try self.allocator.dupe(u8, entry.path) },
                .location = .local_store,
            };
        }

        return null;
    }

    pub fn resolveWithKind(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        index: driver_mod.StoreDriver,
        registries: []const registry.ResolvedRegistry,
        options: options_mod.ResolveOptions,
        kind: CoordinatorKind,
        environ_map: *std.process.Environ.Map,
        registry_identity: ?[]const u8,
    ) !candidate_mod.Candidate {
        // Check local store first for resolvers that can produce cached artifacts
        if (try self.tryResolveFromStore(pkg_name, constraint, kind, index, options, registries, registry_identity)) |cand| {
            return cand;
        }

        return switch (kind) {
            .moonstone => self.resolveFromRegistries(pkg_name, constraint, registries, options, environ_map),
            .rocks => rocks_resolver.resolve(self.allocator, self.io, pkg_name, constraint, options, environ_map, rocksBaseForIdentity(registries, registry_identity), registry_identity),
            .path => path_resolver.resolve(self.allocator, self.io, pkg_name, constraint, options),
            .link => link_resolver.resolve(self.allocator, self.io, pkg_name, constraint, index, options, environ_map),
            .artifact => artifact_resolver.resolve(self.allocator, self.io, pkg_name, constraint, index, options),
        };
    }

    fn rocksBaseForIdentity(registries: []const registry.ResolvedRegistry, identity: ?[]const u8) ?[]const u8 {
        const wanted = identity orelse "rocks";
        for (registries) |reg| {
            if (std.mem.eql(u8, reg.name, wanted) and std.mem.eql(u8, reg.resolver, "rocks")) return reg.url;
        }
        return null;
    }

    pub fn resolve_remote(
        self: Coordinator,
        pkg_name: []const u8,
        constraint: []const u8,
        registry_url: []const u8,
        token: ?[]const u8,
        options: options_mod.ResolveOptions,
        environ_map: *std.process.Environ.Map,
    ) !candidate_mod.RemoteResolveResult {
        return try moonstone_resolver.resolve_remote(self.allocator, self.io, pkg_name, constraint, registry_url, token, options, environ_map);
    }
};

// Legacy alias for compatibility during transition
pub const Resolver = Coordinator;

test "tryResolveFromStore selects maximal SemVer version" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;

    var driver = try driver_mod.StoreDriver.init(allocator, ":memory:");
    defer driver.deinit();

    // Create dummy directories for path access check
    try tmp.dir.createDirPath(io, "pkg_2_0_0");
    try tmp.dir.createDirPath(io, "pkg_10_0_0");
    const path_2_0 = try tmp.dir.realPathFileAlloc(io, "pkg_2_0_0", allocator);
    defer allocator.free(path_2_0);
    const path_10_0 = try tmp.dir.realPathFileAlloc(io, "pkg_10_0_0", allocator);
    defer allocator.free(path_10_0);

    // storeCandidateDependenciesValid requires a manifest.toml with a complete
    // dependency closure alongside every store candidate (matching real
    // materialized artifacts); write minimal ones for both versions here.
    const manifest_template =
        \\dependencies_complete = true
        \\
        \\[artifact]
        \\name = "mypkg"
        \\version = "{s}"
        \\kind = "lib"
        \\source_hash = "b3:src"
        \\recipe_hash = "b3:recipe"
        \\artifact_hash = "{s}"
        \\target = "any"
        \\
        \\[origin]
        \\resolver = "moonstone"
        \\
        \\[compat]
        \\runtime_version = "lua@5.4"
        \\lua_abi = "5.4"
        \\runtime_artifact_hash = ""
    ;
    const manifest_2_0 = try std.fmt.allocPrint(allocator, manifest_template, .{ "2.0.0", "b3:hash_2" });
    defer allocator.free(manifest_2_0);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_2_0_0/manifest.toml", .data = manifest_2_0 });
    const manifest_10_0 = try std.fmt.allocPrint(allocator, manifest_template, .{ "10.0.0", "b3:hash_10" });
    defer allocator.free(manifest_10_0);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_10_0_0/manifest.toml", .data = manifest_10_0 });

    // Insert 2.0.0 and 10.0.0
    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:hash_2", "mypkg", "2.0.0", "lib", "any", "5.4", "", path_2_0, "/tmp/2/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );
    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:hash_10", "mypkg", "10.0.0", "lib", "any", "5.4", "", path_10_0, "/tmp/10/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );

    const coordinator = Coordinator.init(allocator, io);
    var resolved = try coordinator.tryResolveFromStore("mypkg", ">=1.0.0", .moonstone, driver, .{}, &.{}, null);
    try std.testing.expect(resolved != null);
    defer if (resolved) |*c| c.deinit(allocator);

    try std.testing.expectEqualStrings("10.0.0", resolved.?.version);
}
