const std = @import("std");
const manifest = @import("../domain/manifest.zig");
pub const resolver = @import("../resolution/root.zig");
const fs = @import("../platform/fs.zig");
const http = @import("../platform/http.zig");
const driver_mod = @import("../store/driver.zig");
const profiler = @import("../diagnostics/profiler.zig");
const manifest_cache_mod = @import("../cache/manifest_cache.zig");
const archive = @import("../archive/root.zig");

var registry_payload_cache: std.StringHashMapUnmanaged([]u8) = .empty;
// Registry clients are created per materialization worker, but payloads are
// cached process-wide. Protect the shared map; network/file reads deliberately
// happen outside this lock, so concurrent cache misses may duplicate a fetch
// but never mutate the hash map concurrently.
var registry_payload_cache_mutex: std.Io.Mutex = .init;
var compact_index_staging_counter: std.atomic.Value(u64) = .init(0);

/// Joins a remote registry root and its relative resource path. This is
/// deliberately separate from std.fs.path.join: URLs always use `/`, including
/// when the Moonstone executable runs on Windows.
fn joinRemoteUrl(allocator: std.mem.Allocator, root: []const u8, sub_path: []const u8) ![]u8 {
    const clean_root = std.mem.trimEnd(u8, root, "/");
    const clean_sub_path = std.mem.trimStart(u8, sub_path, "/");
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ clean_root, clean_sub_path });
}

/// Resolved registry entry ready for use by the client.
/// Whether a stored artifact may satisfy a dependency that names its
/// registry (`registry = "moonstone"` in moonstone.toml, or `name:pkg`).
/// `recorded` is the registry URL the artifact was fetched from (`[origin]
/// registry` in its store manifest). When the named registry is a configured
/// Moonstone registry, an artifact recorded from another URL is skipped: a
/// version published to a local test registry (`moon registry --file ...
/// publish`) must not satisfy a dependency on the real one. Artifacts with no
/// recorded registry (other origins, or stored before Moonstone 0.11.4), and
/// dependencies that name no registry, keep the store-first behavior.
pub fn artifactFromRequestedRegistry(
    recorded: ?[]const u8,
    requested: ?[]const u8,
    registries: []const ResolvedRegistry,
) bool {
    const url = recorded orelse return true;
    if (url.len == 0) return true;
    const name = requested orelse return true;
    for (registries) |reg| {
        if (!std.mem.eql(u8, reg.resolver, "moonstone")) continue;
        if (!std.mem.eql(u8, reg.name, name)) continue;
        return std.mem.eql(u8, std.mem.trimEnd(u8, reg.url, "/"), std.mem.trimEnd(u8, url, "/"));
    }
    return true;
}

test "artifactFromRequestedRegistry keeps artifacts to the named registry" {
    const regs = [_]ResolvedRegistry{
        .{ .name = "moonstone", .resolver = "moonstone", .url = "https://registry.moonstone.sh/", .token = null, .priority = 0 },
        .{ .name = "scratch", .resolver = "moonstone", .url = "file:///tmp/scratch", .token = null, .priority = 1 },
    };
    try std.testing.expect(artifactFromRequestedRegistry(null, "moonstone", &regs));
    try std.testing.expect(artifactFromRequestedRegistry("", "moonstone", &regs));
    try std.testing.expect(artifactFromRequestedRegistry("https://registry.moonstone.sh", "moonstone", &regs));
    try std.testing.expect(!artifactFromRequestedRegistry("file:///tmp/scratch", "moonstone", &regs));
    try std.testing.expect(artifactFromRequestedRegistry("file:///tmp/scratch", "scratch", &regs));
    // No registry named, or one that is not configured: store-first as before.
    try std.testing.expect(artifactFromRequestedRegistry("file:///tmp/scratch", null, &regs));
    try std.testing.expect(artifactFromRequestedRegistry("file:///tmp/scratch", "elsewhere", &regs));
}

pub const ResolvedRegistry = struct {
    name: []const u8,
    resolver: []const u8,
    url: []const u8,
    token: ?[]const u8,
    priority: i32,

    pub fn deinit(self: ResolvedRegistry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.resolver);
        allocator.free(self.url);
        if (self.token) |t| allocator.free(t);
    }
};

/// Free memory returned by a registry resolver.
pub fn deinitResolved(slice: []ResolvedRegistry, allocator: std.mem.Allocator) void {
    for (slice) |*r| r.deinit(allocator);
    allocator.free(slice);
}

// SQLite support for compact index queries
const c = driver_mod.c;

pub const RuntimeEntry = struct {
    name: []const u8,
    version: []const u8,
};

pub const RegistryClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http_client: ?std.http.Client,
    registry_root: []const u8,
    is_remote: bool,
    token: ?[]const u8 = null,
    meta: ?manifest.RegistryRoot = null,
    env: ?*std.process.Environ.Map = null,
    on_event: ?resolver.ResolveCallback = null,
    on_event_context: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root: []const u8, token: ?[]const u8, env: ?*std.process.Environ.Map) RegistryClient {
        const is_remote = std.mem.startsWith(u8, root, "http");
        return .{
            .allocator = allocator,
            .io = io,
            .http_client = if (is_remote) std.http.Client{
                .allocator = allocator,
                .io = io,
            } else null,
            .registry_root = root,
            .is_remote = is_remote,
            .token = token,
            .env = env,
        };
    }

    pub fn deinit(self: *RegistryClient) void {
        if (self.http_client) |*client| {
            client.deinit();
            self.http_client = null;
        }
    }

    pub fn ensure_meta(self: *RegistryClient) !void {
        if (self.meta != null) return;
        const content = try self.read_file_from_registry("registry.toml");
        defer self.allocator.free(content);
        self.meta = try manifest.RegistryRoot.parse(self.allocator, content);

        if (!std.mem.eql(u8, self.meta.?.registry.protocol, "moonstone.registry.v0")) {
            return error.UnsupportedRegistryProtocol;
        }
    }

    pub fn fetch_index(self: *RegistryClient) !manifest.RemotePackageStoreIndex {
        try self.ensure_meta();
        const index_sub_path = self.meta.?.index.url;
        const content = blk: {
            if (try self.read_cached_manifest_index(index_sub_path, false)) |cached| {
                if (try self.index_hash_matches(cached)) break :blk cached;
                self.allocator.free(cached);
            }
            self.emit_metadata_sync_started("Syncing Moonstone registry");
            const fetched = try self.read_file_from_registry(index_sub_path);
            self.write_cached_manifest_index(index_sub_path, false, fetched);
            self.emit_metadata_sync_done("Moonstone registry synced");
            break :blk fetched;
        };
        defer self.allocator.free(content);

        // Verify index hash for v0
        var hash_buf: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(content, &hash_buf, .{});
        const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
        const actual_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
        defer self.allocator.free(actual_hash);

        if (!std.mem.eql(u8, actual_hash, self.meta.?.index.hash)) {
            return error.StoreIndexHashMismatch;
        }

        return try manifest.RemotePackageStoreIndex.parse(self.allocator, content);
    }

    pub fn fetch_private_index(self: *RegistryClient) !?manifest.RemotePackageStoreIndex {
        if (self.token == null or !self.is_remote) return null;
        const content = blk: {
            if (try self.read_cached_manifest_index("private/index.toml", true)) |cached| break :blk cached;
            self.emit_metadata_sync_started("Syncing Moonstone registry");
            const fetched = self.read_file_from_registry("private/index.toml") catch return null;
            self.write_cached_manifest_index("private/index.toml", true, fetched);
            self.emit_metadata_sync_done("Moonstone registry synced");
            break :blk fetched;
        };
        defer self.allocator.free(content);
        return try manifest.RemotePackageStoreIndex.parse(self.allocator, content);
    }

    fn index_hash_matches(self: *RegistryClient, content: []const u8) !bool {
        var hash_buf: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(content, &hash_buf, .{});
        const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
        const actual_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
        defer self.allocator.free(actual_hash);
        return std.mem.eql(u8, actual_hash, self.meta.?.index.hash);
    }

    fn emit_metadata_sync_started(self: *RegistryClient, label: []const u8) void {
        if (self.on_event) |cb| cb(self.on_event_context, .{ .metadata_sync_started = label });
    }

    fn emit_metadata_sync_done(self: *RegistryClient, label: []const u8) void {
        if (self.on_event) |cb| cb(self.on_event_context, .{ .metadata_sync_done = label });
    }

    fn registry_cache_key(self: *RegistryClient, sub_path: []const u8, private: bool) !manifest_cache_mod.CacheKey {
        const name = if (private) blk: {
            const token = self.token orelse "";
            var hash_buf: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(token, &hash_buf, .{});
            const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
            break :blk try std.fmt.allocPrint(self.allocator, "private-{s}", .{actual_hex[0..16]});
        } else try self.allocator.dupe(u8, sub_path);
        return .{ .source = .registry, .scope = self.registry_root, .name = name, .extension = "toml" };
    }

    fn read_cached_manifest_index(self: *RegistryClient, sub_path: []const u8, private: bool) !?[]u8 {
        if (!self.is_remote) return null;
        var temp_env = std.process.Environ.Map.init(self.allocator);
        defer temp_env.deinit();
        const env_to_use = self.env orelse &temp_env;
        const paths = try fs.resolve_moonstone(self.allocator, env_to_use, self.io);
        defer {
            var p = paths;
            p.deinit(self.allocator);
        }
        const cfg = manifest_cache_mod.getConfig(self.allocator, env_to_use, self.io);
        var cache = try manifest_cache_mod.ManifestCache.init(self.allocator, self.io, paths, cfg);
        defer cache.deinit();
        const key = try self.registry_cache_key(sub_path, private);
        defer self.allocator.free(key.name);
        return try cache.readFresh(key);
    }

    fn write_cached_manifest_index(self: *RegistryClient, sub_path: []const u8, private: bool, content: []const u8) void {
        if (!self.is_remote) return;
        var temp_env = std.process.Environ.Map.init(self.allocator);
        defer temp_env.deinit();
        const env_to_use = self.env orelse &temp_env;
        const paths = fs.resolve_moonstone(self.allocator, env_to_use, self.io) catch return;
        defer {
            var p = paths;
            p.deinit(self.allocator);
        }
        const cfg = manifest_cache_mod.getConfig(self.allocator, env_to_use, self.io);
        var cache = manifest_cache_mod.ManifestCache.init(self.allocator, self.io, paths, cfg) catch return;
        defer cache.deinit();
        const key = self.registry_cache_key(sub_path, private) catch return;
        defer self.allocator.free(key.name);
        const url = if (std.mem.startsWith(u8, sub_path, "http"))
            self.allocator.dupe(u8, sub_path) catch return
        else
            joinRemoteUrl(self.allocator, self.registry_root, sub_path) catch return;
        defer self.allocator.free(url);
        cache.write(key, url, content) catch {};
    }

    pub const CompactPackageVersion = struct { version: []const u8, descriptor: []const u8 };

    /// Query the compact SQLite index for all versions of a package.
    /// Returns a slice of version/descriptor pairs.
    /// Caller must call deinit on each entry and allocator.free on the slice.
    pub fn find_package_versions(self: *RegistryClient, cache_dir: []const u8, pkg_name: []const u8) ![]CompactPackageVersion {
        const sqlite_path = self.fetch_compact_index(cache_dir) catch |err| {
            if (err == error.Canceled or err == error.Cancelled or err == error.HttpIdleTimeout) return err;
            if (err == error.CompactStoreIndexHashMismatch or err == error.ZstdDecompressionFailed or err == error.CompactStoreIndexContentHashMismatch) return err;
            return @as([]CompactPackageVersion, &.{});
        } orelse return @as([]CompactPackageVersion, &.{});
        defer self.allocator.free(sqlite_path);

        const sqlite_path_z = try self.allocator.dupeZ(u8, sqlite_path);
        defer self.allocator.free(sqlite_path_z);
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open(sqlite_path_z, &db) != c.SQLITE_OK) {
            return error.SQLiteOpenError;
        }
        defer _ = c.sqlite3_close(db);

        const sql = "SELECT version, descriptor FROM packages WHERE name = ?;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_bind_text(stmt, 1, pkg_name.ptr, @intCast(pkg_name.len), driver_mod.moonstone_sqlite_transient_ptr);

        var list = std.ArrayList(CompactPackageVersion).empty;
        errdefer {
            for (list.items) |item| {
                self.allocator.free(item.version);
                self.allocator.free(item.descriptor);
            }
            list.deinit(self.allocator);
        }

        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
            const descriptor = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
            try list.append(self.allocator, .{ .version = version, .descriptor = descriptor });
        }
        return try list.toOwnedSlice(self.allocator);
    }

    /// Download and decompress the compact SQLite index if available.
    /// Returns the absolute path to the decompressed index.sqlite, or null if compact index is not offered.
    /// The caller owns the returned path memory.
    pub fn fetch_compact_index(self: *RegistryClient, cache_dir: []const u8) !?[]const u8 {
        try self.ensure_meta();
        const compact = self.meta.?.index.compact orelse return null;

        // Build per-registry cache path
        const reg_cache = try std.fs.path.join(self.allocator, &.{ cache_dir, "registries", self.meta.?.registry.id });
        defer self.allocator.free(reg_cache);
        try std.Io.Dir.cwd().createDirPath(self.io, reg_cache);

        const final_sqlite = try std.fs.path.join(self.allocator, &.{ reg_cache, "index.sqlite" });
        const staging_id = compact_index_staging_counter.fetchAdd(1, .monotonic);
        const tmp_zst_name = try std.fmt.allocPrint(self.allocator, ".index.sqlite.{d}-{d}.zst.tmp", .{
            std.Thread.getCurrentId(),
            staging_id,
        });
        defer self.allocator.free(tmp_zst_name);
        const tmp_sqlite_name = try std.fmt.allocPrint(self.allocator, ".index.sqlite.{d}-{d}.tmp", .{
            std.Thread.getCurrentId(),
            staging_id,
        });
        defer self.allocator.free(tmp_sqlite_name);
        const tmp_zst = try std.fs.path.join(self.allocator, &.{ reg_cache, tmp_zst_name });
        const tmp_sqlite = try std.fs.path.join(self.allocator, &.{ reg_cache, tmp_sqlite_name });
        defer self.allocator.free(tmp_zst);
        defer self.allocator.free(tmp_sqlite);
        defer std.Io.Dir.cwd().deleteFile(self.io, tmp_zst) catch {};
        defer std.Io.Dir.cwd().deleteFile(self.io, tmp_sqlite) catch {};

        // 1. Download compressed index
        const zst_bytes = try self.read_file_from_registry(compact.url);
        defer self.allocator.free(zst_bytes);

        // 2. Verify compressed hash
        var hash_buf: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(zst_bytes, &hash_buf, .{});
        const actual_hex = std.fmt.bytesToHex(hash_buf, .lower);
        const actual_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&actual_hex});
        defer self.allocator.free(actual_hash);

        if (!std.mem.eql(u8, actual_hash, compact.compressed_hash)) {
            return error.CompactStoreIndexHashMismatch;
        }

        // 3. Write temp zst file
        const zst_file = try std.Io.Dir.cwd().createFile(self.io, tmp_zst, .{});
        try zst_file.writeStreamingAll(self.io, zst_bytes);
        zst_file.close(self.io);

        // 4. Decompress with zstd via archive backend
        try archive.decompressZstdFile(self.allocator, self.io, tmp_zst, tmp_sqlite);

        // 5. Verify content hash
        const sqlite_content = try std.Io.Dir.cwd().readFileAlloc(self.io, tmp_sqlite, self.allocator, std.Io.Limit.limited(100 * 1024 * 1024));
        defer self.allocator.free(sqlite_content);

        var content_hash_buf: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(sqlite_content, &content_hash_buf, .{});
        const content_hex = std.fmt.bytesToHex(content_hash_buf, .lower);
        const actual_content_hash = try std.fmt.allocPrint(self.allocator, "b3:{s}", .{&content_hex});
        defer self.allocator.free(actual_content_hash);

        if (!std.mem.eql(u8, actual_content_hash, compact.content_hash)) {
            return error.CompactStoreIndexContentHashMismatch;
        }

        // 6. Atomic replace
        try std.Io.Dir.renameAbsolute(tmp_sqlite, final_sqlite, self.io);

        return final_sqlite;
    }

    pub fn fetch_descriptor(self: *RegistryClient, descriptor_path: []const u8) !manifest.RemotePackageDescriptor {
        const content = self.read_file_from_registry(descriptor_path) catch |err| {
            return err;
        };
        defer self.allocator.free(content);
        return try manifest.RemotePackageDescriptor.parse(self.allocator, content);
    }

    pub fn list_runtimes(self: *RegistryClient, cache_dir: []const u8) ![]RuntimeEntry {
        const sqlite_path = self.fetch_compact_index(cache_dir) catch null;
        if (sqlite_path) |sp| {
            defer self.allocator.free(sp);
            const sqlite_path_z = try self.allocator.dupeZ(u8, sp);
            defer self.allocator.free(sqlite_path_z);
            var db: ?*c.sqlite3 = null;
            if (c.sqlite3_open(sqlite_path_z, &db) != c.SQLITE_OK) {
                return error.SQLiteOpenError;
            }
            defer _ = c.sqlite3_close(db);

            const sql = "SELECT name, version FROM packages WHERE kind = 'runtime' ORDER BY name, version DESC;";
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
            defer _ = c.sqlite3_finalize(stmt);

            var list = std.ArrayList(RuntimeEntry).empty;
            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                try list.append(self.allocator, .{
                    .name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0))),
                    .version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1))),
                });
            }
            return list.toOwnedSlice(self.allocator);
        }

        // Fallback to TOML index
        const idx = try self.fetch_index();
        var list = std.ArrayList(RuntimeEntry).empty;
        for (idx.package) |pkg| {
            if (pkg.kind == .runtime) {
                try list.append(self.allocator, .{
                    .name = try self.allocator.dupe(u8, pkg.name),
                    .version = try self.allocator.dupe(u8, pkg.version),
                });
            }
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn fetch_blob(self: *RegistryClient, descriptor_path: []const u8, blob_rel_url: []const u8) ![]u8 {
        const is_relative_to_desc = std.mem.startsWith(u8, blob_rel_url, "../") or std.mem.startsWith(u8, blob_rel_url, "./");

        if (!self.is_remote and is_relative_to_desc) {
            const final_root = try localRegistryPath(self.allocator, self.registry_root);
            defer self.allocator.free(final_root);

            const descriptor_abs = try std.fs.path.resolve(self.allocator, &.{ final_root, descriptor_path });
            defer self.allocator.free(descriptor_abs);
            const descriptor_abs_dir = std.fs.path.dirname(descriptor_abs) orelse final_root;
            const blob_abs = try std.fs.path.resolve(self.allocator, &.{ descriptor_abs_dir, blob_rel_url });
            defer self.allocator.free(blob_abs);

            return std.Io.Dir.cwd().readFileAlloc(self.io, blob_abs, self.allocator, std.Io.Limit.limited(50 * 1024 * 1024)) catch |err| {
                return err;
            };
        }

        return try self.read_file_from_registry(blob_rel_url);
    }

    fn read_file_from_registry(self: *RegistryClient, sub_path: []const u8) ![]u8 {
        const cache_key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ self.registry_root, sub_path });
        defer self.allocator.free(cache_key);
        if (try self.cached_payload(cache_key)) |cached| {
            profiler.mark("registry.payload.cache_hit");
            return cached;
        }

        const span = profiler.now();
        if (self.is_remote) {
            // Check if sub_path is already an absolute URL
            if (std.mem.startsWith(u8, sub_path, "http")) {
                const content = try self.get_url(sub_path);
                errdefer self.allocator.free(content);
                try self.cache_payload(cache_key, content);
                profiler.span("registry.payload.fetch", span);
                return content;
            }
            const url = try joinRemoteUrl(self.allocator, self.registry_root, sub_path);
            defer self.allocator.free(url);
            const content = try self.get_url(url);
            errdefer self.allocator.free(content);
            try self.cache_payload(cache_key, content);
            profiler.span("registry.payload.fetch", span);
            return content;
        } else {
            const final_root = try localRegistryPath(self.allocator, self.registry_root);
            defer self.allocator.free(final_root);

            // Resolve the path to clean up any '..' components, RELATIVE to registry root
            var path_parts = [_][]const u8{ final_root, sub_path };
            const full_path = try std.fs.path.resolve(self.allocator, &path_parts);
            defer self.allocator.free(full_path);

            const content = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, std.Io.Limit.limited(50 * 1024 * 1024)) catch |err| {
                return err;
            };
            errdefer self.allocator.free(content);
            try self.cache_payload(cache_key, content);
            profiler.span("registry.payload.read", span);
            return content;
        }
    }

    fn cached_payload(self: *RegistryClient, cache_key: []const u8) !?[]u8 {
        registry_payload_cache_mutex.lockUncancelable(self.io);
        defer registry_payload_cache_mutex.unlock(self.io);
        const cached = registry_payload_cache.get(cache_key) orelse return null;
        return try self.allocator.dupe(u8, cached);
    }

    fn cache_payload(self: *RegistryClient, cache_key: []const u8, content: []const u8) !void {
        registry_payload_cache_mutex.lockUncancelable(self.io);
        defer registry_payload_cache_mutex.unlock(self.io);
        if (registry_payload_cache.contains(cache_key)) return;
        try registry_payload_cache.put(
            self.allocator,
            try self.allocator.dupe(u8, cache_key),
            try self.allocator.dupe(u8, content),
        );
    }

    const ProgressAdapterCtx = struct {
        url: []const u8,
        on_event: resolver.ResolveCallback,
        on_event_context: ?*anyopaque,
    };

    fn progress_adapter(ctx_ptr: ?*anyopaque, downloaded: usize, total: ?usize) void {
        const ctx: *ProgressAdapterCtx = @ptrCast(@alignCast(ctx_ptr orelse return));
        ctx.on_event(ctx.on_event_context, .{ .download_progress = .{
            .url = ctx.url,
            .pkg_name = null,
            .downloaded_bytes = downloaded,
            .total_bytes = total,
        } });
    }

    fn get_url_single(self: *RegistryClient, url: []const u8, timeout_ms: u32) ![]u8 {
        const client = &(self.http_client orelse return error.HttpClientNotInitialized);

        var extra_headers = std.ArrayList(std.http.Header).empty;
        defer extra_headers.deinit(self.allocator);

        if (self.token) |t| {
            const auth_val = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{t});
            defer self.allocator.free(auth_val);
            try extra_headers.append(self.allocator, .{ .name = "Authorization", .value = auth_val });
        }

        var pctx: ?ProgressAdapterCtx = null;
        var pcb: ?http.ProgressCallback = null;
        if (self.on_event) |cb| {
            pctx = .{
                .url = url,
                .on_event = cb,
                .on_event_context = self.on_event_context,
            };
            pcb = progress_adapter;
        }

        return http.fetchGetBodyWithClientAndProgress(
            self.allocator,
            client,
            url,
            extra_headers.items,
            timeout_ms,
            pcb,
            if (pctx) |*p| p else null,
        );
    }

    fn get_url(self: *RegistryClient, url: []const u8) ![]u8 {
        var temp_env = std.process.Environ.Map.init(self.allocator);
        defer temp_env.deinit();
        const env_to_use = self.env orelse &temp_env;
        const net_cfg = fs.get_network_config(self.allocator, env_to_use, self.io);
        const http_cfg = http.get_http_config(self.allocator, env_to_use, self.io);

        const max_retries = net_cfg.retries;
        const delay_seconds = net_cfg.retry_delay;

        var attempt: u32 = 0;
        while (true) {
            if (self.get_url_single(url, http_cfg.timeout_ms)) |data| {
                return data;
            } else |err| {
                if (err == error.Canceled or err == error.Cancelled or err == error.HttpIdleTimeout) return err;
                attempt += 1;
                if (attempt > max_retries) {
                    return err;
                }

                if (self.on_event) |cb| {
                    cb(self.on_event_context, .{
                        .retry = .{
                            .url = url,
                            .err_name = @errorName(err),
                            .attempt = attempt,
                            .max_retries = max_retries,
                            .delay_seconds = delay_seconds,
                        },
                    });
                }

                try std.Io.sleep(self.io, std.Io.Duration.fromSeconds(delay_seconds), .awake);
            }
        }
    }
};

test "remote registry URL joining uses URL separators" {
    const url = try joinRemoteUrl(std.testing.allocator, "https://registry.moonstone.sh/registry/v0/", "/registry.toml");
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("https://registry.moonstone.sh/registry/v0/registry.toml", url);
}

test "registry progress adapter forwards download_progress events" {
    const Tracker = struct {
        downloaded: usize = 0,
        total: ?usize = null,
        url: []const u8 = "",

        fn onEvent(ctx_ptr: ?*anyopaque, event: resolver.ResolveEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr orelse return));
            switch (event) {
                .download_progress => |dp| {
                    self.downloaded = dp.downloaded_bytes;
                    self.total = dp.total_bytes;
                    self.url = dp.url;
                },
                else => {},
            }
        }
    };

    var tracker = Tracker{};
    var pctx = RegistryClient.ProgressAdapterCtx{
        .url = "https://registry.example/blob.tar.gz",
        .on_event = Tracker.onEvent,
        .on_event_context = &tracker,
    };

    RegistryClient.progress_adapter(&pctx, 512, 1024);
    try std.testing.expectEqualStrings("https://registry.example/blob.tar.gz", tracker.url);
    try std.testing.expectEqual(@as(usize, 512), tracker.downloaded);
    try std.testing.expectEqual(@as(?usize, 1024), tracker.total);
}

test "parallel materialization workers safely share registry payload cache" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const payload_count = 96;
    const worker_count = 8;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const registry_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(registry_root);

    for (0..payload_count) |index| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "payload-{d}.txt", .{index});
        var content_buf: [64]u8 = undefined;
        const content = try std.fmt.bufPrint(&content_buf, "registry payload {d}\n", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = content });
    }

    const Worker = struct {
        registry_root: []const u8,
        worker_index: usize,
        ready: *std.atomic.Value(usize),
        start: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            const thread_allocator = std.heap.page_allocator;
            var client = RegistryClient.init(thread_allocator, std.testing.io, self.registry_root, null, null);
            defer client.deinit();

            _ = self.ready.fetchAdd(1, .release);
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();

            // Every worker reads every payload in a different order. This
            // forces simultaneous cache misses, growth, hits, and duplicate
            // insert attempts just like parallel remote materialization.
            for (0..payload_count) |offset| {
                const index = (offset + self.worker_index * 17) % payload_count;
                var name_buf: [64]u8 = undefined;
                const name = std.fmt.bufPrint(&name_buf, "payload-{d}.txt", .{index}) catch {
                    self.failed.store(true, .release);
                    return;
                };
                const content = client.read_file_from_registry(name) catch {
                    self.failed.store(true, .release);
                    return;
                };
                defer thread_allocator.free(content);

                var expected_buf: [64]u8 = undefined;
                const expected = std.fmt.bufPrint(&expected_buf, "registry payload {d}\n", .{index}) catch {
                    self.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, content, expected)) {
                    self.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var ready = std.atomic.Value(usize).init(0);
    var start = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var threads: [worker_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, worker_index| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .registry_root = registry_root,
            .worker_index = worker_index,
            .ready = &ready,
            .start = &start,
            .failed = &failed,
        }});
    }
    while (ready.load(.acquire) != worker_count) std.atomic.spinLoopHint();
    start.store(true, .release);
    for (threads) |thread| thread.join();

    try std.testing.expect(!failed.load(.acquire));
}

/// Decode URI paths once at the transport boundary. Plain local paths retain
/// literal percent characters; Windows file:///C:/ paths lose the URI slash.
pub fn localRegistryPath(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, root, "file:")) return allocator.dupe(u8, root);
    var path = root[5..];
    if (std.mem.startsWith(u8, path, "//")) path = path[2..];
    if (@import("builtin").os.tag == .windows and path.len >= 3 and path[0] == '/' and path[2] == ':') path = path[1..];
    const component: std.Uri.Component = .{ .percent_encoded = path };
    return std.fmt.allocPrint(allocator, "{f}", .{std.fmt.alt(component, .formatRaw)});
}

test "file registry URI paths decode spaces and Unicode" {
    const path = try localRegistryPath(std.testing.allocator, "file:///tmp/Lua%20%C3%BC");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/tmp/Lua ü", path);
    const plain = try localRegistryPath(std.testing.allocator, "/tmp/100%20literal");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("/tmp/100%20literal", plain);
}
