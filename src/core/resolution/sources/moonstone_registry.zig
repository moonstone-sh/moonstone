const std = @import("std");
const manifest = @import("../../domain/manifest.zig");
const registry = @import("../../registry/registry.zig");
const driver_mod = @import("../../store/driver.zig");
const semver = @import("../../domain/semver.zig");
const fs = @import("../../platform/fs.zig");
const platform_target = @import("../../platform/target.zig");
const options_mod = @import("../options.zig");
const candidate_mod = @import("../candidate.zig");

// Offline clients may read local file registries. RegistryClient uses the
// root to select its transport, including for index, descriptor and blob reads.
pub fn offlineRegistry(url: []const u8) bool {
    const prefix = "file:///";
    if (!std.mem.startsWith(u8, url, prefix)) return false;
    const path = url[prefix.len..];
    return path.len != 0 and path[0] != '/' and path[0] != '\\' and
        !std.ascii.startsWithIgnoreCase(path, "%2f") and !std.ascii.startsWithIgnoreCase(path, "%5c");
}

fn localBlob(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, ':') == null and
        !std.mem.startsWith(u8, path, "//") and !std.mem.startsWith(u8, path, "\\");
}

pub fn checkOfflineBlobs(desc: manifest.RemotePackageDescriptor, art: manifest.RemoteArtifact) !void {
    if (!localBlob(art.url) or !localBlob(art.source_url)) return error.OfflineMode;
    if (desc.source) |source| {
        if (source.url) |url| if (!localBlob(url)) return error.OfflineMode;
    }
}

test "offline resolution excludes network registries and file authorities" {
    try std.testing.expect(offlineRegistry("file:///tmp/local%20registry"));
    try std.testing.expect(offlineRegistry("file:///C:/registry"));
    try std.testing.expect(!offlineRegistry("file://server/share"));
    try std.testing.expect(!offlineRegistry("file:////server/share"));
    try std.testing.expect(!offlineRegistry("https://registry.example"));
    try std.testing.expect(!offlineRegistry("http://localhost"));
    try std.testing.expect(!offlineRegistry("file:///%2fserver/share"));
    try std.testing.expect(localBlob("../../blobs/b3/aa/fixture.tar.gz"));
    try std.testing.expect(!localBlob("https://registry.example/blob"));
    try std.testing.expect(!localBlob("//server/share/blob"));
    try std.testing.expect(!localBlob("\\\\server\\share\\blob"));
}

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg_name: []const u8,
    version_range: []const u8,
    index: driver_mod.StoreDriver,
    registries: []const registry.ResolvedRegistry,
    options: options_mod.ResolveOptions,
    env: ?*std.process.Environ.Map,
) !candidate_mod.ResolvedArtifact {
    // Coordinator handles local store check before calling this function.
    _ = index;
    for (registries) |reg| {
        if (options.offline and !offlineRegistry(reg.url)) continue;
        if (!std.mem.eql(u8, reg.resolver, "moonstone")) continue;
        if (resolve_remote(allocator, io, pkg_name, version_range, reg.url, reg.token, options, env)) |res| {
            const art = res.desc.artifact[res.artifact_idx];
            return candidate_mod.Candidate{
                .name = try allocator.dupe(u8, res.desc.package.name),
                .version = try allocator.dupe(u8, res.desc.package.version),
                .kind = res.desc.package.kind,
                .artifact_hash = try allocator.dupe(u8, art.hash),
                .runtime = try allocator.dupe(u8, art.runtime),
                .runtime_artifact_hash = try allocator.dupe(u8, art.runtime_artifact_hash),
                .lua_abi = try allocator.dupe(u8, art.lua_abi),
                .lua_api = try allocator.dupe(u8, art.lua_api),
                .origin = .{
                    .moonstone_registry = .{
                        .url = try allocator.dupe(u8, reg.url),
                        .token = if (reg.token) |t| try allocator.dupe(u8, t) else null,
                        .descriptor_path = try allocator.dupe(u8, res.descriptor_path),
                        .artifact_idx = res.artifact_idx,
                    },
                },
                .remote_desc = res.desc,
                .registry_url = try allocator.dupe(u8, reg.url),
                .registry_token = if (reg.token) |t| try allocator.dupe(u8, t) else null,
                .descriptor_path = try allocator.dupe(u8, res.descriptor_path),
                .artifact_idx = res.artifact_idx,
            };
        } else |err| {
            if (err == error.PackageNotFound) continue;

            continue;
        }
    }

    return error.NoCompatibleCandidateFound;
}

pub fn resolve_remote(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg_name: []const u8,
    version_range: []const u8,
    registry_url: []const u8,
    token: ?[]const u8,
    options: options_mod.ResolveOptions,
    env: ?*std.process.Environ.Map,
) !candidate_mod.RemoteResolveResult {
    if (options.offline and !offlineRegistry(registry_url)) return error.PackageNotFound;

    var client = registry.RegistryClient.init(allocator, io, registry_url, token, env);
    client.on_event = options.on_event;
    client.on_event_context = options.on_event_context;
    defer client.deinit();

    const host = options.target orelse try get_host_target(allocator);
    defer if (options.target == null) allocator.free(host);

    // Try compact SQLite index first
    const cache_dir = if (env) |e| @import("../../platform/env.zig").get_cache_dir(allocator, e) catch null else null;
    defer if (cache_dir) |cd| allocator.free(cd);

    if (cache_dir) |cd| {
        const compact_versions = client.find_package_versions(cd, pkg_name) catch |err| blk: {
            if (err == error.Canceled or err == error.Cancelled) return err;
            if (err == error.CompactStoreIndexHashMismatch or err == error.ZstdDecompressionFailed or err == error.CompactStoreIndexContentHashMismatch) return err;
            break :blk @as([]registry.RegistryClient.CompactPackageVersion, &.{});
        };
        defer {
            for (compact_versions) |cv| {
                allocator.free(cv.version);
                allocator.free(cv.descriptor);
            }
            allocator.free(compact_versions);
        }

        if (compact_versions.len > 0) {
            var candidates = std.ArrayList(CandidateEntry).empty;
            defer candidates.deinit(allocator);
            for (compact_versions) |cv| {
                try candidates.append(allocator, .{ .version = cv.version, .descriptor = cv.descriptor });
            }
            if (try resolveFromCandidates(allocator, &client, candidates.items, version_range, options, host)) |result| return result;
        }
    }

    // Fall back to TOML index
    const idx = try client.fetch_index();
    defer idx.deinit(allocator);

    if (try resolveFromIndex(allocator, &client, idx, pkg_name, version_range, options, host)) |result| return result;
    if (try client.fetch_private_index()) |private_idx| {
        defer private_idx.deinit(allocator);
        if (try resolveFromIndex(allocator, &client, private_idx, pkg_name, version_range, options, host)) |result| return result;
    }

    return error.PackageNotFound;
}

const CandidateEntry = struct {
    version: []const u8,
    descriptor: []const u8,
};

fn resolveFromCandidates(
    allocator: std.mem.Allocator,
    client: *registry.RegistryClient,
    entries: []const CandidateEntry,
    version_range: []const u8,
    options: options_mod.ResolveOptions,
    host: []const u8,
) !?candidate_mod.RemoteResolveResult {
    const Candidate = struct {
        version: semver.Version,
        descriptor: []const u8,
    };

    var candidates = std.ArrayList(Candidate).empty;
    defer {
        for (candidates.items) |c| c.version.deinit(allocator);
        candidates.deinit(allocator);
    }

    for (entries) |entry| {
        if (matches(entry.version, version_range)) {
            try candidates.append(allocator, .{
                .version = try semver.Version.parse(entry.version),
                .descriptor = entry.descriptor,
            });
        }
    }

    if (candidates.items.len == 0) return null;

    // Sort descending (highest version first)
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn lessThan(_: void, a: Candidate, b: Candidate) bool {
            return a.version.compare(b.version) > 0;
        }
    }.lessThan);

    for (candidates.items) |c| {
        var desc = try client.fetch_descriptor(c.descriptor);
        errdefer desc.deinit(allocator);

        // 1. Try prebuilt match
        for (desc.artifact, 0..) |art, i| {
            if (artifactMatchesRuntimeAbi(desc.package.kind, art, options) and (std.mem.eql(u8, art.target, host) or std.mem.eql(u8, art.target, "any") or std.mem.eql(u8, art.target, "native"))) {
                if (options.offline) try checkOfflineBlobs(desc, art);
                const dp = try allocator.dupe(u8, c.descriptor);
                return candidate_mod.RemoteResolveResult{ .desc = desc, .artifact_idx = i, .descriptor_path = dp };
            }
        }

        // 2. Try source fallback
        for (desc.artifact, 0..) |art, i| {
            if (artifactMatchesRuntimeAbi(desc.package.kind, art, options) and std.mem.eql(u8, art.target, "source")) {
                if (options.offline) try checkOfflineBlobs(desc, art);
                const dp = try allocator.dupe(u8, c.descriptor);
                return candidate_mod.RemoteResolveResult{ .desc = desc, .artifact_idx = i, .descriptor_path = dp };
            }
        }
        desc.deinit(allocator);
    }

    return null;
}

fn resolveFromIndex(allocator: std.mem.Allocator, client: *registry.RegistryClient, idx: manifest.RemotePackageStoreIndex, pkg_name: []const u8, version_range: []const u8, options: options_mod.ResolveOptions, host: []const u8) !?candidate_mod.RemoteResolveResult {
    var entries = std.ArrayList(CandidateEntry).empty;
    defer entries.deinit(allocator);

    for (idx.package) |pkg| {
        if (packageNamesMatch(pkg.name, pkg_name)) {
            try entries.append(allocator, .{
                .version = pkg.version,
                .descriptor = pkg.descriptor,
            });
        }
    }

    return try resolveFromCandidates(allocator, client, entries.items, version_range, options, host);
}

fn packageNamesMatch(index_name: []const u8, requested_name: []const u8) bool {
    if (std.mem.eql(u8, index_name, requested_name)) return true;

    const canonical_req = if (std.mem.eql(u8, requested_name, "lua")) @as([]const u8, "moonstone/lua") else if (std.mem.eql(u8, requested_name, "luajit")) @as([]const u8, "moonstone/luajit") else if (std.mem.eql(u8, requested_name, "love")) @as([]const u8, "moonstone/love") else requested_name;

    const canonical_idx = if (std.mem.eql(u8, index_name, "lua")) @as([]const u8, "moonstone/lua") else if (std.mem.eql(u8, index_name, "luajit")) @as([]const u8, "moonstone/luajit") else if (std.mem.eql(u8, index_name, "love")) @as([]const u8, "moonstone/love") else index_name;

    return std.mem.eql(u8, canonical_idx, canonical_req);
}

fn matches(version: []const u8, range: []const u8) bool {
    return semver.matches(version, range);
}

fn artifactMatchesRuntimeAbi(kind: manifest.Kind, art: manifest.RemoteArtifact, options: options_mod.ResolveOptions) bool {
    if (kind == .runtime) return true;

    // If the artifact declares its own isolated runtime, it doesn't need to match the project runtime
    if (isResolvableRuntimeSpec(art.runtime)) return true;

    if (options.runtime) |active_abi| {
        return options_mod.runtimeAbiMatches(active_abi, art.lua_abi);
    }
    return true;
}

fn isResolvableRuntimeSpec(runtime_spec: []const u8) bool {
    if (runtime_spec.len == 0) return false;
    if (std.mem.eql(u8, runtime_spec, "lua@unknown")) return false;
    if (std.mem.startsWith(u8, runtime_spec, "table:")) return false;
    if (std.mem.indexOfScalar(u8, runtime_spec, '@')) |at| return at > 0 and at + 1 < runtime_spec.len;
    return true;
}

fn get_host_target(allocator: std.mem.Allocator) ![]const u8 {
    return platform_target.hostTarget(allocator);
}
