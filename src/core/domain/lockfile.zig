const std = @import("std");
const toml = @import("toml");
const writeTomlString = @import("toml_string.zig").write;
const writeTomlField = @import("toml_string.zig").field;
const manifest = @import("manifest.zig");
const Kind = manifest.Kind;
const replay_mod = @import("replay_contract.zig");
const moonstone_version = @import("moonstone_version.zig");
const version_incompatibility = @import("../diagnostics/version_incompatibility.zig");

/// The highest `lockfile_version` this Moonstone reads.
pub const max_supported_version: u32 = 3;

pub const LockEntry = struct {
    /// Stable semantic identity for one target-specific realization. This is
    /// intentionally independent of TOML ordering and formatting.
    realization_hash: []const u8 = &.{},
    name: []const u8 = &.{},
    version: []const u8 = &.{},
    kind: Kind = .script,
    source_hash: []const u8 = &.{},
    recipe_hash: []const u8 = &.{},
    plan_schema: []const u8 = &.{},
    plan_hash: []const u8 = &.{},
    artifact_hash: []const u8 = &.{},
    runtime: []const u8 = &.{},
    lua_abi: []const u8 = &.{},
    target: []const u8 = &.{},
    constellation: []const u8 = &.{},
    source: []const u8 = &.{},
    source_kind: []const u8 = &.{},
    source_payload: []const u8 = &.{},
    source_url: []const u8 = &.{},
    rockspec: []const u8 = &.{},
    rockspec_hash: []const u8 = &.{},
    rockspec_payload: []const u8 = &.{},
    resolver: []const u8 = &.{},
    registry: []const u8 = &.{},
    link_mode: []const u8 = &.{},
    reproducible: bool = true,
    roles: []const []const u8 = &.{},
    /// Build-only package names required while replaying this realization from
    /// source. These are not linked into the project runtime environment.
    build_dependencies: []const []const u8 = &.{},
    /// Tool scopes this realization was realized for, by the tool's package
    /// name. Set only on a realization built for a tool's own interpreter when
    /// that interpreter has another Lua ABI than the profile's (`lua_abi` is
    /// then the tool's ABI). Such a realization is linked into those tools'
    /// scopes only, never into the project environment, and may share its
    /// package name with the profile's own realization of the same package.
    /// Empty (and absent from the file and the realization hash) otherwise.
    scopes: []const []const u8 = &.{},
    replay_mode: replay_mod.ReplayMode = .artifact_only,
    replay_contract: ?replay_mod.ReplayContract = null,

    pub fn deinit(self: LockEntry, allocator: std.mem.Allocator) void {
        if (self.realization_hash.len > 0) allocator.free(self.realization_hash);
        if (self.name.len > 0) allocator.free(self.name);
        if (self.version.len > 0) allocator.free(self.version);
        if (self.source_hash.len > 0) allocator.free(self.source_hash);
        if (self.recipe_hash.len > 0) allocator.free(self.recipe_hash);
        if (self.plan_schema.len > 0) allocator.free(self.plan_schema);
        if (self.plan_hash.len > 0) allocator.free(self.plan_hash);
        if (self.artifact_hash.len > 0) allocator.free(self.artifact_hash);
        if (self.runtime.len > 0) allocator.free(self.runtime);
        if (self.lua_abi.len > 0) allocator.free(self.lua_abi);
        if (self.target.len > 0) allocator.free(self.target);
        if (self.constellation.len > 0) allocator.free(self.constellation);
        if (self.source.len > 0) allocator.free(self.source);
        if (self.source_kind.len > 0) allocator.free(self.source_kind);
        if (self.source_payload.len > 0) allocator.free(self.source_payload);
        if (self.source_url.len > 0) allocator.free(self.source_url);
        if (self.rockspec.len > 0) allocator.free(self.rockspec);
        if (self.rockspec_hash.len > 0) allocator.free(self.rockspec_hash);
        if (self.rockspec_payload.len > 0) allocator.free(self.rockspec_payload);
        if (self.resolver.len > 0) allocator.free(self.resolver);
        if (self.registry.len > 0) allocator.free(self.registry);
        if (self.link_mode.len > 0) allocator.free(self.link_mode);
        for (self.roles) |g| allocator.free(g);
        if (self.roles.len > 0) allocator.free(self.roles);
        for (self.build_dependencies) |dependency| allocator.free(dependency);
        if (self.build_dependencies.len > 0) allocator.free(self.build_dependencies);
        for (self.scopes) |scope| allocator.free(scope);
        if (self.scopes.len > 0) allocator.free(self.scopes);
        if (self.replay_contract) |rc| {
            var mut_rc = rc;
            mut_rc.deinit(allocator);
        }
    }
};

const res_profile = @import("resolution_profile.zig");

pub const LockFile = struct {
    version: u32 = 3,
    /// The Moonstone version that last changed this lockfile's content
    /// (`generated_by`). Informational: it is not part of any realization
    /// hash, and a reader uses it only to explain a lockfile it cannot read.
    generated_by: ?[]const u8 = null,
    packages: std.ArrayList(LockEntry) = .empty,
    profiles: std.ArrayList(res_profile.ResolutionProfile) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) LockFile {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *LockFile) void {
        if (self.generated_by) |text| self.allocator.free(text);
        for (self.packages.items) |entry| {
            entry.deinit(self.allocator);
        }
        self.packages.deinit(self.allocator);
        for (self.profiles.items) |p| {
            p.deinit(self.allocator);
        }
        self.profiles.deinit(self.allocator);
    }

    pub fn findProfile(self: *const LockFile, target: []const u8, runtime: []const u8, lua_abi: ?[]const u8) ?*const res_profile.ResolutionProfile {
        for (self.profiles.items) |*prof| {
            if (res_profile.matchesProfile(prof, target, runtime, lua_abi)) {
                return prof;
            }
        }
        return null;
    }

    pub fn findProfileById(self: *const LockFile, id: []const u8) ?*const res_profile.ResolutionProfile {
        for (self.profiles.items) |*profile| {
            if (std.mem.eql(u8, profile.id, id)) return profile;
        }
        return null;
    }

    pub fn findExactProfile(self: *const LockFile, target: []const u8, runtime: []const u8, lua_abi: []const u8) ?*const res_profile.ResolutionProfile {
        for (self.profiles.items) |*profile| {
            if (!std.mem.eql(u8, profile.target, target) or !std.mem.eql(u8, profile.runtime, runtime)) continue;
            if (profile.lua_abi) |profile_abi| {
                if (std.mem.eql(u8, profile_abi, lua_abi)) return profile;
            }
        }
        return null;
    }

    pub fn findRealization(self: *const LockFile, realization_hash: []const u8) ?*const LockEntry {
        for (self.packages.items) |*entry| {
            if (std.mem.eql(u8, entry.realization_hash, realization_hash)) return entry;
        }
        return null;
    }

    pub fn upsertProfile(self: *LockFile, profile: res_profile.ResolutionProfile) !void {
        for (self.profiles.items, 0..) |existing, index| {
            if (!std.mem.eql(u8, existing.id, profile.id)) continue;
            self.profiles.items[index].deinit(self.allocator);
            self.profiles.items[index] = profile;
            return;
        }
        try self.profiles.append(self.allocator, profile);
    }

    /// Removes any realization no profile currently references. v3's
    /// `next_lock` (sync.zig) starts as a full clone of the previous lock
    /// -- preserving every OTHER profile's realizations -- before
    /// upsertProfile() replaces just the profile being resolved this run
    /// with freshly-computed realization_hashes; a package bumped to a new
    /// version by that update leaves its OLD realization sitting in the
    /// file, referenced by nothing. That orphan is not just dead weight:
    /// lockedDependenciesMatch (sync.zig, `moon sync --locked`) matches a
    /// declared dependency's constraint against the FIRST same-name
    /// realization it finds in file order, with no notion of "which
    /// profile is this build for" -- so a stale orphan sorting before the
    /// real one it was superseded by makes `--locked` report a spurious
    /// mismatch even when every profile is genuinely up to date. A no-op
    /// on a v2 lockfile, which has no profiles to check references
    /// against at all (every v2 package would otherwise look "orphaned").
    pub fn pruneUnreferencedRealizations(self: *LockFile) void {
        if (self.version != 3) return;

        var i: usize = 0;
        while (i < self.packages.items.len) {
            const hash = self.packages.items[i].realization_hash;
            var referenced = false;
            outer: for (self.profiles.items) |profile| {
                for (profile.packages) |reference| {
                    if (std.mem.eql(u8, reference.realization_hash, hash)) {
                        referenced = true;
                        break :outer;
                    }
                }
            }
            if (referenced) {
                i += 1;
            } else {
                const old = self.packages.orderedRemove(i);
                old.deinit(self.allocator);
            }
        }
    }

    /// A profile replacement can re-introduce a realization already retained
    /// by another profile (or by the profile being replaced).  The hash is the
    /// complete semantic identity, so retain one canonical record per hash.
    /// Profile references name the hash and therefore need no rewriting.
    pub fn deduplicateRealizations(self: *LockFile) void {
        var i: usize = 0;
        while (i < self.packages.items.len) {
            var duplicate = false;
            for (self.packages.items[0..i]) |existing| {
                if (std.mem.eql(u8, existing.realization_hash, self.packages.items[i].realization_hash)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) {
                const old = self.packages.orderedRemove(i);
                old.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
    }

    /// Use the canonical lock representation as the cloning boundary. This
    /// keeps all target profiles and realization records independent of the
    /// legacy v2 storage layout.
    pub fn clone(self: *const LockFile, allocator: std.mem.Allocator) !LockFile {
        var writer = std.Io.Writer.Allocating.init(allocator);
        defer writer.deinit();
        try self.serialize(allocator, &writer.writer);
        return LockFile.parse(allocator, writer.written());
    }

    /// Profiles are references to realizations, not a second copy of package
    /// records. Validate that every reference resolves to the exact package
    /// identity it declares.
    pub fn validateProfiles(self: *const LockFile) !void {
        for (self.profiles.items) |profile| {
            for (profile.packages) |reference| {
                const entry = self.findRealization(reference.realization_hash) orelse return error.UnknownProfileRealization;
                if (!std.mem.eql(u8, entry.name, reference.package_name) or
                    !std.mem.eql(u8, entry.version, reference.package_version))
                {
                    return error.ProfileRealizationIdentityMismatch;
                }
            }
        }
    }

    pub fn serialize(self: LockFile, allocator: std.mem.Allocator, writer: anytype) !void {
        // Manual serialization to avoid comptime branch limit in toml.serialize
        // when the LockEntry struct has many fields.
        const emit_v3 = self.profiles.items.len > 0;
        try writer.print("lockfile_version = {d}\n", .{if (emit_v3) @as(u32, 3) else @as(u32, 2)});
        if (self.generated_by) |version| try writeTomlField(writer, "generated_by", version);
        try writer.writeAll("\n");
        for (self.packages.items, 0..) |entry, i| {
            if (i > 0) try writer.print("\n", .{});
            if (emit_v3) {
                const computed_hash = if (entry.realization_hash.len == 0) try computeRealizationHash(allocator, entry) else null;
                defer if (computed_hash) |hash| allocator.free(hash);
                const realization_hash = computed_hash orelse entry.realization_hash;
                try writer.print("[[realization]]\n", .{});
                try writeTomlField(writer, "realization_hash", realization_hash);
            } else {
                try writer.print("[[package]]\n", .{});
            }
            try writeTomlField(writer, "name", entry.name);
            try writeTomlField(writer, "version", entry.version);
            try writeTomlField(writer, "kind", @tagName(entry.kind));
            if (entry.source_hash.len > 0) try writeTomlField(writer, "source_hash", entry.source_hash);
            try writeTomlField(writer, "recipe_hash", entry.recipe_hash);
            if (entry.plan_schema.len > 0) try writeTomlField(writer, "plan_schema", entry.plan_schema);
            if (entry.plan_hash.len > 0) try writeTomlField(writer, "plan_hash", entry.plan_hash);
            try writeTomlField(writer, "artifact_hash", entry.artifact_hash);
            try writeTomlField(writer, "replay_mode", entry.replay_mode.toString());
            try writeTomlField(writer, "runtime", entry.runtime);
            try writeTomlField(writer, "lua_abi", entry.lua_abi);
            try writeTomlField(writer, "target", entry.target);
            try writeTomlField(writer, "constellation", entry.constellation);
            if (entry.source.len > 0) try writeTomlField(writer, "source", entry.source);
            if (entry.source_kind.len > 0) try writeTomlField(writer, "source_kind", entry.source_kind);
            if (entry.source_payload.len > 0) try writeTomlField(writer, "source_payload", entry.source_payload);
            if (entry.source_url.len > 0) try writeTomlField(writer, "source_url", entry.source_url);
            if (entry.rockspec.len > 0) try writeTomlField(writer, "rockspec", entry.rockspec);
            if (entry.rockspec_hash.len > 0) try writeTomlField(writer, "rockspec_hash", entry.rockspec_hash);
            if (entry.rockspec_payload.len > 0) try writeTomlField(writer, "rockspec_payload", entry.rockspec_payload);
            if (entry.resolver.len > 0) try writeTomlField(writer, "resolver", entry.resolver);
            if (entry.registry.len > 0) try writeTomlField(writer, "registry", entry.registry);
            if (entry.link_mode.len > 0) try writeTomlField(writer, "link_mode", entry.link_mode);
            if (!entry.reproducible) try writer.print("reproducible = false\n", .{});
            if (entry.roles.len > 0) {
                try writer.print("roles = [", .{});
                for (entry.roles, 0..) |role, j| {
                    if (j > 0) try writer.print(", ", .{});
                    try writeTomlString(writer, role);
                }
                try writer.print("]\n", .{});
            }
            if (entry.build_dependencies.len > 0) {
                try writer.print("build_dependencies = [", .{});
                for (entry.build_dependencies, 0..) |dependency, j| {
                    if (j > 0) try writer.print(", ", .{});
                    try writeTomlString(writer, dependency);
                }
                try writer.print("]\n", .{});
            }
            if (entry.scopes.len > 0) {
                try writer.print("scopes = [", .{});
                for (entry.scopes, 0..) |scope, j| {
                    if (j > 0) try writer.print(", ", .{});
                    try writeTomlString(writer, scope);
                }
                try writer.print("]\n", .{});
            }
        }
        for (self.profiles.items) |profile| {
            try writer.writeAll("\n[[profile]]\n");
            try writeTomlField(writer, "id", profile.id);
            try writeTomlField(writer, "target", profile.target);
            try writeTomlField(writer, "runtime", profile.runtime);
            if (profile.lua_abi) |abi| try writeTomlField(writer, "lua_abi", abi);
            if (profile.requirements_hash) |hash| try writeTomlField(writer, "requirements_hash", hash);
            try writer.print("packages = [", .{});
            for (profile.packages, 0..) |package, index| {
                if (index > 0) try writer.print(", ", .{});
                try writer.writeAll("{ name = ");
                try writeTomlString(writer, package.package_name);
                try writer.writeAll(", version = ");
                try writeTomlString(writer, package.package_version);
                try writer.writeAll(", realization_hash = ");
                try writeTomlString(writer, package.realization_hash);
                try writer.writeAll(" }");
            }
            try writer.print("]\nedges = [", .{});
            for (profile.edges, 0..) |edge, index| {
                if (index > 0) try writer.print(", ", .{});
                try writer.writeAll("{ from = ");
                try writeTomlString(writer, edge.from_package);
                try writer.writeAll(", to = ");
                try writeTomlString(writer, edge.to_package);
                try writer.writeAll(", constraint = ");
                try writeTomlString(writer, edge.constraint);
                try writer.writeAll(" }");
            }
            try writer.print("]\n", .{});
        }
    }

    /// Parses a lockfile. When this Moonstone cannot read it and a later
    /// Moonstone wrote it (by `generated_by`, or a `lockfile_version` above
    /// `max_supported_version`), the error is
    /// `error.LockfileRequiresNewerMoonstone` and the details are recorded in
    /// `diagnostics.version_incompatibility`.
    pub fn parse(allocator: std.mem.Allocator, content: []const u8) !LockFile {
        return parseContent(allocator, content) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (try diagnoseNewerWriter(allocator, content, err, moonstone_version.running)) {
                return error.LockfileRequiresNewerMoonstone;
            }
            return err;
        };
    }

    fn parseContent(allocator: std.mem.Allocator, content: []const u8) !LockFile {
        if (content.len == 0) return LockFile.init(allocator);
        var parser = toml.Parser(toml.Table).init(allocator);
        defer parser.deinit();

        var res = try parser.parseString(content);
        defer res.deinit();

        const root = res.value;
        var lf = LockFile.init(allocator);
        errdefer lf.deinit();

        const lockfile_version: u32 = blk: {
            if (root.get("lockfile_version")) |value| {
                if (value != .integer or value.integer < 2 or value.integer > max_supported_version) return error.UnsupportedLockfileVersion;
                break :blk @intCast(value.integer);
            }
            break :blk 2;
        };
        lf.version = lockfile_version;
        if (root.get("generated_by")) |value| {
            if (value != .string) return error.InvalidLockFile;
            lf.generated_by = try allocator.dupe(u8, value.string);
        }

        if (lockfile_version == 3 and root.get("package") != null) return error.InvalidLockFile;
        if (lockfile_version == 2 and root.get("realization") != null) return error.InvalidLockFile;
        const entry_key = if (lockfile_version == 3) "realization" else "package";

        if (root.get(entry_key)) |v| {
            if (v != .array) return error.InvalidLockFile;
            for (v.array.items) |pkg_val| {
                const t = pkg_val.table;

                // Helper to get optional string
                const getStr = struct {
                    fn get(table: *toml.Table, key: []const u8) ?[]const u8 {
                        if (table.get(key)) |val| {
                            if (val == .string) return val.string;
                        }
                        return null;
                    }
                }.get;

                const reproducible = blk: {
                    const rep = t.get("reproducible");
                    if (rep) |r| {
                        if (r == .boolean) break :blk r.boolean;
                    }
                    break :blk true;
                };

                const source_kind = getStr(t, "source_kind") orelse "";
                const parsed_replay_mode = if (getStr(t, "replay_mode")) |mode_str|
                    replay_mod.ReplayMode.fromString(mode_str)
                else if (std.mem.eql(u8, source_kind, "copy_lua") or
                    std.mem.eql(u8, source_kind, "builtin") or
                    std.mem.eql(u8, source_kind, "luarocks_src_rock") or
                    std.mem.eql(u8, source_kind, "upstream_archive") or
                    source_kind.len == 0)
                    replay_mod.ReplayMode.portable_source
                else
                    replay_mod.ReplayMode.artifact_only;

                try lf.packages.append(allocator, .{
                    .realization_hash = if (getStr(t, "realization_hash")) |s| try allocator.dupe(u8, s) else &.{},
                    .name = try allocator.dupe(u8, getStr(t, "name") orelse return error.MissingName),
                    .version = try allocator.dupe(u8, getStr(t, "version") orelse return error.MissingVersion),
                    .kind = try Kind.from_string(getStr(t, "kind") orelse return error.MissingKind),
                    .source_hash = if (getStr(t, "source_hash")) |s| try allocator.dupe(u8, s) else &.{},
                    .recipe_hash = try allocator.dupe(u8, getStr(t, "recipe_hash") orelse return error.MissingRecipeHash),
                    .plan_schema = if (getStr(t, "plan_schema")) |p| try allocator.dupe(u8, p) else &.{},
                    .plan_hash = if (getStr(t, "plan_hash")) |p| try allocator.dupe(u8, p) else &.{},
                    .artifact_hash = try allocator.dupe(u8, getStr(t, "artifact_hash") orelse return error.MissingArtifactHash),
                    .runtime = try allocator.dupe(u8, getStr(t, "runtime") orelse return error.MissingRuntime),
                    .lua_abi = try allocator.dupe(u8, getStr(t, "lua_abi") orelse return error.MissingLuaAbi),
                    .target = try allocator.dupe(u8, getStr(t, "target") orelse return error.MissingTarget),
                    .constellation = if (getStr(t, "constellation")) |c| try allocator.dupe(u8, c) else try allocator.dupe(u8, "default"),
                    .source = if (getStr(t, "source")) |s| try allocator.dupe(u8, s) else &.{},
                    .source_kind = if (getStr(t, "source_kind")) |s| try allocator.dupe(u8, s) else &.{},
                    .source_payload = if (getStr(t, "source_payload")) |s| try allocator.dupe(u8, s) else &.{},
                    .source_url = if (getStr(t, "source_url")) |s| try allocator.dupe(u8, s) else &.{},
                    .rockspec = if (getStr(t, "rockspec")) |s| try allocator.dupe(u8, s) else &.{},
                    .rockspec_hash = if (getStr(t, "rockspec_hash")) |s| try allocator.dupe(u8, s) else &.{},
                    .rockspec_payload = if (getStr(t, "rockspec_payload")) |s| try allocator.dupe(u8, s) else &.{},
                    .resolver = if (getStr(t, "resolver")) |s| try allocator.dupe(u8, s) else &.{},
                    .registry = if (getStr(t, "registry")) |s| try allocator.dupe(u8, s) else &.{},
                    .link_mode = if (getStr(t, "link_mode")) |s| try allocator.dupe(u8, s) else &.{},
                    .reproducible = reproducible,
                    .replay_mode = parsed_replay_mode,
                    .roles = blk: {
                        if (t.get("roles")) |g| {
                            if (g == .array) {
                                var list = std.ArrayList([]const u8).empty;
                                for (g.array.items) |item| {
                                    if (item == .string) {
                                        try list.append(allocator, try allocator.dupe(u8, item.string));
                                    }
                                }
                                break :blk try list.toOwnedSlice(allocator);
                            }
                        }
                        break :blk &.{};
                    },
                    .build_dependencies = blk: {
                        if (t.get("build_dependencies")) |dependencies| {
                            if (dependencies == .array) {
                                var list = std.ArrayList([]const u8).empty;
                                for (dependencies.array.items) |item| {
                                    if (item != .string) return error.InvalidLockFile;
                                    try list.append(allocator, try allocator.dupe(u8, item.string));
                                }
                                break :blk try list.toOwnedSlice(allocator);
                            }
                            return error.InvalidLockFile;
                        }
                        break :blk &.{};
                    },
                    .scopes = blk: {
                        if (t.get("scopes")) |scopes| {
                            if (scopes != .array) return error.InvalidLockFile;
                            var list = std.ArrayList([]const u8).empty;
                            for (scopes.array.items) |item| {
                                if (item != .string) return error.InvalidLockFile;
                                try list.append(allocator, try allocator.dupe(u8, item.string));
                            }
                            break :blk try list.toOwnedSlice(allocator);
                        }
                        break :blk &.{};
                    },
                });

                var entry = &lf.packages.items[lf.packages.items.len - 1];
                const expected_hash = try computeRealizationHash(allocator, entry.*);
                if (entry.realization_hash.len == 0) {
                    entry.realization_hash = expected_hash;
                } else {
                    defer allocator.free(expected_hash);
                    if (!std.mem.eql(u8, entry.realization_hash, expected_hash)) return error.RealizationHashMismatch;
                }
            }
        }

        if (root.get("profile")) |value| {
            if (value != .array) return error.InvalidLockFile;
            for (value.array.items) |profile_value| {
                if (profile_value != .table) return error.InvalidLockFile;
                const table = profile_value.table;
                const id = table.get("id") orelse return error.InvalidLockFile;
                const target = table.get("target") orelse return error.InvalidLockFile;
                const runtime = table.get("runtime") orelse return error.InvalidLockFile;
                if (id != .string or target != .string or runtime != .string) return error.InvalidLockFile;
                const requirements = table.get("requirements_hash");
                if (requirements) |hash| {
                    if (hash != .string or hash.string.len != 67 or !std.mem.startsWith(u8, hash.string, "b3:")) return error.InvalidLockFile;
                    for (hash.string[3..]) |c| if (!std.ascii.isHex(c)) return error.InvalidLockFile;
                }
                var packages = std.ArrayList(res_profile.ProfilePackageRef).empty;
                errdefer {
                    for (packages.items) |package| package.deinit(allocator);
                    packages.deinit(allocator);
                }
                if (table.get("packages")) |packages_value| {
                    if (packages_value != .array) return error.InvalidLockFile;
                    for (packages_value.array.items) |package_value| {
                        if (package_value != .table) return error.InvalidLockFile;
                        const package_table = package_value.table;
                        const name = package_table.get("name") orelse return error.InvalidLockFile;
                        const version = package_table.get("version") orelse return error.InvalidLockFile;
                        const hash = package_table.get("realization_hash") orelse return error.InvalidLockFile;
                        if (name != .string or version != .string or hash != .string) return error.InvalidLockFile;
                        try packages.append(allocator, .{ .package_name = try allocator.dupe(u8, name.string), .package_version = try allocator.dupe(u8, version.string), .realization_hash = try allocator.dupe(u8, hash.string) });
                    }
                }
                var edges = std.ArrayList(res_profile.DependencyEdge).empty;
                errdefer {
                    for (edges.items) |edge| edge.deinit(allocator);
                    edges.deinit(allocator);
                }
                if (table.get("edges")) |edges_value| {
                    if (edges_value != .array) return error.InvalidLockFile;
                    for (edges_value.array.items) |edge_value| {
                        if (edge_value != .table) return error.InvalidLockFile;
                        const edge_table = edge_value.table;
                        const from = edge_table.get("from") orelse return error.InvalidLockFile;
                        const to = edge_table.get("to") orelse return error.InvalidLockFile;
                        if (from != .string or to != .string) return error.InvalidLockFile;
                        const constraint = if (edge_table.get("constraint")) |item| item.string else "";
                        try edges.append(allocator, .{ .from_package = try allocator.dupe(u8, from.string), .to_package = try allocator.dupe(u8, to.string), .constraint = if (constraint.len > 0) try allocator.dupe(u8, constraint) else "" });
                    }
                }
                try lf.profiles.append(allocator, .{
                    .id = try allocator.dupe(u8, id.string),
                    .target = try allocator.dupe(u8, target.string),
                    .runtime = try allocator.dupe(u8, runtime.string),
                    .lua_abi = if (table.get("lua_abi")) |abi| try allocator.dupe(u8, abi.string) else null,
                    .requirements_hash = if (requirements) |hash| try allocator.dupe(u8, hash.string) else null,
                    .packages = try packages.toOwnedSlice(allocator),
                    .edges = try edges.toOwnedSlice(allocator),
                });
            }
        }

        if (lockfile_version == 3) try lf.validateProfiles();
        return lf;
    }

    /// The realization of `name` the project itself uses. A tool-scoped
    /// realization (see `LockEntry.scopes`) is returned only when it is the
    /// package's sole realization.
    pub fn find(self: *const LockFile, name: []const u8) ?*const LockEntry {
        var scoped: ?*const LockEntry = null;
        for (self.packages.items) |*entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            if (entry.scopes.len == 0) return entry;
            if (scoped == null) scoped = entry;
        }
        return scoped;
    }

    pub fn findIgnoreCase(self: *const LockFile, name: []const u8) ?*const LockEntry {
        var scoped: ?*const LockEntry = null;
        for (self.packages.items) |*entry| {
            if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
            if (entry.scopes.len == 0) return entry;
            if (scoped == null) scoped = entry;
        }
        return scoped;
    }

    pub fn remove(self: *LockFile, name: []const u8) void {
        var i: usize = 0;
        while (i < self.packages.items.len) {
            if (std.mem.eql(u8, self.packages.items[i].name, name)) {
                const old = self.packages.swapRemove(i);
                old.deinit(self.allocator);
            } else {
                i += 1;
            }
        }
    }
};

/// Records why `content` could not be read when a later Moonstone wrote it:
/// its `generated_by` is newer than `running`, or its `lockfile_version` is
/// above `max_supported_version`. Returns whether it recorded anything.
fn diagnoseNewerWriter(allocator: std.mem.Allocator, content: []const u8, cause: anyerror, running: []const u8) !bool {
    const header = (try moonstone_version.readLockfileHeader(allocator, content)) orelse return false;
    defer header.deinit(allocator);
    const newer_writer = if (header.generated_by) |writer| moonstone_version.isNewer(writer, running) else false;
    const newer_format = if (header.lockfile_version) |version| version > max_supported_version else false;
    if (!newer_writer and !newer_format) return false;
    version_incompatibility.record(.{ .lockfile = .{
        .generated_by = header.generated_by,
        .lockfile_version = header.lockfile_version,
        .cause = @errorName(cause),
        .running = running,
    } });
    return true;
}

/// The bytes to write for `lock`, stamped `generated_by` with the running
/// Moonstone. When they differ from `previous` (the lockfile on disk) only in
/// `generated_by`, `previous` is returned unchanged, so re-resolving to the
/// same content with another Moonstone does not rewrite the lockfile.
pub fn render(allocator: std.mem.Allocator, lock: *LockFile, previous: ?[]const u8) ![]u8 {
    return renderAs(allocator, lock, previous, moonstone_version.running);
}

fn renderAs(allocator: std.mem.Allocator, lock: *LockFile, previous: ?[]const u8, writer_version: []const u8) ![]u8 {
    const stamp = try lock.allocator.dupe(u8, writer_version);
    if (lock.generated_by) |old| lock.allocator.free(old);
    lock.generated_by = stamp;

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try lock.serialize(allocator, &output.writer);
    if (previous) |bytes| {
        if (equalIgnoringGeneratedBy(bytes, output.written())) return allocator.dupe(u8, bytes);
    }
    return allocator.dupe(u8, output.written());
}

fn equalIgnoringGeneratedBy(left: []const u8, right: []const u8) bool {
    var left_lines = ContentLines{ .lines = std.mem.splitScalar(u8, left, '\n') };
    var right_lines = ContentLines{ .lines = std.mem.splitScalar(u8, right, '\n') };
    while (true) {
        const l = left_lines.next();
        const r = right_lines.next();
        if (l == null or r == null) return l == null and r == null;
        if (!std.mem.eql(u8, l.?, r.?)) return false;
    }
}

/// The lines of a lockfile without its top-level `generated_by`.
const ContentLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    in_header: bool = true,

    fn next(self: *ContentLines) ?[]const u8 {
        while (self.lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (self.in_header) {
                if (line.len > 0 and line[0] == '[') {
                    self.in_header = false;
                } else if (std.mem.startsWith(u8, line, "generated_by")) {
                    continue;
                }
            }
            return line;
        }
        return null;
    }
};

/// Canonical BLAKE3 identity for a stored realization. The preimage contains
/// only domain facts, never TOML spelling, field ordering, or comments.
pub fn computeRealizationHash(allocator: std.mem.Allocator, entry: LockEntry) ![]const u8 {
    var preimage = std.Io.Writer.Allocating.init(allocator);
    defer preimage.deinit();
    const writer = &preimage.writer;
    try writer.writeAll("moonstone:realization:v1\n");
    try writer.print("name={s}\nversion={s}\nkind={s}\n", .{ entry.name, entry.version, @tagName(entry.kind) });
    try writer.print("source_hash={s}\nrecipe_hash={s}\nplan_schema={s}\nplan_hash={s}\nartifact_hash={s}\n", .{ entry.source_hash, entry.recipe_hash, entry.plan_schema, entry.plan_hash, entry.artifact_hash });
    try writer.print("runtime={s}\nlua_abi={s}\ntarget={s}\nconstellation={s}\n", .{ entry.runtime, entry.lua_abi, entry.target, entry.constellation });
    try writer.print("source={s}\nsource_kind={s}\nsource_payload={s}\nsource_url={s}\n", .{ entry.source, entry.source_kind, entry.source_payload, entry.source_url });
    try writer.print("rockspec={s}\nrockspec_hash={s}\nrockspec_payload={s}\n", .{ entry.rockspec, entry.rockspec_hash, entry.rockspec_payload });
    try writer.print("resolver={s}\nregistry={s}\nlink_mode={s}\nreproducible={}\nreplay_mode={s}\n", .{ entry.resolver, entry.registry, entry.link_mode, entry.reproducible, entry.replay_mode.toString() });

    const roles = try allocator.alloc([]const u8, entry.roles.len);
    defer allocator.free(roles);
    @memcpy(roles, entry.roles);
    std.mem.sort([]const u8, roles, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (roles) |role| try writer.print("role={s}\n", .{role});

    const build_dependencies = try allocator.alloc([]const u8, entry.build_dependencies.len);
    defer allocator.free(build_dependencies);
    @memcpy(build_dependencies, entry.build_dependencies);
    std.mem.sort([]const u8, build_dependencies, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (build_dependencies) |dependency| try writer.print("build_dependency={s}\n", .{dependency});

    // Absent for every realization that is not tool-scoped, so the identity
    // of existing realizations (and existing lockfiles) is unchanged.
    const scopes = try allocator.alloc([]const u8, entry.scopes.len);
    defer allocator.free(scopes);
    @memcpy(scopes, entry.scopes);
    std.mem.sort([]const u8, scopes, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (scopes) |scope| try writer.print("scope={s}\n", .{scope});

    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(preimage.written(), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, "b3:{s}", .{&hex});
}

test "lockfile roundtrip" {
    const allocator = std.testing.allocator;
    const content =
        \\[[package]]
        \\name = "inspect"
        \\version = "3.1.3"
        \\kind = "lib"
        \\source_hash = "b3:..."
        \\recipe_hash = "b3:..."
        \\artifact_hash = "b3:..."
        \\runtime = "lua54"
        \\lua_abi = "lua54"
        \\target = "native"
        \\constellation = "default"
        \\source = "registry"
        \\source_kind = "luarocks_src_rock"
        \\source_payload = "sources/inspect-3.1.3-1.src.rock"
        \\rockspec = "https://luarocks.org/inspect-3.1.3-1.rockspec"
        \\rockspec_hash = "b3:rockspec123"
        \\rockspec_payload = "sources/inspect-3.1.3-1.rockspec"
        \\link_mode = ""
        \\reproducible = true
        \\
        \\[[package]]
        \\name = "my-lib"
        \\version = "0.1.0"
        \\kind = "lib"
        \\artifact_hash = "b3:abc123"
        \\source_hash = "b3:src456"
        \\recipe_hash = "b3:rcp789"
        \\runtime = "lua54"
        \\lua_abi = "lua54"
        \\target = "native"
        \\constellation = "default"
        \\source = "link:my-lib"
        \\link_mode = "live"
        \\reproducible = false
        \\
    ;

    var lf = try LockFile.parse(allocator, content);
    defer lf.deinit();

    try std.testing.expectEqual(2, lf.packages.items.len);
    try std.testing.expectEqualStrings("inspect", lf.packages.items[0].name);
    try std.testing.expectEqualStrings("luarocks_src_rock", lf.packages.items[0].source_kind);
    try std.testing.expectEqualStrings("sources/inspect-3.1.3-1.src.rock", lf.packages.items[0].source_payload);
    try std.testing.expectEqualStrings("https://luarocks.org/inspect-3.1.3-1.rockspec", lf.packages.items[0].rockspec);
    try std.testing.expectEqualStrings("b3:rockspec123", lf.packages.items[0].rockspec_hash);
    try std.testing.expectEqualStrings("sources/inspect-3.1.3-1.rockspec", lf.packages.items[0].rockspec_payload);
    try std.testing.expectEqualStrings("link:my-lib", lf.packages.items[1].source);
    try std.testing.expectEqual(@as(usize, 0), lf.packages.items[1].source_payload.len);
    try std.testing.expectEqual(false, lf.packages.items[1].reproducible);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try lf.serialize(allocator, &aw.writer);
    try aw.writer.flush();

    var lf2 = try LockFile.parse(allocator, aw.written());
    defer lf2.deinit();

    try std.testing.expectEqualStrings(lf.packages.items[0].name, lf2.packages.items[0].name);
    try std.testing.expectEqualStrings(lf.packages.items[0].source_payload, lf2.packages.items[0].source_payload);
    try std.testing.expectEqualStrings(lf.packages.items[0].rockspec_hash, lf2.packages.items[0].rockspec_hash);
    try std.testing.expectEqualStrings(lf.packages.items[0].rockspec_payload, lf2.packages.items[0].rockspec_payload);
    try std.testing.expectEqual(lf.packages.items[1].reproducible, lf2.packages.items[1].reproducible);
}

test "lockfile findIgnoreCase matches LuaRocks canonical casing" {
    const allocator = std.testing.allocator;
    const content =
        \\[[package]]
        \\name = "LuaSec"
        \\version = "1.3.2-1"
        \\kind = "lib"
        \\source_hash = "b3:src"
        \\recipe_hash = "b3:recipe"
        \\artifact_hash = "b3:artifact"
        \\runtime = "5.4"
        \\lua_abi = "5.4"
        \\target = "native"
        \\constellation = "default"
        \\resolver = "rocks"
        \\
    ;

    var lf = try LockFile.parse(allocator, content);
    defer lf.deinit();

    try std.testing.expect(lf.find("luasec") == null);
    const entry = lf.findIgnoreCase("luasec") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("LuaSec", entry.name);
}

test "realization lockfile v3 validates profile references" {
    const allocator = std.testing.allocator;
    var entry = LockEntry{
        .name = try allocator.dupe(u8, "demo"),
        .version = try allocator.dupe(u8, "1.0.0"),
        .kind = .lib,
        .recipe_hash = try allocator.dupe(u8, "b3:recipe"),
        .artifact_hash = try allocator.dupe(u8, "b3:artifact"),
        .runtime = try allocator.dupe(u8, "lua@5.4"),
        .lua_abi = try allocator.dupe(u8, "lua54"),
        .target = try allocator.dupe(u8, "x86_64-linux-gnu"),
        .constellation = try allocator.dupe(u8, "default"),
    };
    defer entry.deinit(allocator);
    const realization_hash = try computeRealizationHash(allocator, entry);
    defer allocator.free(realization_hash);
    try std.testing.expect(std.mem.startsWith(u8, realization_hash, "b3:"));
    try std.testing.expectEqual(@as(usize, 67), realization_hash.len);

    const content = try std.fmt.allocPrint(allocator,
        \\lockfile_version = 3
        \\
        \\[[realization]]
        \\realization_hash = "{s}"
        \\name = "demo"
        \\version = "1.0.0"
        \\kind = "lib"
        \\recipe_hash = "b3:recipe"
        \\artifact_hash = "b3:artifact"
        \\runtime = "lua@5.4"
        \\lua_abi = "lua54"
        \\target = "x86_64-linux-gnu"
        \\constellation = "default"
        \\replay_mode = "artifact_only"
        \\
        \\[[profile]]
        \\id = "x86_64-linux-gnu+lua@5.4+lua54"
        \\target = "x86_64-linux-gnu"
        \\runtime = "lua@5.4"
        \\lua_abi = "lua54"
        \\packages = [{{ name = "demo", version = "1.0.0", realization_hash = "{s}" }}]
        \\edges = []
    , .{ realization_hash, realization_hash });
    defer allocator.free(content);

    var lock = try LockFile.parse(allocator, content);
    defer lock.deinit();
    try std.testing.expectEqual(@as(u32, 3), lock.version);
    try std.testing.expect(lock.findRealization(realization_hash) != null);
    try std.testing.expect(lock.findProfileById("x86_64-linux-gnu+lua@5.4+lua54") != null);
}

test "lockfile source_url round-trips through serialize and parse" {
    const toml_text =
        \\[[package]]
        \\name = "moonstone/lua"
        \\version = "5.4.7"
        \\kind = "runtime"
        \\source_hash = "b3:srchash"
        \\recipe_hash = "b3:recipehash"
        \\artifact_hash = "b3:artihash"
        \\runtime = "lua54"
        \\lua_abi = "lua54"
        \\target = "native"
        \\constellation = "default"
        \\resolver = "moonstone"
        \\source = "registry"
        \\source_kind = "puc_lua_source"
        \\source_payload = "sources/source.tar.gz"
        \\source_url = "https://registry.moonstone.sh/registry/v0/blobs/b3/so/ur/cehash.tar.gz"
    ;

    var lf = try LockFile.parse(std.testing.allocator, toml_text);
    defer lf.deinit();

    try std.testing.expectEqual(@as(usize, 1), lf.packages.items.len);
    const entry = lf.packages.items[0];
    try std.testing.expectEqualStrings("puc_lua_source", entry.source_kind);
    try std.testing.expectEqualStrings("sources/source.tar.gz", entry.source_payload);
    try std.testing.expectEqualStrings("https://registry.moonstone.sh/registry/v0/blobs/b3/so/ur/cehash.tar.gz", entry.source_url);

    // Serialize and re-parse
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try lf.serialize(std.testing.allocator, &aw.writer);
    try aw.writer.flush();
    const serialized = aw.writer.buffer[0..aw.writer.end];

    var lf2 = try LockFile.parse(std.testing.allocator, serialized);
    defer lf2.deinit();

    try std.testing.expectEqual(@as(usize, 1), lf2.packages.items.len);
    const entry2 = lf2.packages.items[0];
    try std.testing.expectEqualStrings("puc_lua_source", entry2.source_kind);
    try std.testing.expectEqualStrings("sources/source.tar.gz", entry2.source_payload);
    try std.testing.expectEqualStrings("https://registry.moonstone.sh/registry/v0/blobs/b3/so/ur/cehash.tar.gz", entry2.source_url);

    // Assert: no absolute filesystem paths in serialized lockfile
    try std.testing.expect(std.mem.indexOf(u8, serialized, "/Users/") == null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "/home/") == null);
}

test "lockfile Windows link sources round trip escaped paths" {
    const input = "[[package]]\nname = \"linked\"\nversion = \"0.1.0\"\nkind = \"script\"\nrecipe_hash = \"b3:recipe\"\nartifact_hash = \"b3:artifact\"\nruntime = \"\"\nlua_abi = \"\"\ntarget = \"native\"\nsource = 'C:\\Users\\Lua ü\\source \"quoted\"'\n";
    var lock = try LockFile.parse(std.testing.allocator, input);
    defer lock.deinit();
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try lock.serialize(std.testing.allocator, &output.writer);
    var reparsed = try LockFile.parse(std.testing.allocator, output.writer.buffered());
    defer reparsed.deinit();
    try std.testing.expectEqualStrings(lock.packages.items[0].source, reparsed.packages.items[0].source);
}

test "tool-scoped realizations round trip and keep unscoped identities unchanged" {
    const allocator = std.testing.allocator;
    const base = LockEntry{
        .name = "luafilesystem",
        .version = "1.9.0-1",
        .kind = .lib,
        .recipe_hash = "b3:recipe",
        .artifact_hash = "b3:artifact51",
        .runtime = "5.1",
        .lua_abi = "5.1",
        .target = "x86_64-linux-gnu",
        .resolver = "rocks",
    };
    // An empty scope list adds nothing to the identity preimage.
    const unscoped_hash = try computeRealizationHash(allocator, base);
    defer allocator.free(unscoped_hash);
    try std.testing.expectEqualStrings("b3:", unscoped_hash[0..3]);

    var scoped = base;
    scoped.artifact_hash = "b3:artifact54";
    scoped.lua_abi = "5.4";
    const scopes = [_][]const u8{"moonstone/ballad"};
    scoped.scopes = &scopes;
    var scoped_unmarked = scoped;
    scoped_unmarked.scopes = &.{};
    const scoped_hash = try computeRealizationHash(allocator, scoped);
    defer allocator.free(scoped_hash);
    const unmarked_hash = try computeRealizationHash(allocator, scoped_unmarked);
    defer allocator.free(unmarked_hash);
    try std.testing.expect(!std.mem.eql(u8, scoped_hash, unmarked_hash));

    var lf = LockFile.init(allocator);
    defer lf.deinit();
    lf.version = 3;
    const scoped_copy = [_][]const u8{try allocator.dupe(u8, "moonstone/ballad")};
    try lf.packages.append(allocator, .{
        .realization_hash = try allocator.dupe(u8, scoped_hash),
        .name = try allocator.dupe(u8, scoped.name),
        .version = try allocator.dupe(u8, scoped.version),
        .kind = .lib,
        .recipe_hash = try allocator.dupe(u8, scoped.recipe_hash),
        .artifact_hash = try allocator.dupe(u8, scoped.artifact_hash),
        .runtime = try allocator.dupe(u8, scoped.runtime),
        .lua_abi = try allocator.dupe(u8, scoped.lua_abi),
        .target = try allocator.dupe(u8, scoped.target),
        .resolver = try allocator.dupe(u8, scoped.resolver),
        .scopes = try allocator.dupe([]const u8, &scoped_copy),
    });
    try lf.packages.append(allocator, .{
        .realization_hash = try allocator.dupe(u8, unscoped_hash),
        .name = try allocator.dupe(u8, base.name),
        .version = try allocator.dupe(u8, base.version),
        .kind = .lib,
        .recipe_hash = try allocator.dupe(u8, base.recipe_hash),
        .artifact_hash = try allocator.dupe(u8, base.artifact_hash),
        .runtime = try allocator.dupe(u8, base.runtime),
        .lua_abi = try allocator.dupe(u8, base.lua_abi),
        .target = try allocator.dupe(u8, base.target),
        .resolver = try allocator.dupe(u8, base.resolver),
    });
    try lf.profiles.append(allocator, .{
        .id = try allocator.dupe(u8, "x86_64-linux-gnu+moonstone/luajit+5.1"),
        .target = try allocator.dupe(u8, "x86_64-linux-gnu"),
        .runtime = try allocator.dupe(u8, "moonstone/luajit"),
        .lua_abi = try allocator.dupe(u8, "5.1"),
        .packages = try allocator.dupe(res_profile.ProfilePackageRef, &.{
            .{ .package_name = try allocator.dupe(u8, "luafilesystem"), .package_version = try allocator.dupe(u8, "1.9.0-1"), .realization_hash = try allocator.dupe(u8, scoped_hash) },
            .{ .package_name = try allocator.dupe(u8, "luafilesystem"), .package_version = try allocator.dupe(u8, "1.9.0-1"), .realization_hash = try allocator.dupe(u8, unscoped_hash) },
        }),
    });

    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try lf.serialize(allocator, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "scopes = [\"moonstone/ballad\"]\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "scopes ="));

    var reparsed = try LockFile.parse(allocator, out.written());
    defer reparsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), reparsed.packages.items[0].scopes.len);
    try std.testing.expectEqualStrings("moonstone/ballad", reparsed.packages.items[0].scopes[0]);
    try std.testing.expectEqualStrings(scoped_hash, reparsed.packages.items[0].realization_hash);
    // The project's own realization wins a by-name lookup.
    try std.testing.expectEqualStrings("5.1", reparsed.find("luafilesystem").?.lua_abi);
    try std.testing.expectEqualStrings("5.1", reparsed.findIgnoreCase("LuaFileSystem").?.lua_abi);
}

fn testLockContent(allocator: std.mem.Allocator, header: []const u8, realization_hash: ?[]const u8) ![]u8 {
    var entry = LockEntry{
        .name = try allocator.dupe(u8, "demo"),
        .version = try allocator.dupe(u8, "1.0.0"),
        .kind = .lib,
        .recipe_hash = try allocator.dupe(u8, "b3:recipe"),
        .artifact_hash = try allocator.dupe(u8, "b3:artifact"),
        .runtime = try allocator.dupe(u8, "lua@5.4"),
        .lua_abi = try allocator.dupe(u8, "lua54"),
        .target = try allocator.dupe(u8, "x86_64-linux-gnu"),
        .constellation = try allocator.dupe(u8, "default"),
        .replay_mode = .artifact_only,
    };
    defer entry.deinit(allocator);
    const computed = try computeRealizationHash(allocator, entry);
    defer allocator.free(computed);
    const hash = realization_hash orelse computed;
    return std.fmt.allocPrint(allocator,
        \\{s}
        \\
        \\[[realization]]
        \\realization_hash = "{s}"
        \\name = "demo"
        \\version = "1.0.0"
        \\kind = "lib"
        \\recipe_hash = "b3:recipe"
        \\artifact_hash = "b3:artifact"
        \\replay_mode = "artifact_only"
        \\runtime = "lua@5.4"
        \\lua_abi = "lua54"
        \\target = "x86_64-linux-gnu"
        \\constellation = "default"
        \\
        \\[[profile]]
        \\id = "x86_64-linux-gnu+lua@5.4+lua54"
        \\target = "x86_64-linux-gnu"
        \\runtime = "lua@5.4"
        \\lua_abi = "lua54"
        \\packages = [{{ name = "demo", version = "1.0.0", realization_hash = "{s}" }}]
        \\edges = []
        \\
    , .{ header, hash, hash });
}

test "generated_by round-trips and stays out of realization identity" {
    const allocator = std.testing.allocator;
    const content = try testLockContent(allocator, "lockfile_version = 3\ngenerated_by = \"0.11.7\"", null);
    defer allocator.free(content);
    var lock = try LockFile.parse(allocator, content);
    defer lock.deinit();
    try std.testing.expectEqualStrings("0.11.7", lock.generated_by.?);

    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    try lock.serialize(allocator, &output.writer);
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "lockfile_version = 3\ngenerated_by = \"0.11.7\"\n\n[[realization]]\n"));
    try std.testing.expectEqualStrings(content, output.written());

    // The same lock without the field has the same realization hashes.
    const unstamped = try testLockContent(allocator, "lockfile_version = 3", null);
    defer allocator.free(unstamped);
    var plain = try LockFile.parse(allocator, unstamped);
    defer plain.deinit();
    try std.testing.expect(plain.generated_by == null);
    try std.testing.expectEqualStrings(plain.packages.items[0].realization_hash, lock.packages.items[0].realization_hash);
}

test "a non-string generated_by is invalid" {
    const allocator = std.testing.allocator;
    const content = try testLockContent(allocator, "lockfile_version = 3\ngenerated_by = 11", null);
    defer allocator.free(content);
    try std.testing.expectError(error.InvalidLockFile, LockFile.parse(allocator, content));
}

test "render stamps changed content and keeps an unchanged lockfile byte for byte" {
    const allocator = std.testing.allocator;
    const previous = try testLockContent(allocator, "lockfile_version = 3\ngenerated_by = \"0.11.7\"", null);
    defer allocator.free(previous);
    var lock = try LockFile.parse(allocator, previous);
    defer lock.deinit();

    // Same content, written by another Moonstone: the file is kept as it is.
    const kept = try renderAs(allocator, &lock, previous, "0.12.0");
    defer allocator.free(kept);
    try std.testing.expectEqualStrings(previous, kept);

    // A lockfile from before generated_by is kept too when nothing changed.
    const legacy = try testLockContent(allocator, "lockfile_version = 3", null);
    defer allocator.free(legacy);
    const legacy_kept = try renderAs(allocator, &lock, legacy, "0.12.0");
    defer allocator.free(legacy_kept);
    try std.testing.expectEqualStrings(legacy, legacy_kept);

    // Changed content records the Moonstone that wrote it.
    allocator.free(lock.packages.items[0].artifact_hash);
    lock.packages.items[0].artifact_hash = try allocator.dupe(u8, "b3:other");
    lock.packages.items[0].realization_hash = blk: {
        allocator.free(lock.packages.items[0].realization_hash);
        break :blk try computeRealizationHash(allocator, lock.packages.items[0]);
    };
    for (lock.profiles.items) |profile| {
        allocator.free(profile.packages[0].realization_hash);
        profile.packages[0].realization_hash = try allocator.dupe(u8, lock.packages.items[0].realization_hash);
    }
    const changed = try renderAs(allocator, &lock, previous, "0.12.0");
    defer allocator.free(changed);
    try std.testing.expect(std.mem.startsWith(u8, changed, "lockfile_version = 3\ngenerated_by = \"0.12.0\"\n"));

    // No previous lockfile: stamped.
    const fresh = try renderAs(allocator, &lock, null, "0.12.0");
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings(changed, fresh);
}

test "a lockfile a newer Moonstone wrote fails with that explanation" {
    const allocator = std.testing.allocator;
    const content = try testLockContent(allocator, "lockfile_version = 3\ngenerated_by = \"99.0.0\"", "b3:written-by-another-preimage");
    defer allocator.free(content);
    try std.testing.expectError(error.RealizationHashMismatch, LockFile.parseContent(allocator, content));
    try std.testing.expect(try diagnoseNewerWriter(allocator, content, error.RealizationHashMismatch, "0.11.7"));
    const recorded = version_incompatibility.take(allocator).?;
    defer recorded.deinit(allocator);
    try std.testing.expectEqualStrings("99.0.0", recorded.lockfile.generated_by.?);
    try std.testing.expectEqualStrings("RealizationHashMismatch", recorded.lockfile.cause);
    try std.testing.expectEqualStrings("0.11.7", recorded.lockfile.running);

    // Through the public entry point.
    try std.testing.expectError(error.LockfileRequiresNewerMoonstone, LockFile.parse(allocator, content));
    if (version_incompatibility.take(allocator)) |taken| taken.deinit(allocator);
}

test "a broken lockfile from the same or an older Moonstone keeps its own error" {
    const allocator = std.testing.allocator;
    const content = try testLockContent(allocator, "lockfile_version = 3\ngenerated_by = \"0.7.1\"", "b3:corrupt");
    defer allocator.free(content);
    try std.testing.expectError(error.RealizationHashMismatch, LockFile.parse(allocator, content));
    const unstamped = try testLockContent(allocator, "lockfile_version = 3", "b3:corrupt");
    defer allocator.free(unstamped);
    try std.testing.expectError(error.RealizationHashMismatch, LockFile.parse(allocator, unstamped));
}

test "a later lockfile_version names the Moonstone that wrote it" {
    const allocator = std.testing.allocator;
    const content =
        \\lockfile_version = 4
        \\generated_by = "1.2.0"
        \\
        \\[[entry]]
        \\name = "demo"
        \\
    ;
    try std.testing.expectError(error.UnsupportedLockfileVersion, LockFile.parseContent(allocator, content));
    try std.testing.expect(try diagnoseNewerWriter(allocator, content, error.UnsupportedLockfileVersion, "0.11.7"));
    const recorded = version_incompatibility.take(allocator).?;
    defer recorded.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, 4), recorded.lockfile.lockfile_version);
    try std.testing.expectEqualStrings("1.2.0", recorded.lockfile.generated_by.?);

    // Without generated_by the format version alone is enough.
    try std.testing.expectError(error.LockfileRequiresNewerMoonstone, LockFile.parse(allocator, "lockfile_version = 4\n"));
    const unnamed = version_incompatibility.take(allocator).?;
    defer unnamed.deinit(allocator);
    try std.testing.expect(unnamed.lockfile.generated_by == null);
}
