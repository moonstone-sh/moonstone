const std = @import("std");
const manifest = @import("../domain/manifest.zig");

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

pub extern const moonstone_sqlite_transient_ptr: c.sqlite3_destructor_type;

pub const RuntimeProvision = struct {
    artifact_hash: []const u8,
    name: []const u8,
    version: []const u8,
    abi: []const u8,

    pub fn deinit(self: *RuntimeProvision, allocator: std.mem.Allocator) void {
        allocator.free(self.artifact_hash);
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.abi);

        self.* = undefined;
    }
};

test "findCandidates can match LuaRocks names case-insensitively" {
    const allocator = std.testing.allocator;
    var driver = try StoreDriver.init(allocator, ":memory:");
    defer driver.deinit();

    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:artifact", "LuaSec", "1.3.2-1", "lib", "native", "5.4", "", "/tmp/luasec", "/tmp/luasec/manifest.toml", "5.4", "b3:runtime", "rocks", "https://luarocks.org", "1" },
    );

    const exact = try driver.findCandidates(.{ .name = "luasec", .resolver = "rocks" });
    defer {
        for (exact) |*candidate| candidate.deinit(allocator);
        allocator.free(exact);
    }
    try std.testing.expectEqual(@as(usize, 0), exact.len);

    const folded = try driver.findCandidates(.{ .name = "luasec", .case_insensitive_name = true, .resolver = "rocks" });
    defer {
        for (folded) |*candidate| candidate.deinit(allocator);
        allocator.free(folded);
    }
    try std.testing.expectEqual(@as(usize, 1), folded.len);
    try std.testing.expectEqualStrings("LuaSec", folded[0].name);
}

test "findCandidates can match a stored recipe hash" {
    const allocator = std.testing.allocator;
    var driver = try StoreDriver.init(allocator, ":memory:");
    defer driver.deinit();

    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required, recipe_hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:artifact", "dkjson", "2.8-1", "lib", "native", "5.4", "", "/tmp/dkjson", "/tmp/dkjson/manifest.toml", "5.4", "b3:runtime", "rocks", "https://luarocks.org", "1", "b3:recipe" },
    );

    const candidates = try driver.findCandidates(.{ .name = "dkjson", .resolver = "rocks", .recipe_hash = "b3:recipe" });
    defer {
        for (candidates) |*candidate| candidate.deinit(allocator);
        allocator.free(candidates);
    }

    try std.testing.expectEqual(@as(usize, 1), candidates.len);
    try std.testing.expectEqualStrings("b3:recipe", candidates[0].recipe_hash.?);
}

test "findCandidates target-weighted deterministic ordering" {
    const allocator = std.testing.allocator;
    var driver = try StoreDriver.init(allocator, ":memory:");
    defer driver.deinit();

    // Insert artifacts with same version but different targets and hashes
    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:hash_z", "mylib", "1.0.0", "lib", "any", "5.4", "", "/tmp/any", "/tmp/any/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );
    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:hash_a", "mylib", "1.0.0", "lib", "x86_64-linux", "5.4", "", "/tmp/native", "/tmp/native/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );

    const candidates = try driver.findCandidates(.{ .name = "mylib", .target = "x86_64-linux" });
    defer {
        for (candidates) |*candidate| candidate.deinit(allocator);
        allocator.free(candidates);
    }

    try std.testing.expectEqual(@as(usize, 2), candidates.len);
    // Exact target x86_64-linux should be first, then 'any'
    try std.testing.expectEqualStrings("x86_64-linux", candidates[0].target.?);
    try std.testing.expectEqualStrings("any", candidates[1].target.?);
}

test "findCandidates strictly matches target for runtime kind" {
    const allocator = std.testing.allocator;
    var driver = try StoreDriver.init(allocator, ":memory:");
    defer driver.deinit();

    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:rt_any", "lua", "5.4.7", "runtime", "any", "5.4", "", "/tmp/rt_any", "/tmp/rt_any/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );
    try driver.exec(
        "INSERT INTO artifacts (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        .{ "b3:rt_linux", "lua", "5.4.7", "runtime", "x86_64-linux", "5.4", "", "/tmp/rt_linux", "/tmp/rt_linux/manifest.toml", "5.4", "", "moonstone", "", "0" },
    );

    // Query for runtime with specific target - must NOT match 'any'
    const candidates = try driver.findCandidates(.{ .name = "lua", .kind = .runtime, .target = "x86_64-linux" });
    defer {
        for (candidates) |*candidate| candidate.deinit(allocator);
        allocator.free(candidates);
    }

    try std.testing.expectEqual(@as(usize, 1), candidates.len);
    try std.testing.expectEqualStrings("x86_64-linux", candidates[0].target.?);
}

pub const Candidate = struct {
    name: []const u8,
    version: []const u8,
    kind: manifest.Kind,
    artifact_hash: []const u8,
    target: ?[]const u8 = null,
    lua_abi: ?[]const u8 = null,
    lua_api: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
    runtime_artifact_hash: ?[]const u8 = null,
    resolver: ?[]const u8 = null,
    source: ?[]const u8 = null,
    recipe_hash: ?[]const u8 = null,
    /// The Moonstone registry URL the artifact came from, when recorded.
    registry: ?[]const u8 = null,
    path: []const u8,

    pub fn deinit(self: *Candidate, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.artifact_hash);
        if (self.target) |t| allocator.free(t);
        if (self.lua_abi) |a| allocator.free(a);
        if (self.lua_api) |a| allocator.free(a);
        if (self.runtime) |r| allocator.free(r);
        if (self.runtime_artifact_hash) |h| allocator.free(h);
        if (self.resolver) |r| allocator.free(r);
        if (self.source) |s| allocator.free(s);
        if (self.recipe_hash) |h| allocator.free(h);
        if (self.registry) |r| allocator.free(r);
        allocator.free(self.path);

        self.* = undefined;
    }
};

/// A local artifact selected by an executable provision rather than a package
/// name. It carries the target and store path needed to validate the declared
/// executable payload.
pub const ProvisionCandidate = struct {
    artifact_hash: []const u8,
    name: []const u8,
    version: []const u8,
    kind: manifest.Kind,
    target: []const u8,
    lua_abi: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
    path: []const u8,
    manifest_path: []const u8,

    pub fn deinit(self: *ProvisionCandidate, allocator: std.mem.Allocator) void {
        allocator.free(self.artifact_hash);
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.target);
        if (self.lua_abi) |value| allocator.free(value);
        if (self.runtime) |value| allocator.free(value);
        allocator.free(self.path);
        allocator.free(self.manifest_path);
        self.* = undefined;
    }
};

pub const ArtifactQuery = struct {
    name: []const u8,
    case_insensitive_name: bool = false,
    resolver: ?[]const u8 = null,
    version: ?[]const u8 = null,
    kind: ?manifest.Kind = null,
    target: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
    lua_abi: ?[]const u8 = null,
    lua_api: ?[]const u8 = null,
    runtime_artifact_hash: ?[]const u8 = null,
    native_compat_required: ?bool = null,
    recipe_hash: ?[]const u8 = null,
};

pub const ArtifactProvision = struct {
    name: []const u8,
    path: []const u8,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);

        self.* = undefined;
    }
};

pub const LinkEntry = struct {
    name: []const u8,
    path: []const u8,
    version: []const u8,
    kind: []const u8,
    mode: []const u8,
    registered_at: []const u8,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        allocator.free(self.version);
        allocator.free(self.kind);
        allocator.free(self.mode);
        allocator.free(self.registered_at);

        self.* = undefined;
    }
};

pub const StoreDriver = struct {
    db: ?*c.sqlite3,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, db_path: [:0]const u8) !StoreDriver {
        var db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open(db_path, &db);
        if (rc != c.SQLITE_OK) {
            if (db) |handle| _ = c.sqlite3_close(handle);
            return sqliteError(rc);
        }
        errdefer _ = c.sqlite3_close(db);

        var self = StoreDriver{
            .db = db,
            .allocator = allocator,
        };

        // Configure contention handling before schema work. Multiple project
        // syncs share this store index and may open it for the first time at
        // exactly the same moment.
        try self.exec("PRAGMA busy_timeout=5000;", .{});
        try self.run_migrations();
        try self.exec("PRAGMA journal_mode=WAL;", .{});
        try self.exec("PRAGMA synchronous=NORMAL;", .{});

        return self;
    }

    /// Opens an existing index without creating it, migrating it, or changing
    /// journal settings. Inspection commands use this path so a lookup cannot
    /// materialize state as a side effect.
    pub fn initReadOnly(allocator: std.mem.Allocator, db_path: [:0]const u8) !StoreDriver {
        var db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(db_path, &db, c.SQLITE_OPEN_READONLY, null);
        if (rc != c.SQLITE_OK) {
            if (db) |handle| _ = c.sqlite3_close(handle);
            return sqliteError(rc);
        }
        errdefer _ = c.sqlite3_close(db);
        const timeout_rc = c.sqlite3_busy_timeout(db, 5000);
        if (timeout_rc != c.SQLITE_OK) return sqliteError(timeout_rc);
        return .{ .db = db, .allocator = allocator };
    }

    fn run_migrations(self: StoreDriver) !void {
        // A migration decision and its schema changes must be one critical
        // section. Without this transaction, two fresh Moonstone processes
        // can both observe version zero, then race while creating tables or
        // adding the recipe_hash column.
        try self.exec("BEGIN IMMEDIATE;", .{});
        errdefer self.exec("ROLLBACK;", .{}) catch {};

        // Create schema_migrations table if it doesn't exist
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS schema_migrations (
            \\  version INTEGER PRIMARY KEY,
            \\  applied_at DATETIME DEFAULT CURRENT_TIMESTAMP
            \\);
        , .{});

        var current_version: i64 = 0;
        const query = "SELECT version FROM schema_migrations ORDER BY version DESC LIMIT 1;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, query, -1, &stmt, null) == c.SQLITE_OK) {
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                current_version = c.sqlite3_column_int64(stmt, 0);
            }
        }

        // Apply migrations
        if (current_version < 1) {
            const schema_v1 = @embedFile("migrations/0001_initial.sql");
            const rc = c.sqlite3_exec(self.db, schema_v1, null, null, null);
            if (rc != c.SQLITE_OK) return sqliteError(rc);

            try self.exec("INSERT INTO schema_migrations (version) VALUES (1);", .{});

            try self.backfillArtifactNameTrigrams();
            try self.ensure_indexes();
        }
        if (current_version < 2) {
            const schema_v2 = @embedFile("migrations/0002_recipe_hash.sql");
            const rc = c.sqlite3_exec(self.db, schema_v2, null, null, null);
            if (rc != c.SQLITE_OK) return sqliteError(rc);
            try self.exec("INSERT INTO schema_migrations (version) VALUES (2);", .{});
        }
        if (current_version < 3) {
            const schema_v3 = @embedFile("migrations/0003_native_library_linkage.sql");
            const rc = c.sqlite3_exec(self.db, schema_v3, null, null, null);
            if (rc != c.SQLITE_OK) return sqliteError(rc);
            try self.exec("INSERT INTO schema_migrations (version) VALUES (3);", .{});
        }
        if (current_version < 4) {
            const schema_v4 = @embedFile("migrations/0004_artifact_registry.sql");
            const rc = c.sqlite3_exec(self.db, schema_v4, null, null, null);
            if (rc != c.SQLITE_OK) return sqliteError(rc);
            try self.exec("INSERT INTO schema_migrations (version) VALUES (4);", .{});
        }

        try self.exec("COMMIT;", .{});
    }
    pub fn deinit(self: *StoreDriver) void {
        if (self.db) |db| {
            _ = c.sqlite3_close(db);
            self.db = null;
        }
    }

    pub fn getDb(self: StoreDriver) !*c.sqlite3 {
        return self.db orelse error.SQLiteNotInitialized;
    }

    pub fn begin(self: StoreDriver) !void {
        try self.exec("BEGIN TRANSACTION;", .{});
    }

    pub fn rollback(self: StoreDriver) !void {
        try self.exec("ROLLBACK;", .{});
    }

    pub fn commit(self: StoreDriver) !void {
        try self.exec("COMMIT;", .{});
    }

    pub fn clear_all_data(self: StoreDriver) !void {
        const tables = [_][]const u8{ "artifact_name_trigrams", "provides_runtime", "provides_bin", "provides_headers", "provides_native_lib", "provides_lua_module", "provides_lua_cmodule", "artifacts" };
        for (tables) |table| {
            const sql = try std.fmt.allocPrint(self.allocator, "DELETE FROM {s};", .{table});
            defer self.allocator.free(sql);
            const sql_z = try self.allocator.dupeZ(u8, sql);
            defer self.allocator.free(sql_z);
            const rc = c.sqlite3_exec(self.db, sql_z, null, null, null);
            if (rc != c.SQLITE_OK) return sqliteError(rc);
        }
    }

    fn ensure_indexes(self: StoreDriver) !void {
        const indexes =
            \\CREATE INDEX IF NOT EXISTS idx_artifacts_lookup ON artifacts(name, target, resolver, kind, lua_abi, runtime, runtime_artifact_hash, native_compat_required);
            \\CREATE INDEX IF NOT EXISTS idx_artifact_name_trigrams_lookup ON artifact_name_trigrams(trigram, artifact_hash);
            \\CREATE INDEX IF NOT EXISTS idx_artifacts_name_version ON artifacts(name, version DESC);
            \\CREATE INDEX IF NOT EXISTS idx_artifacts_kind_abi ON artifacts(kind, lua_abi, artifact_hash);
            \\CREATE INDEX IF NOT EXISTS idx_provides_bin_name_hash ON provides_bin(name, artifact_hash);
            \\CREATE INDEX IF NOT EXISTS idx_provides_runtime_name ON provides_runtime(name, version, artifact_hash);
            \\CREATE INDEX IF NOT EXISTS idx_provides_lua_module_name ON provides_lua_module(name, artifact_hash);
            \\CREATE INDEX IF NOT EXISTS idx_provides_lua_cmodule_name ON provides_lua_cmodule(name, artifact_hash);
        ;
        const rc = c.sqlite3_exec(self.db, indexes, null, null, null);
        if (rc != c.SQLITE_OK) return sqliteError(rc);
    }

    fn sqliteError(rc: c_int) anyerror {
        return switch (rc) {
            c.SQLITE_CANTOPEN => error.SQLiteCantOpen,
            c.SQLITE_READONLY => error.SQLiteReadOnly,
            c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.SQLiteCorrupt,
            c.SQLITE_BUSY, c.SQLITE_LOCKED => error.SQLiteBusy,
            else => error.SQLiteExecError,
        };
    }

    pub fn register_link(self: StoreDriver, entry: LinkEntry) !void {
        const sql =
            \\INSERT OR REPLACE INTO links (name, path, version, kind, mode)
            \\VALUES (?, ?, ?, ?, ?);
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;

        _ = c.sqlite3_bind_text(stmt, 1, entry.name.ptr, @intCast(entry.name.len), transient);
        _ = c.sqlite3_bind_text(stmt, 2, entry.path.ptr, @intCast(entry.path.len), transient);
        _ = c.sqlite3_bind_text(stmt, 3, entry.version.ptr, @intCast(entry.version.len), transient);
        _ = c.sqlite3_bind_text(stmt, 4, entry.kind.ptr, @intCast(entry.kind.len), transient);
        _ = c.sqlite3_bind_text(stmt, 5, entry.mode.ptr, @intCast(entry.mode.len), transient);

        const step_res = c.sqlite3_step(stmt);
        if (step_res != c.SQLITE_DONE and step_res != c.SQLITE_ROW) return error.SQLiteStepError;
    }

    pub fn unregister_link(self: StoreDriver, name: []const u8) !void {
        const sql = "DELETE FROM links WHERE name = ?;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, name.ptr, @intCast(name.len), transient);

        const step_res = c.sqlite3_step(stmt);
        if (step_res != c.SQLITE_DONE and step_res != c.SQLITE_ROW) return error.SQLiteStepError;
    }

    pub fn get_link(self: StoreDriver, name: []const u8) !?LinkEntry {
        const sql = "SELECT name, path, version, kind, mode, registered_at FROM links WHERE name = ? LIMIT 1;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, name.ptr, @intCast(name.len), transient);

        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            return LinkEntry{
                .name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0))),
                .path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1))),
                .version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2))),
                .kind = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 3))),
                .mode = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 4))),
                .registered_at = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 5))),
            };
        }
        return null;
    }

    pub fn list_links(self: StoreDriver) ![]const LinkEntry {
        var list = std.ArrayList(LinkEntry).empty;
        const sql = "SELECT name, path, version, kind, mode, registered_at FROM links ORDER BY name ASC;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            try list.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0))),
                .path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1))),
                .version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2))),
                .kind = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 3))),
                .mode = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 4))),
                .registered_at = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 5))),
            });
        }
        return list.toOwnedSlice(self.allocator);
    }

    pub fn register_artifact(self: StoreDriver, allocator: std.mem.Allocator, sm: manifest.StoreManifest, path: []const u8, manifest_path: []const u8) !void {
        _ = allocator;
        try self.begin();
        errdefer self.rollback() catch {};

        const sql =
            \\INSERT OR REPLACE INTO artifacts
            \\  (artifact_hash, name, version, kind, target, lua_abi, runtime, path, manifest_path, lua_api, runtime_artifact_hash, resolver, source, native_compat_required, recipe_hash, registry)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;

        _ = c.sqlite3_bind_text(stmt, 1, sm.artifact.artifact_hash.ptr, @intCast(sm.artifact.artifact_hash.len), transient);
        _ = c.sqlite3_bind_text(stmt, 2, sm.artifact.name.ptr, @intCast(sm.artifact.name.len), transient);
        _ = c.sqlite3_bind_text(stmt, 3, sm.artifact.version.ptr, @intCast(sm.artifact.version.len), transient);
        _ = c.sqlite3_bind_text(stmt, 4, @tagName(sm.artifact.kind).ptr, @intCast(@tagName(sm.artifact.kind).len), transient);
        _ = c.sqlite3_bind_text(stmt, 5, sm.artifact.target.ptr, @intCast(sm.artifact.target.len), transient);
        _ = c.sqlite3_bind_text(stmt, 6, sm.compat.lua_abi.ptr, @intCast(sm.compat.lua_abi.len), transient);
        _ = c.sqlite3_bind_text(stmt, 7, sm.compat.runtime_version.ptr, @intCast(sm.compat.runtime_version.len), transient);

        _ = c.sqlite3_bind_text(stmt, 8, path.ptr, @intCast(path.len), transient);
        _ = c.sqlite3_bind_text(stmt, 9, manifest_path.ptr, @intCast(manifest_path.len), transient);
        _ = c.sqlite3_bind_text(stmt, 10, sm.compat.lua_api.ptr, @intCast(sm.compat.lua_api.len), transient);
        _ = c.sqlite3_bind_text(stmt, 11, sm.compat.runtime_artifact_hash.ptr, @intCast(sm.compat.runtime_artifact_hash.len), transient);
        _ = c.sqlite3_bind_text(stmt, 12, sm.origin.resolver.ptr, @intCast(sm.origin.resolver.len), transient);
        _ = c.sqlite3_bind_text(stmt, 13, sm.origin.source.ptr, @intCast(sm.origin.source.len), transient);
        _ = c.sqlite3_bind_int(stmt, 14, if (sm.compat.runtime_artifact_hash.len > 0) 1 else 0);
        _ = c.sqlite3_bind_text(stmt, 15, sm.artifact.recipe_hash.ptr, @intCast(sm.artifact.recipe_hash.len), transient);
        if (sm.origin.registry.len > 0) {
            _ = c.sqlite3_bind_text(stmt, 16, sm.origin.registry.ptr, @intCast(sm.origin.registry.len), transient);
        } else {
            _ = c.sqlite3_bind_null(stmt, 16);
        }

        const step_res = c.sqlite3_step(stmt);
        if (step_res != c.SQLITE_DONE and step_res != c.SQLITE_ROW) return error.SQLiteStepError;

        try self.refreshArtifactNameTrigrams(sm.artifact.artifact_hash, sm.artifact.name);

        try self.exec("DELETE FROM provides_runtime WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.runtime) |r| {
            try self.exec("INSERT INTO provides_runtime (artifact_hash, name, version, abi) VALUES (?, ?, ?, ?);", .{ sm.artifact.artifact_hash, r.name, r.version, r.abi });
        }
        try self.exec("DELETE FROM provides_bin WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.bin) |b| {
            try self.exec("INSERT INTO provides_bin (artifact_hash, name, path, entry_point) VALUES (?, ?, ?, ?);", .{ sm.artifact.artifact_hash, b.name, b.path, b.entry_point });
        }
        try self.exec("DELETE FROM provides_bin_lua WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.bin_lua) |b| {
            try self.exec("INSERT INTO provides_bin_lua (artifact_hash, name, path, entry_point) VALUES (?, ?, ?, ?);", .{ sm.artifact.artifact_hash, b.name, b.path, b.entry_point });
        }
        try self.exec("DELETE FROM provides_headers WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.headers) |h| {
            try self.exec("INSERT INTO provides_headers (artifact_hash, name, path) VALUES (?, ?, ?);", .{ sm.artifact.artifact_hash, h.name, h.path });
        }
        try self.exec("DELETE FROM provides_native_lib WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.native_lib) |l| {
            try self.exec("INSERT INTO provides_native_lib (artifact_hash, name, path, linkage) VALUES (?, ?, ?, ?);", .{ sm.artifact.artifact_hash, l.name, l.path, @tagName(l.linkage) });
        }
        try self.exec("DELETE FROM provides_lua_module WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.lua_module) |l| {
            try self.exec("INSERT INTO provides_lua_module (artifact_hash, name, path) VALUES (?, ?, ?);", .{ sm.artifact.artifact_hash, l.name, l.path });
        }
        try self.exec("DELETE FROM provides_lua_cmodule WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.lua_cmodule) |l| {
            try self.exec("INSERT INTO provides_lua_cmodule (artifact_hash, name, path) VALUES (?, ?, ?);", .{ sm.artifact.artifact_hash, l.name, l.path });
        }
        try self.exec("DELETE FROM provides_script WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.script) |s| {
            try self.exec("INSERT INTO provides_script (artifact_hash, name, path, entry_point) VALUES (?, ?, ?, ?);", .{ sm.artifact.artifact_hash, s.name, s.path, s.entry_point });
        }
        try self.exec("DELETE FROM provides_asset WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.asset) |a| {
            try self.exec("INSERT INTO provides_asset (artifact_hash, name, path) VALUES (?, ?, ?);", .{ sm.artifact.artifact_hash, a.name, a.path });
        }
        try self.exec("DELETE FROM provides_ballad_plugin WHERE artifact_hash = ?;", .{sm.artifact.artifact_hash});
        for (sm.provides.ballad_plugin) |b| {
            try self.exec("INSERT INTO provides_ballad_plugin (artifact_hash, name, path, entry_point, module) VALUES (?, ?, ?, ?, ?);", .{ sm.artifact.artifact_hash, b.name, b.path, b.entry_point, b.module });
        }

        try self.commit();
    }

    pub fn exec(self: StoreDriver, comptime sql: [:0]const u8, args: anytype) !void {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;

        inline for (std.meta.fields(@TypeOf(args)), 0..) |f, i| {
            const val = @field(args, f.name);
            const idx = @as(c_int, @intCast(i + 1));
            const T = @TypeOf(val);
            switch (@typeInfo(T)) {
                .pointer => |p| {
                    if (p.size == .slice and p.child == u8) {
                        _ = c.sqlite3_bind_text(stmt, idx, val.ptr, @intCast(val.len), transient);
                    } else if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) {
                        _ = c.sqlite3_bind_text(stmt, idx, val.ptr, @intCast(val.len), transient);
                    }
                },
                .optional => |opt| {
                    if (opt.child == []const u8) {
                        if (val) |v| {
                            _ = c.sqlite3_bind_text(stmt, idx, v.ptr, @intCast(v.len), transient);
                        } else {
                            _ = c.sqlite3_bind_null(stmt, idx);
                        }
                    }
                },
                .int => {
                    _ = c.sqlite3_bind_int64(stmt, idx, @intCast(val));
                },
                else => {},
            }
        }

        const step_res = c.sqlite3_step(stmt);
        if (step_res != c.SQLITE_DONE and step_res != c.SQLITE_ROW) return error.SQLiteStepError;
    }

    fn backfillArtifactNameTrigrams(self: StoreDriver) !void {
        const sql = "SELECT artifact_hash, name FROM artifacts WHERE artifact_hash NOT IN (SELECT DISTINCT artifact_hash FROM artifact_name_trigrams);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const artifact_hash = std.mem.span(c.sqlite3_column_text(stmt, 0));
            const name = std.mem.span(c.sqlite3_column_text(stmt, 1));
            try self.refreshArtifactNameTrigrams(artifact_hash, name);
        }
    }

    fn refreshArtifactNameTrigrams(self: StoreDriver, artifact_hash: []const u8, name: []const u8) !void {
        try self.exec("DELETE FROM artifact_name_trigrams WHERE artifact_hash = ?;", .{artifact_hash});
        const lower = try std.ascii.allocLowerString(self.allocator, name);
        defer self.allocator.free(lower);
        if (lower.len < 3) return;

        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        var i: usize = 0;
        while (i + 3 <= lower.len) : (i += 1) {
            const trigram = lower[i .. i + 3];
            if (seen.contains(trigram)) continue;
            try seen.put(try self.allocator.dupe(u8, trigram), {});
            try self.exec("INSERT OR IGNORE INTO artifact_name_trigrams (artifact_hash, trigram) VALUES (?, ?);", .{ artifact_hash, trigram });
        }

        var it = seen.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
    }

    pub fn get_provision_runtime(self: StoreDriver, artifact_hash: []const u8) !?RuntimeProvision {
        const sql = "SELECT artifact_hash, name, version, abi FROM provides_runtime WHERE artifact_hash = ?;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);

        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            return RuntimeProvision{
                .artifact_hash = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0))),
                .name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1))),
                .version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2))),
                .abi = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 3))),
            };
        }
        return null;
    }

    /// Finds locally indexed artifacts that declare an executable provision
    /// with this exact logical name. Callers must still inspect the provision
    /// and verify the payload path before treating it as runnable.
    pub fn find_candidates_providing_bin(self: StoreDriver, name: []const u8) ![]const ProvisionCandidate {
        var candidates = std.ArrayList(ProvisionCandidate).empty;
        errdefer {
            for (candidates.items) |*candidate| candidate.deinit(self.allocator);
            candidates.deinit(self.allocator);
        }

        const sql =
            \\SELECT DISTINCT a.artifact_hash, a.name, a.version, a.kind, a.target, a.lua_abi, a.runtime, a.path, a.manifest_path
            \\FROM artifacts a
            \\JOIN (
            \\  SELECT artifact_hash FROM provides_bin WHERE name = ?
            \\  UNION
            \\  SELECT artifact_hash FROM provides_bin_lua WHERE name = ?
            \\) p ON p.artifact_hash = a.artifact_hash
            \\ORDER BY a.artifact_hash ASC;
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, name.ptr, @intCast(name.len), transient);
        _ = c.sqlite3_bind_text(stmt, 2, name.ptr, @intCast(name.len), transient);
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            try candidates.append(self.allocator, .{
                .artifact_hash = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0))),
                .name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1))),
                .version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2))),
                .kind = try manifest.Kind.from_string(std.mem.span(c.sqlite3_column_text(stmt, 3))),
                .target = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 4))),
                .lua_abi = if (c.sqlite3_column_text(stmt, 5)) |value| try self.allocator.dupe(u8, std.mem.span(value)) else null,
                .runtime = if (c.sqlite3_column_text(stmt, 6)) |value| try self.allocator.dupe(u8, std.mem.span(value)) else null,
                .path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 7))),
                .manifest_path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 8))),
            });
        }
        return candidates.toOwnedSlice(self.allocator);
    }

    pub fn get_artifact_target(self: StoreDriver, artifact_hash: []const u8) !?[]const u8 {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, "SELECT target FROM artifacts WHERE artifact_hash = ? LIMIT 1;", -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);
        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) return try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
        return null;
    }

    pub fn get_provisions(self: StoreDriver, artifact_hash: []const u8) !struct {
        bins: []const manifest.FeatureProvision,
        bin_luas: []const manifest.FeatureProvision,
        headers: []const manifest.FeatureProvision,
        libs: []const manifest.FeatureProvision,
        lua_modules: []const manifest.FeatureProvision,
        lua_cmodules: []const manifest.FeatureProvision,
        scripts: []const manifest.FeatureProvision,
        assets: []const manifest.FeatureProvision,
        ballad_plugins: []const manifest.FeatureProvision,
    } {
        var bins = std.ArrayList(manifest.FeatureProvision).empty;
        var bin_luas = std.ArrayList(manifest.FeatureProvision).empty;
        var headers = std.ArrayList(manifest.FeatureProvision).empty;
        var libs = std.ArrayList(manifest.FeatureProvision).empty;
        var lua_modules = std.ArrayList(manifest.FeatureProvision).empty;
        var lua_cmodules = std.ArrayList(manifest.FeatureProvision).empty;
        var scripts = std.ArrayList(manifest.FeatureProvision).empty;
        var assets = std.ArrayList(manifest.FeatureProvision).empty;
        var ballad_plugins = std.ArrayList(manifest.FeatureProvision).empty;

        errdefer {
            for (bins.items) |p| p.deinit(self.allocator);
            bins.deinit(self.allocator);
            for (bin_luas.items) |p| p.deinit(self.allocator);
            bin_luas.deinit(self.allocator);
            for (headers.items) |p| p.deinit(self.allocator);
            headers.deinit(self.allocator);
            for (libs.items) |p| p.deinit(self.allocator);
            libs.deinit(self.allocator);
            for (lua_modules.items) |p| p.deinit(self.allocator);
            lua_modules.deinit(self.allocator);
            for (lua_cmodules.items) |p| p.deinit(self.allocator);
            lua_cmodules.deinit(self.allocator);
            for (scripts.items) |p| p.deinit(self.allocator);
            scripts.deinit(self.allocator);
            for (assets.items) |p| p.deinit(self.allocator);
            assets.deinit(self.allocator);
            for (ballad_plugins.items) |p| p.deinit(self.allocator);
            ballad_plugins.deinit(self.allocator);
        }

        const transient = moonstone_sqlite_transient_ptr;

        // Bins
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path, entry_point FROM provides_bin WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);
                    const entry_point = if (c.sqlite3_column_text(stmt, 2)) |ep| try self.allocator.dupe(u8, std.mem.span(ep)) else null;
                    errdefer if (entry_point) |ep| self.allocator.free(ep);

                    try bins.append(self.allocator, .{
                        .name = name,
                        .path = path,
                        .entry_point = entry_point,
                    });
                }
            }
        }
        // Bin Luas
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path, entry_point FROM provides_bin_lua WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);
                    const entry_point = if (c.sqlite3_column_text(stmt, 2)) |ep| try self.allocator.dupe(u8, std.mem.span(ep)) else null;
                    errdefer if (entry_point) |ep| self.allocator.free(ep);

                    try bin_luas.append(self.allocator, .{
                        .name = name,
                        .path = path,
                        .entry_point = entry_point,
                    });
                }
            }
        }
        // Headers
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path FROM provides_headers WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);

                    try headers.append(self.allocator, .{
                        .name = name,
                        .path = path,
                    });
                }
            }
        }
        // Libs
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path, linkage FROM provides_native_lib WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);

                    try libs.append(self.allocator, .{
                        .name = name,
                        .path = path,
                        .linkage = std.meta.stringToEnum(manifest.NativeLibraryLinkage, std.mem.span(c.sqlite3_column_text(stmt, 2))) orelse .unknown,
                    });
                }
            }
        }
        // Lua Modules
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path FROM provides_lua_module WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);

                    try lua_modules.append(self.allocator, .{
                        .name = name,
                        .path = path,
                    });
                }
            }
        }
        // Lua CModules
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path FROM provides_lua_cmodule WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);

                    try lua_cmodules.append(self.allocator, .{
                        .name = name,
                        .path = path,
                    });
                }
            }
        }

        // Scripts
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path, entry_point FROM provides_script WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);
                    const entry_point = if (c.sqlite3_column_text(stmt, 2)) |ep| try self.allocator.dupe(u8, std.mem.span(ep)) else null;
                    errdefer if (entry_point) |ep| self.allocator.free(ep);

                    try scripts.append(self.allocator, .{
                        .name = name,
                        .path = path,
                        .entry_point = entry_point,
                    });
                }
            }
        }
        // Assets
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path FROM provides_asset WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);

                    try assets.append(self.allocator, .{
                        .name = name,
                        .path = path,
                    });
                }
            }
        }
        // Ballad Plugins
        {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, "SELECT name, path, entry_point, module FROM provides_ballad_plugin WHERE artifact_hash = ?;", -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                    errdefer self.allocator.free(name);
                    const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
                    errdefer self.allocator.free(path);
                    const entry_point = if (c.sqlite3_column_text(stmt, 2)) |ep| try self.allocator.dupe(u8, std.mem.span(ep)) else null;
                    errdefer if (entry_point) |ep| self.allocator.free(ep);
                    const module = if (c.sqlite3_column_text(stmt, 3)) |m| try self.allocator.dupe(u8, std.mem.span(m)) else null;
                    errdefer if (module) |m| self.allocator.free(m);

                    try ballad_plugins.append(self.allocator, .{
                        .name = name,
                        .path = path,
                        .entry_point = entry_point,
                        .module = module,
                    });
                }
            }
        }
        return .{
            .bins = try bins.toOwnedSlice(self.allocator),
            .bin_luas = try bin_luas.toOwnedSlice(self.allocator),
            .headers = try headers.toOwnedSlice(self.allocator),
            .libs = try libs.toOwnedSlice(self.allocator),
            .lua_modules = try lua_modules.toOwnedSlice(self.allocator),
            .lua_cmodules = try lua_cmodules.toOwnedSlice(self.allocator),
            .scripts = try scripts.toOwnedSlice(self.allocator),
            .assets = try assets.toOwnedSlice(self.allocator),
            .ballad_plugins = try ballad_plugins.toOwnedSlice(self.allocator),
        };
    }

    pub fn has_artifact(self: StoreDriver, artifact_hash: []const u8) !bool {
        const sql = "SELECT 1 FROM artifacts WHERE artifact_hash = ? LIMIT 1;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);

        return c.sqlite3_step(stmt) == c.SQLITE_ROW;
    }

    pub fn delete_artifact(self: StoreDriver, artifact_hash: []const u8) !void {
        const transient = moonstone_sqlite_transient_ptr;

        const sql_bin = "DELETE FROM provides_bin WHERE artifact_hash = ?;";
        const sql_bin_lua = "DELETE FROM provides_bin_lua WHERE artifact_hash = ?;";
        const sql_headers = "DELETE FROM provides_headers WHERE artifact_hash = ?;";
        const sql_native = "DELETE FROM provides_native_lib WHERE artifact_hash = ?;";
        const sql_lua_module = "DELETE FROM provides_lua_module WHERE artifact_hash = ?;";
        const sql_lua_cmodule = "DELETE FROM provides_lua_cmodule WHERE artifact_hash = ?;";
        const sql_script = "DELETE FROM provides_script WHERE artifact_hash = ?;";
        const sql_asset = "DELETE FROM provides_asset WHERE artifact_hash = ?;";
        const sql_ballad_plugin = "DELETE FROM provides_ballad_plugin WHERE artifact_hash = ?;";
        const sql_runtime = "DELETE FROM provides_runtime WHERE artifact_hash = ?;";
        const sql_trigrams = "DELETE FROM artifact_name_trigrams WHERE artifact_hash = ?;";
        const sql_artifacts = "DELETE FROM artifacts WHERE artifact_hash = ?;";

        inline for (&.{ sql_bin, sql_bin_lua, sql_headers, sql_native, sql_lua_module, sql_lua_cmodule, sql_script, sql_asset, sql_ballad_plugin, sql_runtime, sql_trigrams, sql_artifacts }) |sql| {
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
            defer _ = c.sqlite3_finalize(stmt);

            _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);
            const rc = c.sqlite3_step(stmt);
            if (rc != c.SQLITE_DONE) return sqliteError(rc);
        }
    }

    pub fn get_candidate_by_hash(self: StoreDriver, artifact_hash: []const u8) !?Candidate {
        const sql = "SELECT artifact_hash, name, version, kind, target, lua_abi, lua_api, runtime, runtime_artifact_hash, resolver, source, recipe_hash, path FROM artifacts WHERE artifact_hash = ? LIMIT 1;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);

        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const hash = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
            errdefer self.allocator.free(hash);
            const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
            errdefer self.allocator.free(name);
            const version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2)));
            errdefer self.allocator.free(version);
            const kind = try manifest.Kind.from_string(std.mem.span(c.sqlite3_column_text(stmt, 3)));
            const target = if (c.sqlite3_column_text(stmt, 4)) |t| try self.allocator.dupe(u8, std.mem.span(t)) else null;
            errdefer if (target) |t| self.allocator.free(t);
            const lua_abi = if (c.sqlite3_column_text(stmt, 5)) |a| try self.allocator.dupe(u8, std.mem.span(a)) else null;
            errdefer if (lua_abi) |a| self.allocator.free(a);
            const lua_api = if (c.sqlite3_column_text(stmt, 6)) |a| try self.allocator.dupe(u8, std.mem.span(a)) else null;
            errdefer if (lua_api) |a| self.allocator.free(a);
            const runtime = if (c.sqlite3_column_text(stmt, 7)) |r| try self.allocator.dupe(u8, std.mem.span(r)) else null;
            errdefer if (runtime) |r| self.allocator.free(r);
            const runtime_artifact_hash = if (c.sqlite3_column_text(stmt, 8)) |h| try self.allocator.dupe(u8, std.mem.span(h)) else null;
            errdefer if (runtime_artifact_hash) |h| self.allocator.free(h);
            const resolver = if (c.sqlite3_column_text(stmt, 9)) |r| try self.allocator.dupe(u8, std.mem.span(r)) else null;
            errdefer if (resolver) |r| self.allocator.free(r);
            const source = if (c.sqlite3_column_text(stmt, 10)) |s| try self.allocator.dupe(u8, std.mem.span(s)) else null;
            errdefer if (source) |s| self.allocator.free(s);
            const recipe_hash = if (c.sqlite3_column_text(stmt, 11)) |h| try self.allocator.dupe(u8, std.mem.span(h)) else null;
            errdefer if (recipe_hash) |h| self.allocator.free(h);
            const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 12)));
            errdefer self.allocator.free(path);

            return Candidate{
                .artifact_hash = hash,
                .name = name,
                .version = version,
                .kind = kind,
                .target = target,
                .lua_abi = lua_abi,
                .lua_api = lua_api,
                .runtime = runtime,
                .runtime_artifact_hash = runtime_artifact_hash,
                .resolver = resolver,
                .source = source,
                .recipe_hash = recipe_hash,
                .path = path,
            };
        }

        return null;
    }

    pub fn findCandidates(self: StoreDriver, query: ArtifactQuery) ![]Candidate {
        var candidates = std.ArrayList(Candidate).empty;
        errdefer {
            for (candidates.items) |*candidate| candidate.deinit(self.allocator);
            candidates.deinit(self.allocator);
        }

        // Build dynamic WHERE clause
        var where_parts = std.ArrayList([]const u8).empty;
        defer where_parts.deinit(self.allocator);
        try where_parts.append(self.allocator, if (query.case_insensitive_name) "lower(name) = lower(?)" else "name = ?");
        if (query.resolver) |_| try where_parts.append(self.allocator, "resolver = ?");
        if (query.kind) |_| try where_parts.append(self.allocator, "kind = ?");
        if (query.target) |_| {
            if (query.kind != null and query.kind.? == .runtime) {
                try where_parts.append(self.allocator, "target = ?");
            } else {
                try where_parts.append(self.allocator, "(target = ? OR target = 'any' OR target = '')");
            }
        }
        if (query.lua_abi) |_| try where_parts.append(self.allocator, "lua_abi = ?");
        if (query.lua_api) |_| try where_parts.append(self.allocator, "lua_api = ?");
        if (query.runtime) |_| try where_parts.append(self.allocator, "runtime = ?");
        if (query.runtime_artifact_hash) |_| try where_parts.append(self.allocator, "runtime_artifact_hash = ?");
        if (query.native_compat_required) |_| try where_parts.append(self.allocator, "native_compat_required = ?");
        if (query.recipe_hash) |_| try where_parts.append(self.allocator, "recipe_hash = ?");

        const where_clause = try std.mem.join(self.allocator, " AND ", where_parts.items);
        defer self.allocator.free(where_clause);

        const order_by = if (query.target != null)
            "ORDER BY version DESC, (CASE WHEN target = ? THEN 1 WHEN target = 'any' THEN 2 ELSE 3 END) ASC, artifact_hash ASC"
        else
            "ORDER BY version DESC, artifact_hash ASC";

        const sql_text = try std.fmt.allocPrint(self.allocator, "SELECT artifact_hash, name, version, kind, target, lua_abi, lua_api, runtime, runtime_artifact_hash, resolver, source, recipe_hash, path, registry FROM artifacts WHERE {s} {s};", .{ where_clause, order_by });
        defer self.allocator.free(sql_text);
        const sql = try self.allocator.dupeZ(u8, sql_text);
        defer self.allocator.free(sql);

        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        var param_idx: c_int = 1;
        _ = c.sqlite3_bind_text(stmt, param_idx, query.name.ptr, @intCast(query.name.len), transient);
        param_idx += 1;
        if (query.resolver) |r| {
            _ = c.sqlite3_bind_text(stmt, param_idx, r.ptr, @intCast(r.len), transient);
            param_idx += 1;
        }
        if (query.kind) |k| {
            const kind_str = @tagName(k);
            _ = c.sqlite3_bind_text(stmt, param_idx, kind_str.ptr, @intCast(kind_str.len), transient);
            param_idx += 1;
        }
        if (query.target) |t| {
            _ = c.sqlite3_bind_text(stmt, param_idx, t.ptr, @intCast(t.len), transient);
            param_idx += 1;
        }
        if (query.lua_abi) |a| {
            _ = c.sqlite3_bind_text(stmt, param_idx, a.ptr, @intCast(a.len), transient);
            param_idx += 1;
        }
        if (query.lua_api) |a| {
            _ = c.sqlite3_bind_text(stmt, param_idx, a.ptr, @intCast(a.len), transient);
            param_idx += 1;
        }
        if (query.runtime) |r| {
            _ = c.sqlite3_bind_text(stmt, param_idx, r.ptr, @intCast(r.len), transient);
            param_idx += 1;
        }
        if (query.runtime_artifact_hash) |h| {
            _ = c.sqlite3_bind_text(stmt, param_idx, h.ptr, @intCast(h.len), transient);
            param_idx += 1;
        }
        if (query.native_compat_required) |n| {
            _ = c.sqlite3_bind_int(stmt, param_idx, if (n) 1 else 0);
            param_idx += 1;
        }
        if (query.recipe_hash) |h| {
            _ = c.sqlite3_bind_text(stmt, param_idx, h.ptr, @intCast(h.len), transient);
            param_idx += 1;
        }
        if (query.target) |t| {
            _ = c.sqlite3_bind_text(stmt, param_idx, t.ptr, @intCast(t.len), transient);
            param_idx += 1;
        }

        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const hash = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
            errdefer self.allocator.free(hash);
            const name = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 1)));
            errdefer self.allocator.free(name);
            const version = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 2)));
            errdefer self.allocator.free(version);
            const kind = try manifest.Kind.from_string(std.mem.span(c.sqlite3_column_text(stmt, 3)));
            const target = if (c.sqlite3_column_text(stmt, 4)) |t| try self.allocator.dupe(u8, std.mem.span(t)) else null;
            errdefer if (target) |t| self.allocator.free(t);
            const lua_abi = if (c.sqlite3_column_text(stmt, 5)) |a| try self.allocator.dupe(u8, std.mem.span(a)) else null;
            errdefer if (lua_abi) |a| self.allocator.free(a);
            const lua_api = if (c.sqlite3_column_text(stmt, 6)) |a| try self.allocator.dupe(u8, std.mem.span(a)) else null;
            errdefer if (lua_api) |a| self.allocator.free(a);
            const runtime = if (c.sqlite3_column_text(stmt, 7)) |r| try self.allocator.dupe(u8, std.mem.span(r)) else null;
            errdefer if (runtime) |r| self.allocator.free(r);
            const runtime_artifact_hash = if (c.sqlite3_column_text(stmt, 8)) |h| try self.allocator.dupe(u8, std.mem.span(h)) else null;
            errdefer if (runtime_artifact_hash) |h| self.allocator.free(h);
            const resolver = if (c.sqlite3_column_text(stmt, 9)) |r| try self.allocator.dupe(u8, std.mem.span(r)) else null;
            errdefer if (resolver) |r| self.allocator.free(r);
            const source = if (c.sqlite3_column_text(stmt, 10)) |s| try self.allocator.dupe(u8, std.mem.span(s)) else null;
            errdefer if (source) |s| self.allocator.free(s);
            const recipe_hash = if (c.sqlite3_column_text(stmt, 11)) |h| try self.allocator.dupe(u8, std.mem.span(h)) else null;
            errdefer if (recipe_hash) |h| self.allocator.free(h);
            const path = try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 12)));
            errdefer self.allocator.free(path);
            const registry = if (c.sqlite3_column_text(stmt, 13)) |r| try self.allocator.dupe(u8, std.mem.span(r)) else null;
            errdefer if (registry) |r| self.allocator.free(r);

            try candidates.append(self.allocator, .{
                .artifact_hash = hash,
                .name = name,
                .version = version,
                .kind = kind,
                .target = target,
                .lua_abi = lua_abi,
                .lua_api = lua_api,
                .runtime = runtime,
                .runtime_artifact_hash = runtime_artifact_hash,
                .resolver = resolver,
                .source = source,
                .recipe_hash = recipe_hash,
                .registry = registry,
                .path = path,
            });
        }

        return try candidates.toOwnedSlice(self.allocator);
    }

    // Legacy alias for backward compatibility during transition
    pub fn find_candidates(self: StoreDriver, pkg_name: []const u8) ![]Candidate {
        return self.findCandidates(.{ .name = pkg_name });
    }

    pub fn get_artifact_path(self: StoreDriver, artifact_hash: []const u8) !?[]const u8 {
        const sql = "SELECT path FROM artifacts WHERE artifact_hash = ? LIMIT 1;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK) return error.SQLitePrepareError;
        defer _ = c.sqlite3_finalize(stmt);

        const transient = moonstone_sqlite_transient_ptr;
        _ = c.sqlite3_bind_text(stmt, 1, artifact_hash.ptr, @intCast(artifact_hash.len), transient);

        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            return try self.allocator.dupe(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)));
        }
        return null;
    }

    /// Returns the consumable package payload, never the CAS metadata root.
    ///
    /// Store entries contain `manifest.toml`, provenance, and the immutable
    /// package payload beneath `files/`.  Projection and execution code must
    /// use this method when it needs a package root visible to consumers.
    pub fn getArtifactPayloadPath(self: StoreDriver, artifact_hash: []const u8) !?[]const u8 {
        const root = try self.get_artifact_path(artifact_hash) orelse return null;
        defer self.allocator.free(root);
        return try std.fs.path.join(self.allocator, &.{ root, "files" });
    }
};
