const std = @import("std");
const builtin = @import("builtin");
const moonstone = @import("moonstone");
const publication = @import("sync_publication.zig");
const ndjson = @import("ndjson.zig");
const router = @import("../router.zig");
const progress_runtime = @import("../progress.zig");
const task_protocol = @import("../task_protocol.zig");
const profiler = moonstone.diagnostics.profiler;
const external_dependency = moonstone.materialization.external_input;

pub const sync_command = SyncCommand;

const MetadataPrefetchTaskContext = struct {
    io: std.Io,
    reporter: task_protocol.Reporter,
    target: []const u8,
};

fn reportMetadataPrefetchTask(context: ?*anyopaque, event: moonstone.resolution.metadata_prefetch.RocksMetadataPrefetch.TaskEvent) void {
    const task_context: *MetadataPrefetchTaskContext = @ptrCast(@alignCast(context orelse return));
    const version = event.version orelse "*";
    var task_buffer: [384]u8 = undefined;
    const task_id = task_protocol.formatId(&task_buffer, .metadata, task_context.target, "rocks", event.package_name, version) catch return;
    const state: []const u8 = switch (event.state) {
        .started => "fetching",
        .completed => "completed",
        .failed => "failed",
    };
    const revision: u64 = switch (event.state) {
        .started => 1,
        .completed, .failed => 2,
    };
    var message_buffer: [256]u8 = undefined;
    const message = switch (event.kind) {
        .versions => std.fmt.bufPrint(&message_buffer, "{s}: LuaRocks version index", .{event.package_name}) catch return,
        .dependencies => std.fmt.bufPrint(&message_buffer, "{s}@{s}: LuaRocks rockspec", .{ event.package_name, version }) catch return,
    };
    task_context.reporter.report(task_context.io, task_id, revision, state, event.error_name orelse message, .{
        .package = event.package_name,
        .version = version,
        .resolver = "rocks",
        .metadata = @tagName(event.kind),
        .error_name = event.error_name,
    });
}

fn exactVersionForMetadataPrefetch(range: moonstone.domain.semver.VersionRange) ?moonstone.domain.semver.Version {
    if (range.intervals.len != 1 or range.excludes.len != 0) return null;
    const interval = range.intervals[0];
    const min = interval.min orelse return null;
    const max = interval.max orelse return null;
    if (!interval.include_min or !interval.include_max) return null;
    const comparison = if (range.scheme == .luarocks) min.compareLuaRocks(max) else min.compare(max);
    if (comparison != 0) return null;
    if (range.scheme == .luarocks and !min.revision) return null;
    return min;
}

fn preferredVersionForMetadataPrefetch(
    versions: []const moonstone.domain.semver.Version,
    range: moonstone.domain.semver.VersionRange,
) ?moonstone.domain.semver.Version {
    var preferred: ?moonstone.domain.semver.Version = null;
    for (versions) |version| {
        if (!range.contains(version)) continue;
        if (preferred) |current| {
            const comparison = if (range.scheme == .luarocks) version.compareLuaRocks(current) else version.compare(current);
            if (comparison <= 0) continue;
        }
        preferred = version;
    }
    return preferred;
}

fn solutionContainsPackage(solution: *const std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact), name: []const u8) bool {
    for (solution.keys()) |candidate_name| {
        if (std.ascii.eqlIgnoreCase(candidate_name, name)) return true;
    }
    return false;
}

fn solutionFetchSwapRemovePackage(solution: *std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact), name: []const u8) ?std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact).KV {
    for (solution.keys()) |candidate_name| {
        if (std.ascii.eqlIgnoreCase(candidate_name, name)) return solution.fetchSwapRemove(candidate_name);
    }
    return null;
}

fn resolverForPackageSpec(
    mt: *const moonstone.domain.manifest.MoonstoneToml,
    spec: moonstone.domain.package_spec.PackageSpec,
) !moonstone.resolution.coordinator.CoordinatorKind {
    if (spec.resolver) |kind| return kind;

    const identity = spec.registry orelse return .moonstone;
    if (std.mem.eql(u8, identity, "moonstone")) return .moonstone;
    if (std.mem.eql(u8, identity, "rocks")) return .rocks;

    const config = mt.registries.get(identity) orelse {
        return error.RegistryNotFound;
    };
    return moonstone.resolution.coordinator.CoordinatorKind.fromString(config.resolver);
}

fn registryIdentityForPackageSpec(
    allocator: std.mem.Allocator,
    spec: moonstone.domain.package_spec.PackageSpec,
    resolver: moonstone.resolution.coordinator.CoordinatorKind,
) !?[]const u8 {
    if (spec.resolver != null) {
        return switch (resolver) {
            .path => try allocator.dupe(u8, spec.name),
            .artifact => if (spec.constraint) |hash| try allocator.dupe(u8, hash) else return error.MissingArtifactHash,
            .link => null,
            else => null,
        };
    }
    // A `[[dependencies]]` entry with no explicit `registry = "..."` field
    // and no `name:` prefix must resolve against every registry of the
    // moonstone resolver kind, in priority order -- not get pinned to a
    // registry literally named "moonstone". Returning null here (rather
    // than defaulting to that string) is what lets the provider walk all
    // moonstone-kind registries by priority. `rocks` keeps its existing
    // pseudo-identity default (unaffected by this fix; out of scope).
    if (spec.registry) |identity| return try allocator.dupe(u8, identity);
    return switch (resolver) {
        .rocks => try allocator.dupe(u8, "rocks"),
        else => null,
    };
}

test "registryIdentityForPackageSpec leaves an unprefixed moonstone dependency unpinned" {
    const allocator = std.testing.allocator;
    const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, "example/leaf@^1.0.0");
    defer spec.deinit(allocator);

    const identity = try registryIdentityForPackageSpec(allocator, spec, .moonstone);
    try std.testing.expectEqual(@as(?[]const u8, null), identity);
}

test "registryIdentityForPackageSpec keeps an explicit registry prefix" {
    const allocator = std.testing.allocator;
    const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, "hydronium:example/leaf@^1.0.0");
    defer spec.deinit(allocator);

    const identity = try registryIdentityForPackageSpec(allocator, spec, .moonstone);
    defer if (identity) |i| allocator.free(i);
    try std.testing.expectEqualStrings("hydronium", identity.?);
}

test "registryIdentityForPackageSpec defaults an unprefixed rocks dependency to the rocks pseudo-identity" {
    const allocator = std.testing.allocator;
    const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, "dkjson@^2.9-1");
    defer spec.deinit(allocator);

    const identity = try registryIdentityForPackageSpec(allocator, spec, .rocks);
    defer if (identity) |i| allocator.free(i);
    try std.testing.expectEqualStrings("rocks", identity.?);
}

fn lockRegistryForPackage(
    allocator: std.mem.Allocator,
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    existing_lock: *const moonstone.domain.lockfile.LockFile,
) ![]const u8 {
    if (pkg.registry_name) |registry_name| return allocator.dupe(u8, registry_name);
    if (existing_lock.find(pkg.name)) |entry| {
        if (entry.registry.len > 0) return allocator.dupe(u8, entry.registry);
    }
    return &.{};
}
fn projectedArtifactFromPkg(
    allocator: std.mem.Allocator,
    mt: *const moonstone.domain.manifest.MoonstoneToml,
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    art_path: ?[]const u8,
    artifact_hash: []const u8,
    role: moonstone.domain.manifest.DependencyRole,
) !moonstone.project.linker.ProjectedArtifact {
    var constraint: []const u8 = &.{};
    var resolver: ?[]const u8 = null;
    for (mt.dependencies.items) |dep| {
        if (std.mem.eql(u8, dep.name, pkg.name)) {
            constraint = try allocator.dupe(u8, dep.constraint);
            if (dep.resolver) |r| resolver = try allocator.dupe(u8, r);
            break;
        }
    }
    if (resolver == null) {
        resolver = try allocator.dupe(u8, switch (pkg.origin) {
            .luarocks => "rocks",
            .moonstone_registry => "moonstone",
            .link => "link",
            .path => "path",
            .artifact_hash => "store",
        });
    }
    const pa_path = if (art_path) |p| try allocator.dupe(u8, p) else null;
    return .{
        .name = try allocator.dupe(u8, pkg.name),
        .version = try allocator.dupe(u8, pkg.version),
        .kind = pkg.kind,
        .constraint = constraint,
        .resolver = resolver,
        .role = role,
        .artifact_hash = try allocator.dupe(u8, artifact_hash),
        .lua_abi = if (pkg.lua_abi) |abi| try allocator.dupe(u8, abi) else null,
        .lua_api = if (pkg.lua_api) |api| try allocator.dupe(u8, api) else null,
        .target = try allocator.dupe(u8, "native"),
        .path = pa_path,
    };
}

fn roleForResolvedPackage(mt: *const moonstone.domain.manifest.MoonstoneToml, pkg_name: []const u8) moonstone.domain.manifest.DependencyRole {
    for (mt.dependencies.items) |dep| {
        if (std.ascii.eqlIgnoreCase(dep.name, pkg_name)) return dep.role;
    }
    return .runtime;
}

const SyncReport = struct {
    requested_targets: usize = 0,
    resolved_packages: usize = 0,
    store_hits: usize = 0,
    downloads: usize = 0,
    materializations: usize = 0,
    path_link_projections: usize = 0,
    linked: usize = 0,
    env_refreshed: bool = false,
    resolve_ms: i128 = 0,
    materialize_ms: i128 = 0,
    link_ms: i128 = 0,
    total_ms: i128 = 0,
};

/// Lazily materializes a host Lua interpreter for foreign-target LuaRocks
/// metadata. The resulting executable is execution-only: it never joins the
/// foreign target profile or lock closure.
const ForeignRocksMetadataInterpreter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    index: moonstone.store.driver.StoreDriver,
    registries: []const moonstone.registry.core.ResolvedRegistry,
    runtime_name: []const u8,
    runtime_constraint: []const u8,
    foreign_target: []const u8,
    offline: bool,
    build_env: []const moonstone.domain.manifest.EnvPair,
    on_event: ?moonstone.resolution.options.ResolveCallback,
    on_event_context: ?*anyopaque,
    materializer: *moonstone.materialization.materializer.Materializer,
    reporter: task_protocol.Reporter,
    lua_exe: ?[]const u8 = null,

    fn provide(context: ?*anyopaque) anyerror![]const u8 {
        const self: *ForeignRocksMetadataInterpreter = @ptrCast(@alignCast(context orelse return error.MissingLuaMetadataInterpreterContext));
        if (self.lua_exe) |lua_exe| return lua_exe;

        const host_target = try moonstone.platform.target.hostTarget(self.allocator);
        defer self.allocator.free(host_target);

        var coordinator = moonstone.resolution.coordinator.Coordinator{ .allocator = self.allocator, .io = self.io };
        var parser_runtime = coordinator.resolve(self.runtime_name, self.runtime_constraint, self.index, self.registries, .{
            .on_event = self.on_event,
            .on_event_context = self.on_event_context,
            .offline = self.offline,
            .build_env = self.build_env,
            .target = host_target,
        }, self.env) catch |err| {
            moonstone.diagnostics.error_context.setFmt(
                self.allocator,
                "Foreign target `{s}` requires a host Lua runtime to evaluate transitive LuaRocks metadata for {s}@{s}; configure or publish the host runtime first ({s}).",
                .{ self.foreign_target, self.runtime_name, self.runtime_constraint, @errorName(err) },
            );
            return error.ForeignTargetRocksParserUnavailable;
        };
        defer parser_runtime.deinit(self.allocator);

        const parser_is_remote = runtimeRequiresProgressRecord(&parser_runtime);
        var parser_task_buf: [512]u8 = undefined;
        const parser_task_id = task_protocol.formatId(&parser_task_buf, .realize, host_target, runtimeProgressResolver(.host_parser), parser_runtime.name, parser_runtime.version) catch parser_runtime.name;
        var parser_progress_ctx = AttributedResolveProgressContext{
            .wctx = self.reporter.wctx,
            .task_id = parser_task_id,
            .forward = self.materializer.on_event,
            .forward_context = self.materializer.on_event_context,
        };
        // Materializers retain their callback configuration.  The parser
        // materialization is synchronous, so attribute it through a private
        // value copy rather than leaving a pointer to this stack frame in the
        // shared materializer used by the enclosing sync.
        var parser_mat = self.materializer.*;
        if (parser_is_remote) {
            parser_mat.on_event = onAttributedResolveEvent;
            parser_mat.on_event_context = @ptrCast(&parser_progress_ctx);
            queueRuntimeMaterializationInventory(self.reporter, host_target, .host_parser, &parser_runtime);
            reportRuntimeMaterializationState(self.reporter, self.io, host_target, .host_parser, &parser_runtime, 1, "running", "materializing host parser runtime");
        }

        const parser_materialized = switch (parser_runtime.location) {
            .local_store, .local_path => moonstone.materialization.materializer.MaterializeResult{
                .path = try self.allocator.dupe(u8, parser_runtime.local_path.?),
                .artifact_hash = try self.allocator.dupe(u8, parser_runtime.artifact_hash),
            },
            .remote => switch (parser_runtime.origin) {
                .moonstone_registry => |r| parser_mat.materialize_remote(
                    r.url,
                    r.token,
                    r.descriptor_path,
                    parser_runtime.remote_desc.?,
                    r.artifact_idx,
                ) catch |err| {
                    if (parser_is_remote) reportRuntimeMaterializationState(self.reporter, self.io, host_target, .host_parser, &parser_runtime, 2, "failed", @errorName(err));
                    moonstone.diagnostics.error_context.setFmt(
                        self.allocator,
                        "Foreign target `{s}` requires a materialized host Lua runtime to evaluate transitive LuaRocks metadata ({s}).",
                        .{ self.foreign_target, @errorName(err) },
                    );
                    return error.ForeignTargetRocksParserUnavailable;
                },
                else => return error.UnsupportedOriginForRuntime,
            },
        };
        if (parser_is_remote) reportRuntimeMaterializationState(self.reporter, self.io, host_target, .host_parser, &parser_runtime, 2, "completed", "host parser runtime materialized");
        defer parser_materialized.deinit(self.allocator);

        self.lua_exe = moonstone.resolution.sources.luarocks.find_runtime_lua_executable(
            self.allocator,
            self.io,
            parser_materialized.path,
            self.env,
        ) catch |err| {
            moonstone.diagnostics.error_context.setFmt(
                self.allocator,
                "Foreign target `{s}` cannot use the host runtime as a LuaRocks parser ({s}).",
                .{ self.foreign_target, @errorName(err) },
            );
            return error.ForeignTargetRocksParserUnavailable;
        };
        return self.lua_exe.?;
    }

    fn deinit(self: *ForeignRocksMetadataInterpreter) void {
        if (self.lua_exe) |lua_exe| self.allocator.free(lua_exe);
        self.lua_exe = null;
    }
};

const JsonStderrSilencer = struct {
    io: std.Io,
    saved_fd: ?std.posix.fd_t = null,
    devnull_fd: ?std.posix.fd_t = null,

    pub fn init(io: std.Io, enabled: bool) !JsonStderrSilencer {
        var self = JsonStderrSilencer{ .io = io };
        if (!enabled) return self;
        if (comptime builtin.os.tag == .windows) {
            return self;
        } else {
            const saved = std.c.dup(std.posix.STDERR_FILENO);
            if (saved < 0) return error.StderrRedirectFailed;
            self.saved_fd = @intCast(saved);

            const devnull = std.posix.openatZ(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch |err| {
                self.closeFd(self.saved_fd.?);
                self.saved_fd = null;
                return err;
            };
            self.devnull_fd = devnull;

            if (std.c.dup2(devnull, std.posix.STDERR_FILENO) < 0) {
                self.closeFd(devnull);
                self.closeFd(self.saved_fd.?);
                self.devnull_fd = null;
                self.saved_fd = null;
                return error.StderrRedirectFailed;
            }

            return self;
        }
    }

    pub fn deinit(self: *JsonStderrSilencer) void {
        if (comptime builtin.os.tag != .windows) {
            if (self.saved_fd) |fd| {
                _ = std.c.dup2(fd, std.posix.STDERR_FILENO);
                self.closeFd(fd);
                self.saved_fd = null;
            }
            if (self.devnull_fd) |fd| {
                self.closeFd(fd);
                self.devnull_fd = null;
            }
        }
    }

    fn closeFd(self: JsonStderrSilencer, fd: std.posix.fd_t) void {
        if (comptime builtin.os.tag != .windows) {
            const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
            file.close(self.io);
        }
    }
};

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds;
}

fn elapsedMs(io: std.Io, start_ns: i128) i128 {
    return @divFloor(nowNs(io) - start_ns, std.time.ns_per_ms);
}

fn materializationJobs(arg: ?[]const u8) !usize {
    if (arg) |value| {
        const jobs = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidJobs;
        if (jobs == 0) return error.InvalidJobs;
        return jobs;
    }
    return @max(@as(usize, 1), @min(std.Thread.getCpuCount() catch 1, @as(usize, 8)));
}

/// Command-specific data passed through WorkerContext.cmd_data.
const SyncWorkData = struct {
    cmd: SyncCommand,
    ctx: *router.Context,
    backend: ?progress_runtime.ProgressBackend = null,
    error_detail: ?@import("command.zig").CliErrorDetail = null,
};

/// Worker entry point: runs the sync logic on a background thread,
/// sending progress events through the queue.
fn syncWorker(wctx: *progress_runtime.WorkerContext) anyerror!void {
    const data: *SyncWorkData = @ptrCast(@alignCast(wctx.cmd_data orelse return error.WorkerMissingData));
    const previous = data.ctx.cancellation;
    data.ctx.cancellation = wctx.cancel;
    defer data.ctx.cancellation = previous;
    data.cmd.runImpl(data.ctx, data.backend orelse .{ .queue = wctx }) catch |err| {
        // Stash error_detail for the main thread to pick up.
        if (data.ctx.error_detail) |detail| {
            data.error_detail = detail;
            data.ctx.error_detail = null;
        }
        return err;
    };
}

// ────────────────────────────────────────────────────────────────────────────
//  Download + materialization pool
// ────────────────────────────────────────────────────────────────────────────

const MatResult = moonstone.materialization.materializer.MaterializeResult;
const ResolvedSolution = std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact);

const BuildArtifactLocation = struct {
    name: []const u8,
    artifact_hash: []const u8,
    artifact_path: []const u8,
};

const DownloadJob = struct {
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    result: ?MatResult = null,
    missing_external_paths: ?external_dependency.MissingPaths = null,
    err: ?anyerror = null,

    fn deinit(self: *DownloadJob, allocator: std.mem.Allocator) void {
        if (self.missing_external_paths) |paths| paths.deinit(allocator);
    }
};

const RocksJob = struct {
    pkg: *moonstone.resolution.candidate.ResolvedArtifact,
    preparation_leader: ?usize = null,
    prepared: ?moonstone.resolution.sources.luarocks.PreparedResolution = null,
    build_dependency_names: []const []const u8 = &.{},
    scope_dependency_names: []const []const u8 = &.{},
    materialization_leader: ?usize = null,
    result: ?moonstone.resolution.candidate.ResolvedArtifact = null,
    missing_external_paths: ?external_dependency.MissingPaths = null,
    err: ?anyerror = null,
    /// Needed only by tools that run on another Lua ABI than this pool
    /// builds for: if it turns out to build native code, leave it to the
    /// tools' own pool instead of realizing it for this ABI.
    defer_if_native: bool = false,
    /// Left unrealized by this pool (see `defer_if_native`).
    deferred: bool = false,

    fn deinit(self: *RocksJob, allocator: std.mem.Allocator) void {
        if (self.prepared) |*prepared| prepared.deinit(allocator);
        for (self.build_dependency_names) |name| allocator.free(name);
        if (self.build_dependency_names.len > 0) allocator.free(self.build_dependency_names);
        for (self.scope_dependency_names) |name| allocator.free(name);
        if (self.scope_dependency_names.len > 0) allocator.free(self.scope_dependency_names);
        if (self.result) |result| result.deinit(allocator);
        if (self.missing_external_paths) |paths| paths.deinit(allocator);
    }
};

fn collectBuildDependencyNames(
    allocator: std.mem.Allocator,
    dependencies: []const []const u8,
) ![]const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (dependencies) |dependency| {
        var parsed = try moonstone.luarocks.rockspec.parse_dependency_string(allocator, dependency);
        defer parsed.deinit(allocator);
        if (std.ascii.eqlIgnoreCase(parsed.name, "lua")) continue;
        try names.append(allocator, try allocator.dupe(u8, parsed.name));
    }
    return names.toOwnedSlice(allocator);
}

fn collectScopeDependencyNames(
    allocator: std.mem.Allocator,
    runtime_dependencies: []const []const u8,
    build_dependencies: []const []const u8,
) ![]const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    const dependency_sets = [_][]const []const u8{ runtime_dependencies, build_dependencies };
    for (dependency_sets) |dependencies| for (dependencies) |dependency| {
        var parsed = try moonstone.luarocks.rockspec.parse_dependency_string(allocator, dependency);
        defer parsed.deinit(allocator);
        if (std.ascii.eqlIgnoreCase(parsed.name, "lua")) continue;
        var already_present = false;
        for (names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, parsed.name)) {
                already_present = true;
                break;
            }
        }
        if (!already_present) try names.append(allocator, try allocator.dupe(u8, parsed.name));
    };
    return names.toOwnedSlice(allocator);
}

fn mergeDependencyNames(
    allocator: std.mem.Allocator,
    existing: []const []const u8,
    discovered: []const []const u8,
) ![]const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    for (existing) |candidate| {
        var already_present = false;
        for (names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, candidate)) {
                already_present = true;
                break;
            }
        }
        if (!already_present) try names.append(allocator, try allocator.dupe(u8, candidate));
    }
    for (discovered) |candidate| {
        var already_present = false;
        for (names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, candidate)) {
                already_present = true;
                break;
            }
        }
        if (!already_present) try names.append(allocator, try allocator.dupe(u8, candidate));
    }
    return names.toOwnedSlice(allocator);
}

fn versionsMatch(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (moonstone.domain.semver.Version.parseLuaRocks(a)) |va| {
        if (moonstone.domain.semver.Version.parseLuaRocks(b)) |vb| {
            if (va.compareLuaRocks(vb) == 0) return true;
        } else |_| {}
    } else |_| {}
    if (moonstone.domain.semver.Version.parse(a)) |va| {
        if (moonstone.domain.semver.Version.parse(b)) |vb| {
            if (va.compare(vb) == 0) return true;
        } else |_| {}
    } else |_| {}
    return false;
}

fn collectSolvedRocksDependencyNames(
    allocator: std.mem.Allocator,
    origins: []const moonstone.resolution.provider.graph_provider.StoreDependencyOrigin,
    solution: *const ResolvedSolution,
    parent_name: []const u8,
    include_runtime: bool,
) ![]const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    const parent_pkg = blk: {
        for (solution.keys(), solution.values()) |candidate_name, *artifact| {
            if (std.ascii.eqlIgnoreCase(candidate_name, parent_name)) break :blk artifact;
        }
        break :blk null;
    } orelse return names.toOwnedSlice(allocator);

    for (origins) |origin| {
        if (!std.ascii.eqlIgnoreCase(origin.parent_name, parent_name)) continue;
        if (!versionsMatch(origin.parent_version, parent_pkg.version)) continue;
        if (!solutionContainsPackage(solution, origin.child_name)) continue;
        if (!include_runtime and origin.child_role != .build) continue;

        var already_present = false;
        for (names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, origin.child_name)) {
                already_present = true;
                break;
            }
        }
        if (!already_present) try names.append(allocator, try allocator.dupe(u8, origin.child_name));
    }
    return names.toOwnedSlice(allocator);
}

const LockedReplayJob = struct {
    entry: *const moonstone.domain.lockfile.LockEntry,
    result: ?moonstone.resolution.candidate.ResolvedArtifact = null,
    err: ?anyerror = null,

    fn deinit(self: *LockedReplayJob, allocator: std.mem.Allocator) void {
        if (self.result) |result| result.deinit(allocator);
    }
};

/// Emit the complete materialization closure before any scheduler starts. The
/// UI sorts these canonical IDs, so the hash-map prescan and worker completion
/// order cannot influence row placement or aggregate totals.
fn queueResolvedPackageInventory(
    allocator: std.mem.Allocator,
    reporter: task_protocol.Reporter,
    target: []const u8,
    kind: task_protocol.TaskKind,
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    reused: bool,
) !void {
    const canon_name = task_protocol.canonicalPackageName(pkg.name);
    const resolver: []const u8 = switch (pkg.origin) {
        .moonstone_registry => "moonstone",
        .luarocks => "rocks",
        .link => "link",
        .path => "path",
        .artifact_hash => "store",
    };
    var task_buffer: [512]u8 = undefined;
    const task_id = try task_protocol.formatId(&task_buffer, kind, target, resolver, canon_name, pkg.version);
    reporter.inventory(.{
        .task_id = try allocator.dupe(u8, task_id),
        .name = canon_name,
        .detail = pkg.version,
        .discriminator = pkg.artifact_hash,
        .reused = reused,
    });
}

fn queueLockedReplayInventory(
    allocator: std.mem.Allocator,
    reporter: task_protocol.Reporter,
    target: []const u8,
    entry: *const moonstone.domain.lockfile.LockEntry,
    reused: bool,
) !void {
    const canon_name = task_protocol.canonicalPackageName(entry.name);
    const resolver = if (entry.resolver.len > 0) entry.resolver else "locked";
    var task_buffer: [512]u8 = undefined;
    const task_id = try task_protocol.formatId(&task_buffer, .replay, target, resolver, canon_name, entry.version);
    reporter.inventory(.{
        .task_id = try allocator.dupe(u8, task_id),
        .name = canon_name,
        .detail = entry.version,
        .discriminator = entry.artifact_hash,
        .reused = reused,
    });
}

fn reportLockedReplayReady(
    reporter: task_protocol.Reporter,
    io: std.Io,
    target: []const u8,
    entry: *const moonstone.domain.lockfile.LockEntry,
) void {
    const canon_name = task_protocol.canonicalPackageName(entry.name);
    const resolver = if (entry.resolver.len > 0) entry.resolver else "locked";
    var task_buffer: [512]u8 = undefined;
    const task_id = task_protocol.formatId(&task_buffer, .replay, target, resolver, canon_name, entry.version) catch return;
    const source_label = "reused local link/path";
    reporter.report(io, task_id, 1, "completed", source_label, .{
        .package = canon_name,
        .version = entry.version,
        .resolver = resolver,
        .reused = true,
    });
}

/// Runtime artifacts are concrete work too, but they belong to distinct
/// materialization phases: the target runtime is known before dependency
/// solving, a foreign host parser may be discovered while Rocks metadata is
/// prepared, and isolated tool runtimes are discovered after the target
/// closure is projected.  Each phase adds an inventory record immediately
/// before its remote materialization starts. Store/path hits add no synthetic
/// row, so the aggregate denominator is the cumulative, currently-known work
/// rather than a misleading prediction of future lazy phases.
const RuntimeProgressScope = enum { selected, host_parser, isolated_tool };

/// A row is an observable materialization operation, not a resolved runtime
/// declaration. Local-store and local-path runtimes are already usable; a
/// remote non-registry origin cannot be materialized by this sync path.
fn runtimeRequiresProgressRecord(runtime: *const moonstone.resolution.candidate.ResolvedArtifact) bool {
    return runtime.location == .remote and runtime.origin == .moonstone_registry;
}

fn runtimeProgressResolver(scope: RuntimeProgressScope) []const u8 {
    return switch (scope) {
        // The selected runtime is also a solver target. Use the solver's
        // canonical moonstone task identity so its early materialization row
        // and the later solution inventory reduce to one record.
        .selected => "moonstone",
        .host_parser => "runtime-host-parser",
        .isolated_tool => "runtime-isolated-tool",
    };
}

fn runtimeProgressLabel(scope: RuntimeProgressScope) []const u8 {
    return switch (scope) {
        .selected => "selected runtime",
        .host_parser => "host parser runtime",
        .isolated_tool => "isolated tool runtime",
    };
}

fn queueRuntimeMaterializationInventory(
    reporter: task_protocol.Reporter,
    target: []const u8,
    scope: RuntimeProgressScope,
    runtime: *const moonstone.resolution.candidate.ResolvedArtifact,
) void {
    const canon_name = task_protocol.canonicalPackageName(runtime.name);
    var task_buffer: [512]u8 = undefined;
    const task_id = task_protocol.formatId(&task_buffer, .realize, target, runtimeProgressResolver(scope), canon_name, runtime.version) catch return;
    var detail_buffer: [256]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buffer, "{s} ({s})", .{ runtime.version, runtimeProgressLabel(scope) }) catch runtime.version;
    reporter.inventory(.{
        .task_id = task_id,
        .name = canon_name,
        .detail = detail,
        .discriminator = runtime.artifact_hash,
    });
}

fn reportRuntimeMaterializationState(
    reporter: task_protocol.Reporter,
    io: std.Io,
    target: []const u8,
    scope: RuntimeProgressScope,
    runtime: *const moonstone.resolution.candidate.ResolvedArtifact,
    revision: u64,
    state: []const u8,
    message: []const u8,
) void {
    const canon_name = task_protocol.canonicalPackageName(runtime.name);
    var task_buffer: [512]u8 = undefined;
    const task_id = task_protocol.formatId(&task_buffer, .realize, target, runtimeProgressResolver(scope), canon_name, runtime.version) catch return;
    reporter.report(io, task_id, revision, state, message, .{
        .package = canon_name,
        .version = runtime.version,
        .resolver = runtimeProgressResolver(scope),
        .runtime_scope = runtimeProgressLabel(scope),
    });
}

fn shouldEmitResolvedInventory(replay_lock: bool) bool {
    // Replay jobs already own canonical `.replay` records. Their completed
    // candidates are subsequently inserted into `solution`, but must not be
    // re-inventoried as `.realize` rows.
    return !replay_lock;
}

const MutexAllocator = struct {
    parent: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    io: std.Io,

    pub fn allocator(self: *MutexAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.parent.rawAlloc(len, ptr_align, ret_addr);
    }
    fn resize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.parent.rawResize(buf, buf_align, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.parent.rawRemap(buf, buf_align, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.parent.rawFree(buf, buf_align, ret_addr);
    }
};

/// Resolver callbacks are often invoked by several materializers at once.
/// This short-lived context binds byte counters to the concrete package task
/// that owns the HTTP operation rather than to whichever callback happened to
/// arrive last on the UI queue.
const AttributedResolveProgressContext = struct {
    wctx: ?*progress_runtime.WorkerContext,
    task_id: []const u8,
    forward: ?moonstone.resolution.options.ResolveCallback,
    forward_context: ?*anyopaque,
};

fn onAttributedResolveEvent(context: ?*anyopaque, event: moonstone.resolution.options.ResolveEvent) void {
    const current: *AttributedResolveProgressContext = @ptrCast(@alignCast(context orelse return));
    if (event == .download_progress) {
        const progress = event.download_progress;
        if (current.wctx) |wctx| {
            wctx.sendBytesOwnedForTask(
                current.task_id,
                progress.pkg_name orelse progress.url,
                @intCast(progress.downloaded_bytes),
                if (progress.total_bytes) |total| @intCast(total) else null,
            );
            return;
        }
    }
    if (current.forward) |callback| callback(current.forward_context, event);
}

const DownloadPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    jobs: []DownloadJob,
    target: []const u8,
    runtime_path: ?[]const u8 = null,
    next: std.atomic.Value(usize) = .init(0),
    wctx: ?*progress_runtime.WorkerContext,
    reporter: task_protocol.Reporter,
    on_resolve_cb: ?moonstone.resolution.options.ResolveCallback,
    on_resolve_ctx: ?*anyopaque,

    fn run(self: *DownloadPool) void {
        while (true) {
            // Cooperative cancellation: stop picking up new jobs.
            if (self.reporter.isCancelled()) return;
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.jobs.len) return;
            self.processJob(idx);
        }
    }

    fn processJob(self: *DownloadPool, idx: usize) void {
        const job = &self.jobs[idx];
        const pkg = job.pkg.*;
        var task_buf: [384]u8 = undefined;
        const task_id = task_protocol.formatId(&task_buf, .realize, self.target, "moonstone", pkg.name, pkg.version) catch pkg.name;

        self.reporter.report(self.io, task_id, 1, "running", task_id, .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "moonstone",
        });
        defer if (job.err) |err| self.reporter.report(self.io, task_id, 2, "failed", @errorName(err), .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "moonstone",
            .error_name = @errorName(err),
        });

        // Progress: package started
        if (self.wctx) |w| {
            var buf: [128]u8 = undefined;
            const tmp = std.fmt.bufPrint(&buf, "{s}@{s}", .{ pkg.name, pkg.version }) catch pkg.name;
            const msg = self.allocator.dupe(u8, tmp) catch pkg.name;
            w.sendPackageStarted(msg);
        }

        var mat = moonstone.materialization.materializer.Materializer{
            .allocator = self.allocator,
            .io = self.io,
            .environ_map = self.env,
            .runtime_path = self.runtime_path,
            .on_event = onAttributedResolveEvent,
            .on_event_context = null,
            .lock_target = self.target,
        };
        var progress_context = AttributedResolveProgressContext{
            .wctx = self.wctx,
            .task_id = task_id,
            .forward = self.on_resolve_cb,
            .forward_context = self.on_resolve_ctx,
        };
        mat.on_event_context = @ptrCast(&progress_context);

        const remote_desc = pkg.remote_desc.?;
        const materialize_config = remote_desc.artifact[pkg.origin.moonstone_registry.artifact_idx].materialize;
        if (materialize_config) |config| {
            const missing = external_dependency.collectMissing(self.allocator, config.external_paths, self.env) catch |err| {
                job.err = err;
                return;
            };
            defer self.allocator.free(missing);
            if (missing.len > 0) {
                job.missing_external_paths = external_dependency.MissingPaths.init(
                    self.allocator,
                    pkg.name,
                    pkg.version,
                    missing,
                ) catch |err| {
                    job.err = err;
                    return;
                };
                job.err = error.ExternalDependencyPathRequired;
                return;
            }
        }

        const reg = pkg.origin.moonstone_registry;
        const m_res = mat.materialize_remote(
            reg.url,
            reg.token,
            reg.descriptor_path,
            pkg.remote_desc.?,
            reg.artifact_idx,
        ) catch |err| {
            job.err = err;
            if (self.wctx) |w| {
                var buf: [256]u8 = undefined;
                const tmp = std.fmt.bufPrint(&buf, "Failed to materialize {s}: {s}", .{ pkg.name, @errorName(err) }) catch return;
                const msg = self.allocator.dupe(u8, tmp) catch return;
                w.sendWarning(msg);
            }
            return;
        };

        job.result = m_res;

        self.reporter.report(self.io, task_id, 2, "completed", task_id, .{
            .package = pkg.name,
            .version = pkg.version,
            .artifact_hash = m_res.artifact_hash,
        });

        // Progress: package done
        if (self.wctx) |w| {
            var buf: [128]u8 = undefined;
            const tmp = std.fmt.bufPrint(&buf, "{s}@{s}", .{ pkg.name, pkg.version }) catch pkg.name;
            const msg = self.allocator.dupe(u8, tmp) catch pkg.name;
            w.sendPackageDone(msg);
        }
    }

    /// Spawn `n` worker threads, then join them all.
    fn execute(self: *DownloadPool, n: usize) !void {
        var scheduler = moonstone.realization.scheduler.Scheduler{
            .allocator = self.allocator,
            .io = self.io,
            .task_count = self.jobs.len,
            .context = @ptrCast(self),
            .run_task = runScheduled,
            .is_cancelled = isCancelled,
        };
        try scheduler.execute(n);
    }

    fn runScheduled(context: *anyopaque, task_index: usize) !void {
        const self: *DownloadPool = @ptrCast(@alignCast(context));
        self.processJob(task_index);
        if (self.jobs[task_index].err) |err| return err;
    }

    fn isCancelled(context: *anyopaque) bool {
        const self: *DownloadPool = @ptrCast(@alignCast(context));
        return self.reporter.isCancelled();
    }
};

const RocksPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    jobs: []RocksJob,
    selected: ?*ResolvedSolution = null,
    downloaded: []const DownloadJob = &.{},
    target: []const u8,
    options: moonstone.resolution.options.ResolveOptions,
    wctx: ?*progress_runtime.WorkerContext,
    reporter: task_protocol.Reporter,
    preparation_coordinator: moonstone.realization.request_coordinator.RequestCoordinator,
    request_coordinator: moonstone.realization.request_coordinator.RequestCoordinator,

    fn deinit(self: *RocksPool) void {
        self.preparation_coordinator.deinit();
        self.request_coordinator.deinit();
    }

    fn preparationRequestKey(self: *RocksPool, pkg: *const moonstone.resolution.candidate.ResolvedArtifact) ![]const u8 {
        const registry_name = pkg.registry_name orelse "rocks";
        const runtime = self.options.runtime orelse "";
        const runtime_artifact_hash = self.options.runtime_artifact_hash orelse "";
        const target = self.options.target orelse "native";
        const source_url = pkg.origin.luarocks.url;

        const input = try std.fmt.allocPrint(self.allocator,
            \\moonstone:rocks-preparation:v1
            \\source={d}:{s}
            \\registry={d}:{s}
            \\package={d}:{s}
            \\version={d}:{s}
            \\runtime={d}:{s}
            \\runtime_artifact={d}:{s}
            \\target={d}:{s}
            \\
        , .{
            source_url.len,
            source_url,
            registry_name.len,
            registry_name,
            pkg.name.len,
            pkg.name,
            pkg.version.len,
            pkg.version,
            runtime.len,
            runtime,
            runtime_artifact_hash.len,
            runtime_artifact_hash,
            target.len,
            target,
        });
        defer self.allocator.free(input);
        return moonstone.identity.hash.blake3_hex(self.allocator, input);
    }

    fn selectPreparationLeaders(self: *RocksPool) !void {
        for (self.jobs, 0..) |*job, index| {
            const key = try self.preparationRequestKey(job.pkg);
            defer self.allocator.free(key);
            job.preparation_leader = switch (try self.preparation_coordinator.claim(key, index)) {
                .leader => index,
                .follower => |leader| leader,
            };
        }
    }

    fn prepareJob(self: *RocksPool, idx: usize) void {
        const job = &self.jobs[idx];
        const pkg = job.pkg.*;
        var task_buf: [384]u8 = undefined;
        const task_id = task_protocol.formatId(&task_buf, .realize, self.target, "rocks", pkg.name, pkg.version) catch pkg.name;
        const task_label = std.fmt.allocPrint(self.allocator, "{s}@{s}", .{ pkg.name, pkg.version }) catch pkg.name;
        defer if (task_label.ptr != pkg.name.ptr) self.allocator.free(task_label);
        self.reporter.report(self.io, task_id, 1, "downloading", task_label, .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "rocks",
        });
        defer if (job.err) |err| self.reporter.report(self.io, task_id, 3, "failed", @errorName(err), .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "rocks",
            .error_name = @errorName(err),
        });

        if (job.preparation_leader != null and job.preparation_leader.? != idx) {
            self.reporter.report(self.io, task_id, 2, "waiting", "reusing in-flight preparation", .{
                .package = pkg.name,
                .version = pkg.version,
                .resolver = "rocks",
                .reused_preparation = true,
            });
            return;
        }

        const base = pkg.origin.luarocks.url;
        var attributed_options = self.options;
        var progress_context = AttributedResolveProgressContext{
            .wctx = self.wctx,
            .task_id = task_id,
            .forward = self.options.on_event,
            .forward_context = self.options.on_event_context,
        };
        attributed_options.on_event = onAttributedResolveEvent;
        attributed_options.on_event_context = @ptrCast(&progress_context);
        const prepared = moonstone.resolution.sources.luarocks.prepare(
            self.allocator,
            self.io,
            pkg.name,
            pkg.version,
            attributed_options,
            self.env,
            base,
            pkg.registry_name,
        ) catch |err| {
            job.err = err;
            return;
        };

        switch (prepared) {
            .binary => |resolved| {
                job.result = resolved;
                self.reporter.report(self.io, task_id, 2, "completed", task_label, .{
                    .package = pkg.name,
                    .version = pkg.version,
                    .resolver = "rocks",
                    .source = "binary-rock",
                });
            },
            .source => {
                job.prepared = prepared;
                const source = switch (job.prepared.?) {
                    .source => |*value| value,
                    .binary => unreachable,
                };
                const parsed_build_dependencies = collectBuildDependencyNames(self.allocator, source.parsed_rockspec.value.intent.build_dependencies) catch |err| {
                    job.err = err;
                    return;
                };
                defer {
                    for (parsed_build_dependencies) |name| self.allocator.free(name);
                    if (parsed_build_dependencies.len > 0) self.allocator.free(parsed_build_dependencies);
                }
                const merged_build_dependencies = mergeDependencyNames(self.allocator, job.build_dependency_names, parsed_build_dependencies) catch |err| {
                    job.err = err;
                    return;
                };
                for (job.build_dependency_names) |name| self.allocator.free(name);
                if (job.build_dependency_names.len > 0) self.allocator.free(job.build_dependency_names);
                job.build_dependency_names = merged_build_dependencies;

                const parsed_scope_dependencies = collectScopeDependencyNames(
                    self.allocator,
                    source.parsed_rockspec.value.intent.dependencies,
                    source.parsed_rockspec.value.intent.build_dependencies,
                ) catch |err| {
                    job.err = err;
                    return;
                };
                defer {
                    for (parsed_scope_dependencies) |name| self.allocator.free(name);
                    if (parsed_scope_dependencies.len > 0) self.allocator.free(parsed_scope_dependencies);
                }
                const merged_scope_dependencies = mergeDependencyNames(self.allocator, job.scope_dependency_names, parsed_scope_dependencies) catch |err| {
                    job.err = err;
                    return;
                };
                for (job.scope_dependency_names) |name| self.allocator.free(name);
                if (job.scope_dependency_names.len > 0) self.allocator.free(job.scope_dependency_names);
                job.scope_dependency_names = merged_scope_dependencies;
                self.reporter.report(self.io, task_id, 2, "prepared", task_label, .{
                    .package = pkg.name,
                    .version = pkg.version,
                    .resolver = "rocks",
                });
            },
        }
    }

    fn materializeJob(self: *RocksPool, idx: usize) void {
        const job = &self.jobs[idx];
        if (job.materialization_leader == null or job.materialization_leader.? != idx) return;

        var prepared = job.prepared orelse return;
        job.prepared = null;
        defer prepared.deinit(self.allocator);

        const source = switch (prepared) {
            .source => |*value| value,
            .binary => unreachable,
        };
        const pkg = job.pkg.*;
        var task_buf: [384]u8 = undefined;
        const task_id = task_protocol.formatId(&task_buf, .realize, self.target, "rocks", pkg.name, pkg.version) catch pkg.name;
        const task_label = std.fmt.allocPrint(self.allocator, "{s}@{s}", .{ pkg.name, pkg.version }) catch pkg.name;
        defer if (task_label.ptr != pkg.name.ptr) self.allocator.free(task_label);
        self.reporter.report(self.io, task_id, 3, "materializing", task_label, .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "rocks",
        });
        defer if (job.err) |err| self.reporter.report(self.io, task_id, 4, "failed", @errorName(err), .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "rocks",
            .error_name = @errorName(err),
        });

        job.result = self.materializePreparedJob(idx, source) catch |err| {
            job.err = err;
            return;
        };
        self.reporter.report(self.io, task_id, 4, "completed", task_label, .{
            .package = pkg.name,
            .version = pkg.version,
            .resolver = "rocks",
        });
    }

    fn materializePreparedJob(
        self: *RocksPool,
        idx: usize,
        source: *moonstone.resolution.sources.luarocks.PreparedRock,
    ) !moonstone.resolution.candidate.ResolvedArtifact {
        const job = &self.jobs[idx];
        var scoped_environment: ?moonstone.project.build_scope.BuildScope = null;
        defer if (scoped_environment) |*scope| scope.deinit();

        var options = self.options;
        var task_buf: [384]u8 = undefined;
        const task_id = task_protocol.formatId(&task_buf, .realize, self.target, "rocks", job.pkg.name, job.pkg.version) catch job.pkg.name;
        var progress_context = AttributedResolveProgressContext{
            .wctx = self.wctx,
            .task_id = task_id,
            .forward = self.options.on_event,
            .forward_context = self.options.on_event_context,
        };
        options.on_event = onAttributedResolveEvent;
        options.on_event_context = @ptrCast(&progress_context);
        var build_artifacts = std.ArrayList(moonstone.resolution.options.BuildArtifact).empty;
        defer build_artifacts.deinit(self.allocator);
        var roots = std.ArrayList(moonstone.project.build_scope.ArtifactRoot).empty;
        defer roots.deinit(self.allocator);
        var owned_root_paths = std.ArrayList([]u8).empty;
        defer {
            for (owned_root_paths.items) |path| self.allocator.free(path);
            owned_root_paths.deinit(self.allocator);
        }

        var build_env = self.env;
        if (job.build_dependency_names.len > 0) {
            const closure = try self.buildClosure(idx);
            defer closure.deinit(self.allocator);
            for (closure.items) |dependency_name| {
                const dependency = self.buildArtifactFor(dependency_name) orelse return error.BuildDependencyResolutionMissing;
                const files_path = try std.fs.path.join(self.allocator, &.{ dependency.artifact_path, "files" });
                try owned_root_paths.append(self.allocator, files_path);
                try roots.append(self.allocator, .{ .files_path = files_path });
                try build_artifacts.append(self.allocator, .{
                    .name = dependency.name,
                    .artifact_hash = dependency.artifact_hash,
                });
            }

            const runtime_path = options.runtime_path orelse return error.RuntimePathRequired;
            const runtime_files_path = try std.fs.path.join(self.allocator, &.{ runtime_path, "files" });
            try owned_root_paths.append(self.allocator, runtime_files_path);
            try roots.append(self.allocator, .{ .files_path = runtime_files_path });

            var runtime_buf: [8]u8 = undefined;
            const lua_ver_dot = moonstone.resolution.options.normalizeRuntimeAbi(options.runtime orelse "lua54", &runtime_buf);
            scoped_environment = try moonstone.project.build_scope.project(self.allocator, self.io, self.env, roots.items, lua_ver_dot);
            build_env = &scoped_environment.?.env_map;
            options.build_artifacts = build_artifacts.items;
        }

        const missing_external_paths = try source.missingExternalPathRequirements(self.allocator, build_env);
        defer self.allocator.free(missing_external_paths);
        if (missing_external_paths.len > 0) {
            job.missing_external_paths = try external_dependency.MissingPaths.init(
                self.allocator,
                job.pkg.name,
                source.parsed_rockspec.value.version,
                missing_external_paths,
            );
            return error.ExternalDependencyPathRequired;
        }

        return moonstone.resolution.sources.luarocks.materialize_prepared_rock(
            self.allocator,
            self.io,
            job.pkg.name,
            source.parsed_rockspec.value.version,
            options,
            build_env,
            job.pkg.origin.luarocks.url,
            job.pkg.registry_name,
            source,
        );
    }

    fn findJob(self: *RocksPool, name: []const u8) ?usize {
        for (self.jobs, 0..) |job, index| {
            if (std.ascii.eqlIgnoreCase(job.pkg.name, name)) return index;
        }
        return null;
    }

    const BuildClosure = struct {
        items: []const []const u8,

        fn deinit(self: BuildClosure, allocator: std.mem.Allocator) void {
            for (self.items) |name| allocator.free(name);
            allocator.free(self.items);
        }
    };

    fn buildClosure(self: *RocksPool, idx: usize) !BuildClosure {
        var queue = std.ArrayList([]const u8).empty;
        defer queue.deinit(self.allocator);
        var closure = std.ArrayList([]const u8).empty;
        errdefer {
            for (closure.items) |name| self.allocator.free(name);
            closure.deinit(self.allocator);
        }

        for (self.jobs[idx].build_dependency_names) |name| {
            try queue.append(self.allocator, name);
        }
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const name = queue.items[cursor];
            var already_present = false;
            for (closure.items) |present| {
                if (std.ascii.eqlIgnoreCase(present, name)) {
                    already_present = true;
                    break;
                }
            }
            if (already_present) continue;
            try closure.append(self.allocator, try self.allocator.dupe(u8, name));

            if (self.findJob(name)) |dependency_index| {
                for (self.jobs[dependency_index].scope_dependency_names) |child_name| {
                    try queue.append(self.allocator, child_name);
                }
            }
        }

        return .{ .items = try closure.toOwnedSlice(self.allocator) };
    }

    fn buildArtifactFor(self: *RocksPool, name: []const u8) ?BuildArtifactLocation {
        if (self.findJob(name)) |index| {
            const job = &self.jobs[index];
            if (job.result) |*result| if (result.local_path) |path| {
                return .{ .name = result.name, .artifact_hash = result.artifact_hash, .artifact_path = path };
            };
            if (job.pkg.local_path) |path| {
                return .{ .name = job.pkg.name, .artifact_hash = job.pkg.artifact_hash, .artifact_path = path };
            }
        }
        for (self.downloaded) |download| {
            if (!std.ascii.eqlIgnoreCase(download.pkg.name, name)) continue;
            if (download.result) |result| {
                return .{ .name = download.pkg.name, .artifact_hash = result.artifact_hash, .artifact_path = result.path };
            }
        }
        if (self.selected) |selected| {
            var iterator = selected.iterator();
            while (iterator.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) if (entry.value_ptr.local_path) |path| {
                    return .{ .name = entry.value_ptr.name, .artifact_hash = entry.value_ptr.artifact_hash, .artifact_path = path };
                };
            }
        }
        return null;
    }

    fn selectMaterializationLeaders(self: *RocksPool) !void {
        for (self.jobs, 0..) |*job, index| {
            if (job.prepared == null) continue;
            const source = switch (job.prepared.?) {
                .source => |*value| value,
                .binary => unreachable,
            };
            if (source.recipeKey()) |recipe_key| {
                job.materialization_leader = switch (try self.request_coordinator.claim(recipe_key, index)) {
                    .leader => index,
                    .follower => |leader| leader,
                };
            } else {
                job.materialization_leader = index;
            }
        }

        for (self.jobs, 0..) |*job, index| {
            if (job.deferred) continue;
            const preparation_leader = job.preparation_leader orelse continue;
            if (preparation_leader == index) continue;

            const leader = &self.jobs[preparation_leader];
            if (leader.result) |result| {
                job.result = try result.clone(self.allocator);
                continue;
            }
            job.materialization_leader = leader.materialization_leader;
        }
    }

    fn completeFollowers(self: *RocksPool) !void {
        for (self.jobs, 0..) |*job, index| {
            const leader = job.materialization_leader orelse continue;
            if (leader == index) continue;

            const leader_result = self.jobs[leader].result orelse return error.MaterializationLeaderMissingResult;
            job.result = try leader_result.clone(self.allocator);
            if (job.prepared) |*prepared| prepared.deinit(self.allocator);
            job.prepared = null;

            const pkg = job.pkg.*;
            var task_buf: [384]u8 = undefined;
            const task_id = task_protocol.formatId(&task_buf, .realize, self.target, "rocks", pkg.name, pkg.version) catch pkg.name;
            self.reporter.report(self.io, task_id, 3, "completed", "reused prepared recipe", .{
                .package = pkg.name,
                .version = pkg.version,
                .resolver = "rocks",
                .reused_recipe = true,
            });
        }
    }

    fn execute(self: *RocksPool, jobs: usize) !void {
        try self.selectPreparationLeaders();

        var scheduler = moonstone.realization.scheduler.Scheduler{
            .allocator = self.allocator,
            .io = self.io,
            .task_count = self.jobs.len,
            .context = @ptrCast(self),
            .run_task = runScheduled,
            .is_cancelled = isCancelled,
        };
        try scheduler.execute(jobs);

        self.deferNativeJobs();
        try self.selectMaterializationLeaders();
        try self.materializeDependencyWaves(jobs);
        try self.completeFollowers();
    }

    /// A rock that only tools on another Lua ABI need is realized by those
    /// tools' pool when it builds native code: realizing it for this pool's
    /// ABI is wasted work, and can fail when the C sources target only the
    /// tool's Lua. Pure-Lua rocks stay here, as before.
    fn deferNativeJobs(self: *RocksPool) void {
        for (self.jobs) |*job| {
            if (!job.defer_if_native or job.err != null) continue;
            const native = if (job.result != null)
                true // a binary rock: compiled for one ABI
            else if (job.prepared) |*prepared| switch (prepared.*) {
                .source => |*source| source.buildsNativeCode(),
                .binary => true,
            } else false;
            if (!native) continue;
            if (job.result) |result| result.deinit(self.allocator);
            job.result = null;
            if (job.prepared) |*prepared| prepared.deinit(self.allocator);
            job.prepared = null;
            job.deferred = true;
        }
    }

    const MaterializationWave = struct {
        pool: *RocksPool,
        indexes: []const usize,
    };

    /// Materialize each dependency-ready wave concurrently. The previous
    /// implementation switched the entire pool to a serial recursive walk as
    /// soon as any Rock declared build dependencies, which made unrelated
    /// source Rocks wait behind that one graph.
    fn materializeDependencyWaves(self: *RocksPool, jobs: usize) !void {
        var pending = try self.allocator.alloc(bool, self.jobs.len);
        defer self.allocator.free(pending);
        @memset(pending, true);

        while (true) {
            var ready = std.ArrayList(usize).empty;
            defer ready.deinit(self.allocator);
            var remaining: usize = 0;

            for (self.jobs, 0..) |*job, index| {
                if (!pending[index]) continue;

                if (job.deferred) {
                    pending[index] = false;
                    continue;
                }
                if (job.result != null) {
                    pending[index] = false;
                    continue;
                }

                const leader = job.materialization_leader orelse index;
                if (leader != index) {
                    pending[index] = false;
                    continue;
                }

                remaining += 1;
                if (job.prepared == null) return error.MaterializationPreparationMissing;
                if (try self.materializationDependenciesReady(index)) {
                    try ready.append(self.allocator, index);
                }
            }

            if (remaining == 0) break;
            if (ready.items.len == 0) return error.LuaRocksBuildDependencyCycle;

            var wave = MaterializationWave{ .pool = self, .indexes = ready.items };
            var scheduler = moonstone.realization.scheduler.Scheduler{
                .allocator = self.allocator,
                .io = self.io,
                .task_count = wave.indexes.len,
                .context = @ptrCast(&wave),
                .run_task = runMaterializationWaveScheduled,
                .is_cancelled = isMaterializationWaveCancelled,
            };
            try scheduler.execute(jobs);

            for (ready.items) |index| {
                if (self.jobs[index].err) |err| return err;
                pending[index] = false;
            }
        }
    }

    fn materializationDependenciesReady(self: *RocksPool, idx: usize) !bool {
        for (self.jobs[idx].scope_dependency_names) |dependency_name| {
            if (self.findJob(dependency_name)) |dependency_index| {
                // Realized later, for the tools that need it.
                if (self.jobs[dependency_index].deferred) continue;
                const leader = self.jobs[dependency_index].materialization_leader orelse dependency_index;
                if (self.jobs[leader].result == null) return false;
            } else if (self.buildArtifactFor(dependency_name) == null) {
                return error.BuildDependencyResolutionMissing;
            }
        }
        return true;
    }

    fn runScheduled(context: *anyopaque, task_index: usize) !void {
        const self: *RocksPool = @ptrCast(@alignCast(context));
        self.prepareJob(task_index);
        if (self.jobs[task_index].err) |err| return err;
    }

    fn runMaterializationWaveScheduled(context: *anyopaque, task_index: usize) !void {
        const wave: *MaterializationWave = @ptrCast(@alignCast(context));
        const job_index = wave.indexes[task_index];
        wave.pool.materializeJob(job_index);
        if (wave.pool.jobs[job_index].err) |err| return err;
    }

    fn isMaterializationWaveCancelled(context: *anyopaque) bool {
        const wave: *MaterializationWave = @ptrCast(@alignCast(context));
        return wave.pool.reporter.isCancelled();
    }

    fn isCancelled(context: *anyopaque) bool {
        const self: *RocksPool = @ptrCast(@alignCast(context));
        return self.reporter.isCancelled();
    }
};

/// Lock replay cannot share the solver's RegistryProvider between workers: it
/// owns an arena and mutable candidate cache. Each task instead opens an
/// independent SQLite connection and provider over the immutable project
/// registry/target configuration. Results are merged into the solution only
/// after all replay tasks finish.
const LockedReplayPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    index_db_path_z: [:0]const u8,
    registries: []const moonstone.registry.core.ResolvedRegistry,
    provider_options: moonstone.resolution.options.ResolveOptions,
    lua_exe: ?[]const u8,
    targets: []const moonstone.resolution.solver.term.Term,
    target: []const u8,
    jobs: []LockedReplayJob,
    policy: moonstone.resolution.locked_realizer.ReplayPolicy,
    wctx: ?*progress_runtime.WorkerContext,
    reporter: task_protocol.Reporter,

    fn processJob(self: *LockedReplayPool, task_index: usize) void {
        const job = &self.jobs[task_index];
        const entry = job.entry;
        var task_buf: [384]u8 = undefined;
        const resolver = if (entry.resolver.len > 0) entry.resolver else "locked";
        const task_id = task_protocol.formatId(&task_buf, .replay, self.target, resolver, entry.name, entry.version) catch entry.name;
        self.reporter.report(self.io, task_id, 1, "running", task_id, .{
            .package = entry.name,
            .version = entry.version,
            .resolver = resolver,
        });
        defer if (job.err) |err| self.reporter.report(self.io, task_id, 2, "failed", @errorName(err), .{
            .package = entry.name,
            .version = entry.version,
            .resolver = resolver,
            .error_name = @errorName(err),
        });

        var worker_index = moonstone.store.driver.StoreDriver.initReadOnly(self.allocator, self.index_db_path_z) catch |err| {
            job.err = err;
            return;
        };
        defer worker_index.deinit();

        var provider_options = self.provider_options;
        provider_options.locked = true;
        var progress_context = AttributedResolveProgressContext{
            .wctx = self.wctx,
            .task_id = task_id,
            .forward = self.provider_options.on_event,
            .forward_context = self.provider_options.on_event_context,
        };
        provider_options.on_event = onAttributedResolveEvent;
        provider_options.on_event_context = @ptrCast(&progress_context);
        var worker_provider: moonstone.resolution.provider.graph_provider.RegistryProvider = undefined;
        worker_provider.init(
            self.allocator,
            self.io,
            worker_index,
            self.registries,
            provider_options,
            self.env,
            self.lua_exe,
            null,
            null,
            self.targets,
        );
        defer worker_provider.deinit();

        var scoped_environment: ?moonstone.project.build_scope.BuildScope = null;
        defer if (scoped_environment) |*scope| scope.deinit();
        var build_artifacts = std.ArrayList(moonstone.resolution.options.BuildArtifact).empty;
        defer build_artifacts.deinit(self.allocator);
        var roots = std.ArrayList(moonstone.project.build_scope.ArtifactRoot).empty;
        defer roots.deinit(self.allocator);
        var owned_root_paths = std.ArrayList([]u8).empty;
        defer {
            for (owned_root_paths.items) |path| self.allocator.free(path);
            owned_root_paths.deinit(self.allocator);
        }

        var build_env = self.env;
        if (entry.build_dependencies.len > 0) {
            for (entry.build_dependencies) |dependency_name| {
                const dependency = self.completedBuildArtifact(dependency_name) orelse {
                    job.err = error.BuildDependencyResolutionMissing;
                    return;
                };
                const artifact_path = dependency.local_path orelse {
                    job.err = error.BuildDependencyResolutionMissing;
                    return;
                };
                const files_path = std.fs.path.join(self.allocator, &.{ artifact_path, "files" }) catch |err| {
                    job.err = err;
                    return;
                };
                owned_root_paths.append(self.allocator, files_path) catch |err| {
                    self.allocator.free(files_path);
                    job.err = err;
                    return;
                };
                roots.append(self.allocator, .{ .files_path = files_path }) catch |err| {
                    job.err = err;
                    return;
                };
                build_artifacts.append(self.allocator, .{
                    .name = dependency.name,
                    .artifact_hash = dependency.artifact_hash,
                }) catch |err| {
                    job.err = err;
                    return;
                };
            }

            const runtime_path = self.provider_options.runtime_path orelse {
                job.err = error.RuntimePathRequired;
                return;
            };
            const runtime_files_path = std.fs.path.join(self.allocator, &.{ runtime_path, "files" }) catch |err| {
                job.err = err;
                return;
            };
            owned_root_paths.append(self.allocator, runtime_files_path) catch |err| {
                self.allocator.free(runtime_files_path);
                job.err = err;
                return;
            };
            roots.append(self.allocator, .{ .files_path = runtime_files_path }) catch |err| {
                job.err = err;
                return;
            };
            var runtime_buf: [8]u8 = undefined;
            const lua_ver_dot = moonstone.resolution.options.normalizeRuntimeAbi(entry.lua_abi, &runtime_buf);
            scoped_environment = moonstone.project.build_scope.project(self.allocator, self.io, self.env, roots.items, lua_ver_dot) catch |err| {
                job.err = err;
                return;
            };
            build_env = &scoped_environment.?.env_map;
        }

        const real_res = moonstone.resolution.locked_realizer.ensureLockedArtifact(
            self.allocator,
            self.io,
            build_env,
            entry,
            build_artifacts.items,
            &worker_provider,
            &worker_index,
            self.policy,
        ) catch |err| {
            job.err = err;
            return;
        };
        job.result = real_res.candidate;
        self.reporter.report(self.io, task_id, 2, "completed", task_id, .{
            .package = entry.name,
            .version = entry.version,
            .resolver = resolver,
        });
    }

    fn execute(self: *LockedReplayPool, jobs: usize) !void {
        var pending = try self.allocator.alloc(bool, self.jobs.len);
        defer self.allocator.free(pending);
        @memset(pending, true);

        while (true) {
            var ready = std.ArrayList(usize).empty;
            defer ready.deinit(self.allocator);
            var remaining: usize = 0;
            for (self.jobs, 0..) |*job, index| {
                if (!pending[index]) continue;
                remaining += 1;
                if (self.buildDependenciesReady(job.entry)) try ready.append(self.allocator, index);
            }
            if (remaining == 0) break;
            if (ready.items.len == 0) return error.LuaRocksBuildDependencyCycle;

            const Wave = struct { pool: *LockedReplayPool, indexes: []const usize };
            var wave = Wave{ .pool = self, .indexes = ready.items };
            var scheduler = moonstone.realization.scheduler.Scheduler{
                .allocator = self.allocator,
                .io = self.io,
                .task_count = wave.indexes.len,
                .context = @ptrCast(&wave),
                .run_task = struct {
                    fn run(context: *anyopaque, task_index: usize) !void {
                        const current: *Wave = @ptrCast(@alignCast(context));
                        current.pool.processJob(current.indexes[task_index]);
                        if (current.pool.jobs[current.indexes[task_index]].err) |err| return err;
                    }
                }.run,
                .is_cancelled = struct {
                    fn check(context: *anyopaque) bool {
                        const current: *Wave = @ptrCast(@alignCast(context));
                        return current.pool.reporter.isCancelled();
                    }
                }.check,
            };
            try scheduler.execute(jobs);
            for (ready.items) |index| pending[index] = false;
        }
    }

    fn completedBuildArtifact(self: *const LockedReplayPool, name: []const u8) ?*const moonstone.resolution.candidate.ResolvedArtifact {
        for (self.jobs) |*job| {
            if (!std.ascii.eqlIgnoreCase(job.entry.name, name)) continue;
            if (job.result) |*result| return result;
        }
        return null;
    }

    fn buildDependenciesReady(self: *const LockedReplayPool, entry: *const moonstone.domain.lockfile.LockEntry) bool {
        for (entry.build_dependencies) |dependency_name| {
            if (self.completedBuildArtifact(dependency_name) == null) return false;
        }
        return true;
    }

    fn runScheduled(context: *anyopaque, task_index: usize) !void {
        const self: *LockedReplayPool = @ptrCast(@alignCast(context));
        self.processJob(task_index);
        if (self.jobs[task_index].err) |err| return err;
    }

    fn isCancelled(context: *anyopaque) bool {
        const self: *LockedReplayPool = @ptrCast(@alignCast(context));
        return self.reporter.isCancelled();
    }
};

// ────────────────────────────────────────────────────────────────────────────
//  Hash verification pool — parallel Blake3 verification of materialized artifacts
// ────────────────────────────────────────────────────────────────────────────

const VerifyJob = struct {
    pkg_name: []const u8,
    artifact_path: []const u8, // path in the store
    expected_hash: []const u8, // "b3:..." hex string
    ok: bool = false,
    err: ?anyerror = null,
};

const HashVerifyPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    jobs: []VerifyJob,
    next: std.atomic.Value(usize) = .init(0),
    wctx: ?*progress_runtime.WorkerContext,

    fn run(self: *HashVerifyPool) void {
        while (true) {
            // Cooperative cancellation: stop picking up new jobs.
            if (self.wctx) |w| {
                if (w.isCancelled()) return;
            }
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.jobs.len) return;
            self.verifyJob(idx);
        }
    }

    fn verifyJob(self: *HashVerifyPool, idx: usize) void {
        const job = &self.jobs[idx];

        // The artifact_path points to the store directory (e.g.
        // .../store/b3/aa/bb/aabb...-name-version).  We open it and
        // compute the canonical artifact hash, then compare against
        // the expected hash from the lockfile / registry.
        const dir = std.Io.Dir.cwd().openDir(self.io, job.artifact_path, .{ .iterate = true }) catch |err| {
            job.err = err;
            return;
        };
        defer dir.close(self.io);

        const computed = moonstone.identity.hash.artifact_hash(self.allocator, self.io, dir) catch |err| {
            job.err = err;
            return;
        };
        defer self.allocator.free(computed);

        // Expected hash is "b3:hex", computed is just hex.
        const expected_hex = if (std.mem.startsWith(u8, job.expected_hash, "b3:"))
            job.expected_hash[3..]
        else
            job.expected_hash;

        if (std.mem.eql(u8, computed, expected_hex)) {
            job.ok = true;
            if (self.wctx) |w| {
                w.sendPackageDone(job.pkg_name);
            }
        } else {
            job.err = error.HashMismatch;
            if (self.wctx) |w| {
                var buf: [256]u8 = undefined;
                const tmp = std.fmt.bufPrint(&buf, "Hash mismatch for {s}: expected {s}, got {s}", .{ job.pkg_name, expected_hex, computed }) catch return;
                const msg = self.allocator.dupe(u8, tmp) catch return;
                w.sendWarning(msg);
            }
        }
    }

    /// Spawn `n` worker threads, then join them all.
    fn execute(self: *HashVerifyPool, n: usize) !void {
        if (n <= 1 or self.jobs.len <= 1) {
            self.run();
            return;
        }
        const num = @min(n, self.jobs.len);

        var workers: std.Io.Group = .init;
        defer workers.cancel(self.io);
        for (0..num) |worker_index| {
            workers.concurrent(self.io, run, .{self}) catch {
                if (worker_index == 0) self.run();
                break;
            };
        }
        try workers.await(self.io);
    }
};

pub const SyncCommand = struct {
    pub const name = "sync";
    pub const description = "Synchronize the current project environment";

    positionals: []const []const u8 = &.{},
    locked: bool = false,
    update: bool = false,
    // Internal callers that have changed the manifest need a new closure, but
    // must retain normal version-selection policy.  This deliberately differs
    // from `--update`: it disables lock replay without preferring newer remote
    // candidates over compatible store candidates.
    reconcile: bool = false,
    check: bool = false,
    offline: bool = false,
    json: bool = false,
    quiet: bool = false,
    target_arg: ?[]const u8 = null,
    jobs_arg: ?[]const u8 = null,
    progress_arg: ?[]const u8 = null,

    pub fn printHelp(stdout: *std.Io.Writer) !void {
        try stdout.print(
            \\Usage: moon sync [flags]
            \\
            \\Synchronizes the project environment with moonstone.toml and moonstone.lock.
            \\
            \\Flags:
            \\  --locked     Error if moonstone.lock is out of sync
            \\  --update     Re-resolve dependencies and update moonstone.lock within constraints
            \\  --check      Validate selected profile and store, plus env for host
            \\  --offline    Do not connect to remote registries
            \\  --target <triple>  Resolve and lock a concrete target profile
            \\  --jobs <N>   Limit concurrent realization workers (default: min(CPUs, 8))
            \\  --progress <mode>  Human output: auto, fancy, or plain
            \\  --quiet      Suppress all output; use exit status only
            \\  --json       Emit moonstone:cli-events:v1 NDJSON on stdout
            \\
        , .{});
    }

    pub fn run(self: SyncCommand, ctx: *router.Context) !void {
        if (self.quiet and (self.json or self.progress_arg != null)) return error.InvalidOutputMode;
        if (self.json and self.progress_arg != null) return error.InvalidOutputMode;
        if (self.jobs_arg) |jobs_arg| {
            const jobs = std.fmt.parseUnsigned(usize, jobs_arg, 10) catch return error.InvalidJobs;
            if (jobs == 0) return error.InvalidJobs;
        }
        if (self.progress_arg) |mode| {
            if (!std.mem.eql(u8, mode, "auto") and !std.mem.eql(u8, mode, "fancy") and !std.mem.eql(u8, mode, "plain")) {
                return error.InvalidOutputMode;
            }
        }

        const fancy = self.progress_arg != null and std.mem.eql(u8, self.progress_arg.?, "fancy");
        const plain = self.progress_arg != null and std.mem.eql(u8, self.progress_arg.?, "plain");
        const show_ui = !self.json and !self.quiet and !plain and
            (fancy or (ctx.env.get("CI") == null and ctx.env.get("MOONSTONE_NO_PROGRESS") == null));
        const events = if (self.json) ctx.events(name) else null;
        ctx.published_count = 0;
        ctx.sync_stage = "startup";
        var data = SyncWorkData{ .cmd = self, .ctx = ctx, .backend = if (show_ui) null else if (self.quiet) .silent else .{ .direct = if (self.json) ctx.stdout else ctx.stderr } };
        progress_runtime.runWorker(ctx.io, ctx.stderr, ctx.allocator, ctx.env, syncWorker, &data, show_ui) catch |err| {
            if (data.error_detail) |detail| ctx.error_detail = detail;
            if (err == error.Cancelled or err == error.Canceled) {
                // The worker group has joined. Terminal output belongs to the
                // uncancelled caller, including when a worker was blocked in I/O.
                if (events) |stream| {
                    if (!stream.finished) try stream.fail(ctx.io, name, "error.Cancelled", .{
                        .error_name = "Cancelled",
                        .stage = ctx.sync_stage,
                        .published = ctx.published_count,
                        .retry = "moon sync",
                    });
                } else if (!self.quiet) {
                    try ctx.stderr.print("Sync cancelled during {s}. Published {d} project(s). Retry with moon sync.\n", .{ ctx.sync_stage, ctx.published_count });
                }
                return error.Cancelled;
            }
            return err;
        };
    }

    pub fn runImpl(self: SyncCommand, ctx: *router.Context, backend: progress_runtime.ProgressBackend) !void {
        try ctx.checkCancellation();
        ctx.sync_stage = "project";
        const allocator = ctx.allocator;
        const io = ctx.io;
        const stdout = ctx.stdout;
        const env = ctx.env;
        const started_ns = nowNs(io);
        const jobs = try materializationJobs(self.jobs_arg);

        var stderr_silencer = try JsonStderrSilencer.init(io, self.json or self.quiet);
        defer stderr_silencer.deinit();
        profiler.mark("sync.begin");

        var report = SyncReport{};
        const emitter = if (self.json) ctx.events(name) else null;

        if (emitter) |e| if (!self.check) {
            try e.emit(io, if (e.seq == 1) .START else .STATUS, name, "sync.begin", .{
                .locked = self.locked,
                .update = self.update,
                .offline = self.offline,
            });
        };

        const project_root = try moonstone.project.discovery.enterRoot(allocator, io, ".");
        defer project_root.deinit(allocator);

        const root = std.Io.Dir.cwd();
        const project_writer = if (!self.check) publication.acquire(root, io) catch |err| {
            if (err == error.ProjectSyncBusy) ctx.error_detail = .{ .message = .{ .msg = "Another sync is writing this project. Retry when it completes." } };
            return err;
        } else null;
        defer if (project_writer) |file| file.close(io);
        if (self.check) {
            if (try publication.needsRecovery(root, io)) {
                ctx.error_detail = .{ .message = .{ .msg = "Sync publication is incomplete. Run 'moon sync' to recover the project." } };
                return error.SyncRecoveryRequired;
            }
        } else {
            const recovery = publication.recover(root, io, allocator) catch |err| {
                if (err == error.InvalidSyncJournal) ctx.error_detail = .{ .message = .{ .msg = "Cannot confirm the interrupted sync state. Preserve .moonstone/sync-stage, .moonstone/env and moonstone.lock for inspection before retrying." } };
                return err;
            };
            if (recovery != .none) {
                if (emitter) |e| try e.emit(io, .STATUS, name, "sync.recovered", .{ .action = @tagName(recovery) });
            }
        }

        const mt_content = std.Io.Dir.cwd().readFileAlloc(io, "moonstone.toml", allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return error.NoProjectFound;
            return err;
        };
        defer allocator.free(mt_content);

        const lock_snapshot = if (self.check) null else try publication.readLock(root, io, allocator);
        defer if (lock_snapshot) |bytes| allocator.free(bytes);
        var mt = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, mt_content);
        defer mt.deinit(allocator);
        if (!self.check) try @import("project_registry.zig").register(ctx, project_root.path);

        if (mt.runtimeName().len == 0) {
            ctx.error_detail = .{ .message = .{ .msg = "moonstone.toml is missing [interpreter]. Run `moon set lua@5.4` or `moon set luajit@2.1` to select one." } };
            return error.MissingRuntime;
        }

        const paths = try moonstone.platform.fs.resolve_moonstone(allocator, env, io);
        defer {
            var p = paths;
            p.deinit(allocator);
        }

        try std.Io.Dir.cwd().createDirPath(io, paths.index);
        const index_db_path = try std.fs.path.join(allocator, &.{ paths.index, "index.sqlite" });
        defer allocator.free(index_db_path);
        const index_db_path_z = try allocator.dupeZ(u8, index_db_path);
        defer allocator.free(index_db_path_z);

        var idx = try moonstone.store.driver.StoreDriver.init(allocator, index_db_path_z);
        defer idx.deinit();

        if (self.check) {
            return try self.runCheck(ctx, &mt, &idx);
        }

        if (self.locked and lock_snapshot == null) return error.LockfileOutOfSync;
        var existing_lock = if (lock_snapshot) |bytes|
            try moonstone.domain.lockfile.LockFile.parse(allocator, bytes)
        else
            moonstone.domain.lockfile.LockFile.init(allocator);
        defer existing_lock.deinit();

        const build_env = try mt.resolveBuildEnv(allocator, env);
        defer {
            for (build_env) |be| {
                allocator.free(be.key);
                allocator.free(be.value);
            }
            allocator.free(build_env);
        }

        if (!self.json) backend.phase("Reading registry configuration...", .{});
        var profile_span = profiler.now();
        const registries = try moonstone.registry.resolver.resolve(allocator, io, env);
        profiler.span("sync.registry.resolve", profile_span);
        defer moonstone.registry.core.deinitResolved(registries, allocator);

        // Direct is the effective plain backend for JSON-free output, including
        // the environment-selected noninteractive path. Keep the callbacks
        // installed for durable completion events, but make every volatile
        // callback path non-interactive.
        const effective_plain = !self.json and switch (backend) {
            .direct => true,
            .queue, .silent => false,
        };
        var resolve_cb_ctx = @import("command.zig").ResolveCallbackContext{
            .io = io,
            .stdout = switch (backend) {
                .direct => |writer| writer,
                .queue, .silent => stdout,
            },
            .emitter = emitter,
            .is_tty = !effective_plain and !self.json and @import("../progress.zig").supportsInteractive(io, env, true),
            .env = env,
            .use_stderr = true,
        };
        // Callback routing: direct mode renders durable completions and queue
        // mode sends events through the WorkerContext. The context above
        // suppresses only volatile frames for effective plain output.
        const on_resolve_cb: ?moonstone.resolution.options.ResolveCallback = switch (backend) {
            .direct => @import("command.zig").onResolveEvent,
            .queue => progress_runtime.onResolveEventProgress,
            .silent => null,
        };
        const on_resolve_ctx: ?*anyopaque = switch (backend) {
            .direct => @ptrCast(&resolve_cb_ctx),
            .queue => @ptrCast(backend.queue),
            .silent => null,
        };
        const on_solver_cb: ?moonstone.resolution.solver.report.SolverCallback = switch (backend) {
            .direct => @import("command.zig").onSolverEvent,
            .queue => progress_runtime.onSolverEventProgress,
            .silent => null,
        };
        const on_solver_ctx: ?*anyopaque = switch (backend) {
            .direct => @ptrCast(&resolve_cb_ctx),
            .queue => @ptrCast(backend.queue),
            .silent => null,
        };
        const plain_task_writer: ?*std.Io.Writer = if (effective_plain) switch (backend) {
            .direct => |writer| writer,
            .queue, .silent => null,
        } else null;
        var plain_task_mutex: std.Io.Mutex = .init;
        const task_reporter = task_protocol.Reporter{
            .cancellation = ctx.cancellation,
            .emitter = emitter,
            .wctx = switch (backend) {
                .direct => null,
                .queue => |worker| worker,
                .silent => null,
            },
            .plain_writer = plain_task_writer,
            .plain_mutex = if (plain_task_writer != null) &plain_task_mutex else null,
        };

        ctx.sync_stage = "resolution";
        try ctx.checkCancellation();

        // 1. Determine active runtime
        const resolve_started_ns = nowNs(io);
        const pkg_name = moonstone.domain.package_spec.canonicalOfficialRuntime(mt.runtimeName());
        const pkg_ver = mt.runtimeConstraint();
        const active_lua_abi = mt.runtimeAbi();
        const host_target = try moonstone.platform.target.hostTarget(allocator);
        defer allocator.free(host_target);
        const lock_target = if (self.target_arg) |target| try allocator.dupe(u8, target) else try allocator.dupe(u8, host_target);
        defer allocator.free(lock_target);
        moonstone.platform.target.validate(lock_target) catch return error.UnsupportedTarget;
        const target_is_host = std.mem.eql(u8, lock_target, host_target);

        const needs_host_rockspec_parser = blk: {
            if (target_is_host) break :blk false;
            for (mt.dependencies.items) |dep| {
                const raw_spec = try dep.toSpecString(allocator);
                defer allocator.free(raw_spec);
                const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, raw_spec);
                defer spec.deinit(allocator);
                const resolver = resolverForPackageSpec(&mt, spec) catch |err| switch (err) {
                    error.RegistryNotFound => {
                        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                        ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "dependency '{s}' specifies unknown registry '{s}'", .{ dep.name, spec.registry orelse "" }) } };
                        return error.RegistryNotFound;
                    },
                    else => return err,
                };
                if (resolver == .rocks) {
                    break :blk true;
                }
            }
            break :blk false;
        };

        if (!self.json) backend.phase("Resolving runtime {s}@{s}...", .{ pkg_name, pkg_ver });

        var coordinator = moonstone.resolution.coordinator.Coordinator{ .allocator = allocator, .io = io };
        profile_span = profiler.now();
        const locked_runtime_profile = if (self.locked and existing_lock.version == 3)
            findLockedRuntimeProfile(&existing_lock, lock_target, pkg_name, mt.runtimeName(), active_lua_abi)
        else
            null;
        if (self.locked and existing_lock.version == 3 and locked_runtime_profile == null) {
            moonstone.diagnostics.error_context.setFmt(
                allocator,
                "moonstone.lock has no profile for target `{s}`, runtime `{s}`, and Lua ABI `{s}`. Run `moon sync --target {s}` first.",
                .{ lock_target, pkg_name, active_lua_abi, lock_target },
            );
            return error.LockedProfileMissing;
        }
        const locked_runtime = if (locked_runtime_profile) |profile| blk: {
            const entry = lockedRuntimeEntry(&existing_lock, profile) orelse return error.LockfileOutOfSync;
            break :blk try lockedRuntimeFromStore(allocator, io, &idx, entry);
        } else null;
        if (locked_runtime != null) profiler.mark("sync.runtime.lock_store_hit");
        if (self.locked and locked_runtime == null) profiler.mark("sync.runtime.lock_store_miss");
        var rt_res = if (locked_runtime) |candidate|
            candidate
        else
            try coordinator.resolve(pkg_name, pkg_ver, idx, registries, .{
                .on_event = on_resolve_cb,
                .on_event_context = on_resolve_ctx,
                .offline = self.offline,
                .build_env = build_env,
                .target = lock_target,
            }, env);
        profiler.span("sync.runtime.resolve", profile_span);
        defer rt_res.deinit(allocator);

        if (emitter) |e| {
            try e.emit(io, .STATUS, rt_res.name, "runtime.resolved", .{
                .name = rt_res.name,
                .version = rt_res.version,
            });
        } else {
            backend.phaseDone("Using interpreter: {s}@{s}", .{ rt_res.name, rt_res.version });
        }

        var mat = moonstone.materialization.materializer.Materializer{
            .allocator = allocator,
            .io = io,
            .environ_map = env,
            .on_event = on_resolve_cb,
            .on_event_context = on_resolve_ctx,
            .lock_target = lock_target,
        };

        const selected_runtime_is_remote = runtimeRequiresProgressRecord(&rt_res);
        var selected_task_buf: [512]u8 = undefined;
        const selected_task_id = task_protocol.formatId(&selected_task_buf, .realize, lock_target, runtimeProgressResolver(.selected), rt_res.name, rt_res.version) catch rt_res.name;
        var selected_progress_ctx = AttributedResolveProgressContext{
            .wctx = task_reporter.wctx,
            .task_id = selected_task_id,
            .forward = on_resolve_cb,
            .forward_context = on_resolve_ctx,
        };
        // Attribute each synchronous runtime fetch on its own Materializer
        // value. `mat` remains the unmodified baseline for later scopes.
        var selected_mat = mat;
        if (selected_runtime_is_remote) {
            selected_mat.on_event = onAttributedResolveEvent;
            selected_mat.on_event_context = @ptrCast(&selected_progress_ctx);
            queueRuntimeMaterializationInventory(task_reporter, lock_target, .selected, &rt_res);
            reportRuntimeMaterializationState(task_reporter, io, lock_target, .selected, &rt_res, 1, "running", "materializing selected runtime");
        }

        profile_span = profiler.now();
        const rt_mat_res = switch (rt_res.location) {
            .local_store, .local_path => moonstone.materialization.materializer.MaterializeResult{
                .path = try allocator.dupe(u8, rt_res.local_path.?),
                .artifact_hash = try allocator.dupe(u8, rt_res.artifact_hash),
            },
            .remote => switch (rt_res.origin) {
                .moonstone_registry => |r| blk: {
                    const materialized = selected_mat.materialize_remote(
                        r.url,
                        r.token,
                        r.descriptor_path,
                        rt_res.remote_desc.?,
                        r.artifact_idx,
                    ) catch |err| {
                        if (selected_runtime_is_remote) reportRuntimeMaterializationState(task_reporter, io, lock_target, .selected, &rt_res, 2, "failed", @errorName(err));
                        if (!target_is_host) {
                            moonstone.diagnostics.error_context.setFmt(
                                allocator,
                                "Target `{s}` needs a compatible runtime artifact for {s}@{s}. The selected registry artifact could not be materialized ({s}); publish or configure that target runtime before syncing this profile.",
                                .{ lock_target, rt_res.name, rt_res.version, @errorName(err) },
                            );
                            return error.ForeignTargetRuntimeUnavailable;
                        }
                        return err;
                    };
                    break :blk materialized;
                },
                else => return error.UnsupportedOriginForRuntime,
            },
        };
        if (selected_runtime_is_remote) reportRuntimeMaterializationState(task_reporter, io, lock_target, .selected, &rt_res, 2, "completed", "selected runtime materialized");
        profiler.span("sync.runtime.materialize", profile_span);
        defer rt_mat_res.deinit(allocator);
        switch (rt_res.location) {
            .local_path => report.path_link_projections += 1,
            .local_store => report.store_hits += 1,
            .remote => switch (rt_res.origin) {
                .moonstone_registry => {
                    report.downloads += 1;
                    report.materializations += 1;
                },
                else => {},
            },
        }

        // A foreign runtime must never execute on the host merely to evaluate
        // a LuaRocks declaration. When the manifest names a rocks dependency,
        // materialize the matching host runtime as an execution-only parser
        // tool. It is deliberately absent from the foreign profile and lock.
        var host_rockspec_parser: ?[]const u8 = null;
        defer if (host_rockspec_parser) |path| allocator.free(path);
        if (needs_host_rockspec_parser) {
            if (!self.json) backend.phase("Preparing host Lua parser for LuaRocks metadata...", .{});

            var parser_runtime = coordinator.resolve(pkg_name, pkg_ver, idx, registries, .{
                .on_event = on_resolve_cb,
                .on_event_context = on_resolve_ctx,
                .offline = self.offline,
                .build_env = build_env,
                .target = host_target,
            }, env) catch |err| {
                moonstone.diagnostics.error_context.setFmt(
                    allocator,
                    "Foreign target `{s}` requires a host Lua runtime to evaluate LuaRocks metadata for {s}@{s}; configure or publish the host runtime first ({s}).",
                    .{ lock_target, pkg_name, pkg_ver, @errorName(err) },
                );
                return error.ForeignTargetRocksParserUnavailable;
            };
            defer parser_runtime.deinit(allocator);

            const host_parser_is_remote = runtimeRequiresProgressRecord(&parser_runtime);
            var host_task_buf: [512]u8 = undefined;
            const host_task_id = task_protocol.formatId(&host_task_buf, .realize, host_target, runtimeProgressResolver(.host_parser), parser_runtime.name, parser_runtime.version) catch parser_runtime.name;
            var host_progress_ctx = AttributedResolveProgressContext{
                .wctx = task_reporter.wctx,
                .task_id = host_task_id,
                .forward = on_resolve_cb,
                .forward_context = on_resolve_ctx,
            };
            // Do not overwrite selected_mat/mat with a callback context that
            // belongs only to this host-parser materialization.
            var host_mat = mat;
            if (host_parser_is_remote) {
                host_mat.on_event = onAttributedResolveEvent;
                host_mat.on_event_context = @ptrCast(&host_progress_ctx);
                queueRuntimeMaterializationInventory(task_reporter, host_target, .host_parser, &parser_runtime);
                reportRuntimeMaterializationState(task_reporter, io, host_target, .host_parser, &parser_runtime, 1, "running", "materializing host parser runtime");
            }

            const parser_materialized = switch (parser_runtime.location) {
                .local_store, .local_path => moonstone.materialization.materializer.MaterializeResult{
                    .path = try allocator.dupe(u8, parser_runtime.local_path.?),
                    .artifact_hash = try allocator.dupe(u8, parser_runtime.artifact_hash),
                },
                .remote => switch (parser_runtime.origin) {
                    .moonstone_registry => |r| host_mat.materialize_remote(
                        r.url,
                        r.token,
                        r.descriptor_path,
                        parser_runtime.remote_desc.?,
                        r.artifact_idx,
                    ) catch |err| {
                        if (host_parser_is_remote) reportRuntimeMaterializationState(task_reporter, io, host_target, .host_parser, &parser_runtime, 2, "failed", @errorName(err));
                        moonstone.diagnostics.error_context.setFmt(
                            allocator,
                            "Foreign target `{s}` requires a materialized host Lua runtime to evaluate LuaRocks metadata ({s}).",
                            .{ lock_target, @errorName(err) },
                        );
                        return error.ForeignTargetRocksParserUnavailable;
                    },
                    else => return error.UnsupportedOriginForRuntime,
                },
            };
            if (host_parser_is_remote) reportRuntimeMaterializationState(task_reporter, io, host_target, .host_parser, &parser_runtime, 2, "completed", "host parser runtime materialized");
            defer parser_materialized.deinit(allocator);

            host_rockspec_parser = moonstone.resolution.sources.luarocks.find_runtime_lua_executable(
                allocator,
                io,
                parser_materialized.path,
                env,
            ) catch |err| {
                moonstone.diagnostics.error_context.setFmt(
                    allocator,
                    "Foreign target `{s}` cannot use the host runtime as a LuaRocks parser ({s}).",
                    .{ lock_target, @errorName(err) },
                );
                return error.ForeignTargetRocksParserUnavailable;
            };
        }

        var lazy_rockspec_parser = ForeignRocksMetadataInterpreter{
            .allocator = allocator,
            .io = io,
            .env = env,
            .index = idx,
            .registries = registries,
            .runtime_name = pkg_name,
            .runtime_constraint = pkg_ver,
            .foreign_target = lock_target,
            .offline = self.offline,
            .build_env = build_env,
            .on_event = on_resolve_cb,
            .on_event_context = on_resolve_ctx,
            .materializer = &mat,
            .reporter = task_reporter,
        };
        defer lazy_rockspec_parser.deinit();

        // Enrich store-hit artifacts with source provenance from the registry.
        // When an artifact was already in the local store, the initial materialization
        // may have predated registry descriptors gaining source_url/source_kind.
        // This fetches the source payload and updates the on-disk manifest so that
        // downstream tools (e.g. Meteorite cross-compilation) can access source archives.
        if (rt_res.location == .local_store and !self.offline and !self.locked) {
            for (registries) |reg| {
                const remote_res = coordinator.resolve_remote(
                    pkg_name,
                    pkg_ver,
                    reg.url,
                    reg.token,
                    .{
                        .on_event = on_resolve_cb,
                        .on_event_context = on_resolve_ctx,
                        .offline = false,
                        .build_env = build_env,
                    },
                    env,
                ) catch null;
                if (remote_res) |rr| {
                    defer {
                        var mut_desc = rr.desc;
                        mut_desc.deinit(allocator);
                        allocator.free(rr.descriptor_path);
                    }
                    mat.enrich_source_provenance(
                        rt_mat_res.path,
                        reg.url,
                        reg.token,
                        rr.descriptor_path,
                        rr.desc,
                        rr.artifact_idx,
                    ) catch |err| {
                        // Best-effort: enrichment failure should not break sync
                        if (!self.json) backend.warning("source provenance enrichment skipped: {s}", .{@errorName(err)});
                    };
                    break;
                }
            }
        }

        mat.runtime_path = rt_mat_res.path;
        const runtime_c_api = moonstone.runtime.c_api.fromRuntime(rt_res.name, rt_res.lua_api, active_lua_abi);
        const rt_recipe_options = moonstone.store.facade.RecipeOptions{
            .kind = @tagName(rt_res.kind),
            .name = rt_res.name,
            .version = rt_res.version,
            .source_hash = if (rt_res.remote_desc) |rd| rd.artifact[rt_res.artifact_idx orelse 0].hash else "",
            .materializer = if (rt_res.remote_desc) |rd| (if (rd.artifact[0].materialize) |m| m.kind else "prebuilt") else "prebuilt",
            .strategy = if (rt_res.remote_desc) |rd| (if (rd.artifact[0].materialize) |m| m.strategy orelse "default" else "local") else "local",
            .lua_abi = active_lua_abi,
            .target = lock_target,
        };

        profile_span = profiler.now();
        const rt_recipe_hash = try moonstone.store.facade.computeRecipeHash(allocator, rt_recipe_options);
        profiler.span("sync.runtime.recipe_hash", profile_span);
        defer allocator.free(rt_recipe_hash);

        // 2. Solve dependencies
        profile_span = profiler.now();
        var targets = std.ArrayList(moonstone.resolution.solver.term.Term).empty;
        defer {
            for (targets.items) |t| {
                var mut_t = t;
                mut_t.deinit(allocator);
            }
            targets.deinit(allocator);
        }

        // Add runtime to targets
        try targets.append(allocator, .{
            .name = try allocator.dupe(u8, rt_res.name),
            .range = try moonstone.domain.semver.VersionRange.parse(allocator, rt_res.version),
            .resolver = .moonstone,
        });

        // Add explicit dependencies
        for (mt.dependencies.items) |dep| {
            const raw_spec = try dep.toSpecString(allocator);
            defer allocator.free(raw_spec);
            const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, raw_spec);
            defer spec.deinit(allocator);

            const selected_resolver = resolverForPackageSpec(&mt, spec) catch |err| switch (err) {
                error.RegistryNotFound => {
                    if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                    ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "dependency '{s}' specifies unknown registry '{s}'", .{ dep.name, spec.registry orelse "" }) } };
                    return error.RegistryNotFound;
                },
                else => return err,
            };

            try targets.append(allocator, .{
                .name = try allocator.dupe(u8, if (selected_resolver == .rocks) spec.name else dep.name),
                .range = if (selected_resolver == .artifact)
                    try moonstone.domain.semver.VersionRange.parse(allocator, "*")
                else if (selected_resolver == .rocks)
                    try moonstone.domain.semver.VersionRange.parseLuaRocks(allocator, spec.constraint orelse "*")
                else
                    try moonstone.domain.semver.VersionRange.parse(allocator, spec.constraint orelse "*"),
                .resolver = selected_resolver,
                .registry = try registryIdentityForPackageSpec(allocator, spec, selected_resolver),
                .role = dep.role,
            });
        }
        profiler.spanCount("sync.targets.build", profile_span, "targets", targets.items.len);

        profile_span = profiler.now();
        var provider_impl = try allocator.create(moonstone.resolution.provider.graph_provider.RegistryProvider);
        provider_impl.init(
            allocator,
            io,
            idx,
            registries,
            .{
                .on_event = on_resolve_cb,
                .on_event_context = on_resolve_ctx,
                .offline = self.offline,
                .prefer_local = !self.update,
                .runtime = active_lua_abi,
                .runtime_c_api = runtime_c_api,
                .runtime_artifact_hash = rt_res.artifact_hash,
                .runtime_path = rt_mat_res.path,
                .build_env = build_env,
                .target = lock_target,
            },
            env,
            host_rockspec_parser,
            if (!target_is_host) ForeignRocksMetadataInterpreter.provide else null,
            if (!target_is_host) @ptrCast(&lazy_rockspec_parser) else null,
            targets.items,
        );
        profiler.spanCount("sync.provider.plan", profile_span, "targets", targets.items.len);
        defer {
            provider_impl.deinit();
            allocator.destroy(provider_impl);
        }

        // Add runtime artifact to provider to keep it pinned
        {
            const arena = provider_impl.arena.allocator();
            try provider_impl.artifacts.append(arena, .{
                .name = try arena.dupe(u8, rt_res.name),
                .kind = rt_res.kind,
                .artifact_hash = try arena.dupe(u8, rt_mat_res.artifact_hash),
                .version = try arena.dupe(u8, rt_res.version),
                .local_path = try arena.dupe(u8, rt_mat_res.path),
                .origin = try rt_res.origin.clone(arena),
                .remote_desc = if (rt_res.remote_desc) |rd| try rd.clone(arena) else null,
            });
        }

        // v3 locks carry multiple target profiles. Select only the requested
        // target/runtime/ABI closure; legacy flat locks are migration input and
        // must be refreshed before they can be replayed normally.
        var replay_entries = std.ArrayList(*const moonstone.domain.lockfile.LockEntry).empty;
        defer replay_entries.deinit(allocator);
        const selected_profile = if (existing_lock.version == 3)
            findLockedRuntimeProfile(&existing_lock, lock_target, rt_res.name, mt.runtimeName(), active_lua_abi)
        else
            null;
        if (selected_profile) |profile| {
            for (profile.packages) |reference| {
                const realization = existing_lock.findRealization(reference.realization_hash) orelse return error.LockfileOutOfSync;
                try replay_entries.append(allocator, realization);
            }
        } else if (existing_lock.version == 2) {
            for (existing_lock.packages.items) |*entry| try replay_entries.append(allocator, entry);
        }

        // A former member must never silently fall through to a same-named registry package.
        if (!self.update or self.locked) try rejectLegacySources(replay_entries.items);

        var solution: std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact) = .empty;
        defer {
            var sit = solution.iterator();
            while (sit.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            solution.deinit(allocator);
        }

        const lock_runtime_matches = lockedEntriesRuntimeMatch(replay_entries.items, rt_res.name, rt_res.version, active_lua_abi);
        const requirements = try requirementsHash(allocator, mt.dependencies.items);
        defer allocator.free(requirements);
        const lock_deps_match = (selected_profile == null or profileRequirementsMatch(selected_profile.?, requirements)) and
            lockedEntriesDependenciesMatch(mt.dependencies.items, replay_entries.items);
        const lock_target_state = lockReplayEntriesTargetState(replay_entries.items, lock_target);
        if (self.locked) {
            if (existing_lock.version == 3 and selected_profile == null) {
                moonstone.diagnostics.error_context.setFmt(
                    allocator,
                    "moonstone.lock has no profile for target `{s}`, runtime `{s}`, and Lua ABI `{s}`. Run `moon sync --target {s}` first.",
                    .{ lock_target, rt_res.name, active_lua_abi, lock_target },
                );
                return error.LockedProfileMissing;
            }
            switch (lock_target_state) {
                .compatible => {},
                .legacy_native => {
                    moonstone.diagnostics.error_context.setFmt(
                        allocator,
                        "moonstone.lock uses the legacy target `native`. Run `moon sync --update` to record the concrete host target `{s}` before using `--locked`.",
                        .{lock_target},
                    );
                    return error.LegacyNativeLockTarget;
                },
                .incompatible => {
                    moonstone.diagnostics.error_context.setFmt(
                        allocator,
                        "moonstone.lock targets a different host realization. Run `moon sync --update` on `{s}` to create its concrete target profile.",
                        .{lock_target},
                    );
                    return error.LockedTargetIncompatible;
                },
            }
            if (!lock_runtime_matches or !lock_deps_match) return error.LockfileOutOfSync;
        }
        if (!self.update and existing_lock.packages.items.len > 0 and (!lock_runtime_matches or !lock_deps_match)) {
            if (!lock_runtime_matches) profiler.mark("sync.lock.replay.skip.runtime_mismatch");
            if (!lock_deps_match) profiler.mark("sync.lock.replay.skip.dependencies_changed");
        }
        const path_sources_need_migration = try lockPathSourcesNeedMigration(allocator, project_root.path, &existing_lock);
        const can_replay_lock = !self.update and !self.reconcile and !path_sources_need_migration and existing_lock.version == 3 and selected_profile != null and replay_entries.items.len > 0 and lock_runtime_matches and lock_deps_match and lock_target_state == .compatible;
        const replay_lock = self.locked or can_replay_lock;

        // Realizations made for tools on another Lua ABI than the project's
        // (see `ForeignScopePlan`): replayed from the lock, or realized below.
        var scoped = ScopedRealizations{};
        defer scoped.deinit(allocator);

        if (replay_lock) {
            // Lockfile replay mode: bypass PubGrub and retrieve exact artifacts by hash.
            // This is the default fast path; use --update to ask PubGrub for the newest
            // versions allowed by moonstone.toml constraints.
            if (emitter) |e| {
                try e.emit(io, .STATUS, name, "resolution.locked_replay", .{ .packages = replay_entries.items.len });
            } else {
                backend.phase("Replaying target profile ({d} package{s})...", .{ replay_entries.items.len, if (replay_entries.items.len == 1) "" else "s" });
            }

            profile_span = profiler.now();
            var locked_replay_jobs = std.ArrayList(LockedReplayJob).empty;
            defer {
                for (locked_replay_jobs.items) |*job| job.deinit(allocator);
                locked_replay_jobs.deinit(allocator);
            }
            // Tool-scoped realizations are built on their tool's interpreter,
            // which is itself part of this replay: they follow it.
            var scoped_replay_jobs = std.ArrayList(LockedReplayJob).empty;
            defer {
                for (scoped_replay_jobs.items) |*job| job.deinit(allocator);
                scoped_replay_jobs.deinit(allocator);
            }
            for (replay_entries.items) |entry| {
                if (entry.scopes.len > 0) {
                    try scoped_replay_jobs.append(allocator, .{ .entry = entry });
                    continue;
                }
                const is_link = std.mem.eql(u8, entry.artifact_hash, "link");
                const is_path = std.mem.eql(u8, entry.artifact_hash, "path");
                if (is_link or is_path) {
                    const source_path = if (is_link)
                        try allocator.dupe(u8, entry.source)
                    else
                        try moonstone.resolution.sources.path.resolveLockSource(allocator, project_root.path, entry.source);
                    defer allocator.free(source_path);
                    const source_label = if (is_link) "link" else "path";
                    try checkLocalSourceAvailableForReplay(allocator, io, entry.name, entry.version, source_label, source_path);
                    try checkLinkedRuntimeAbiForReplay(allocator, io, ctx, &mt, active_lua_abi, entry.name, entry.version, source_path);
                    // These entries never enter the remote replay scheduler.
                    // They still belong to the replay closure, already ready,
                    // and must be inventoried before the direct insertion into
                    // `solution` so replay does not hide link/path work.
                    try queueLockedReplayInventory(allocator, task_reporter, lock_target, entry, true);
                    reportLockedReplayReady(task_reporter, io, lock_target, entry);
                    const candidate = moonstone.resolution.candidate.Candidate{
                        .name = try allocator.dupe(u8, entry.name),
                        .version = try allocator.dupe(u8, entry.version),
                        .kind = entry.kind,
                        .artifact_hash = try allocator.dupe(u8, entry.artifact_hash),
                        .lua_abi = if (entry.lua_abi.len > 0) try allocator.dupe(u8, entry.lua_abi) else null,
                        .local_path = if (source_path.len > 0) try allocator.dupe(u8, source_path) else null,
                        .origin = if (is_link)
                            .{ .link = try allocator.dupe(u8, source_path) }
                        else
                            .{ .path = try allocator.dupe(u8, source_path) },
                        .location = .{ .local_path = try allocator.dupe(u8, source_path) },
                    };
                    try solution.put(allocator, try allocator.dupe(u8, entry.name), candidate);
                    continue;
                }

                try locked_replay_jobs.append(allocator, .{ .entry = entry });
            }

            if (locked_replay_jobs.items.len > 0) {
                // Queue the closure as a single deterministic inventory before
                // the replay scheduler is allowed to emit a lifecycle event.
                for (locked_replay_jobs.items) |*job| {
                    try queueLockedReplayInventory(allocator, task_reporter, lock_target, job.entry, false);
                }
                const locked_profile_uses_rocks = blk: {
                    if (target_is_host or host_rockspec_parser != null) break :blk false;
                    for (locked_replay_jobs.items) |job| {
                        if (std.mem.eql(u8, job.entry.resolver, "rocks")) break :blk true;
                    }
                    break :blk false;
                };
                const replay_lua_exe = host_rockspec_parser orelse if (locked_profile_uses_rocks)
                    try ForeignRocksMetadataInterpreter.provide(@ptrCast(&lazy_rockspec_parser))
                else
                    null;

                var mutex_alloc = MutexAllocator{
                    .parent = allocator,
                    .io = io,
                };
                var pool = LockedReplayPool{
                    .allocator = mutex_alloc.allocator(),
                    .io = io,
                    .env = env,
                    .index_db_path_z = index_db_path_z,
                    .registries = registries,
                    .provider_options = provider_impl.options,
                    .lua_exe = replay_lua_exe,
                    .targets = targets.items,
                    .target = lock_target,
                    .jobs = locked_replay_jobs.items,
                    .policy = .{
                        .offline = self.offline,
                        .allow_remote_artifacts = true,
                        .allow_source_rematerialization = true,
                    },
                    .wctx = switch (backend) {
                        .direct => null,
                        .queue => |w| w,
                        .silent => null,
                    },
                    .reporter = task_reporter,
                };
                try pool.execute(jobs);
            }

            for (locked_replay_jobs.items) |*job| {
                if (job.err) |err| {
                    const entry = job.entry;
                    if (err == error.LockedArtifactMissing) {
                        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                        ctx.error_detail = .{
                            .locked_artifact_missing = .{
                                .name = try ctx.allocator.dupe(u8, entry.name),
                                .version = try ctx.allocator.dupe(u8, entry.version),
                                .resolver = if (entry.resolver.len > 0) try ctx.allocator.dupe(u8, entry.resolver) else null,
                                .artifact_hash = try ctx.allocator.dupe(u8, entry.artifact_hash),
                            },
                        };
                    }
                    return err;
                }

                const candidate = job.result orelse return error.LockedReplayMissingResult;
                try solution.put(allocator, try allocator.dupe(u8, job.entry.name), candidate);
                job.result = null;
            }

            for (scoped_replay_jobs.items) |*job| {
                const entry = job.entry;
                const owner_name = entry.scopes[0];
                const owner = solutionPackage(&solution, owner_name) orelse {
                    moonstone.diagnostics.error_context.setFmt(allocator, "moonstone.lock realizes {s}@{s} for tool {s}, which the lock does not contain. Run `moon sync` to refresh the lockfile.", .{ entry.name, entry.version, owner_name });
                    return error.LockfileOutOfSync;
                };
                const owner_runtime_spec = blk: {
                    if (owner.runtime) |runtime| if (isResolvableRuntimeSpec(runtime)) break :blk try allocator.dupe(u8, runtime);
                    break :blk try runtimeSpecFromStoredArtifact(allocator, io, idx, owner.artifact_hash);
                } orelse {
                    moonstone.diagnostics.error_context.setFmt(allocator, "Tool {s} declares no interpreter, but moonstone.lock realizes {s}@{s} for its own Lua ABI {s}. Run `moon sync` to refresh the lockfile.", .{ owner.name, entry.name, entry.version, entry.lua_abi });
                    return error.LockfileOutOfSync;
                };
                defer allocator.free(owner_runtime_spec);
                const scope_runtime = try scopeRuntimeFor(allocator, io, env, &solution, .{ .solution = &solution }, owner_runtime_spec, entry.lua_abi) orelse {
                    moonstone.diagnostics.error_context.setFmt(allocator, "The interpreter {s} of tool {s} is missing from moonstone.lock; it is needed to replay {s}@{s}. Run `moon sync` to refresh the lockfile.", .{ owner_runtime_spec, owner.name, entry.name, entry.version });
                    return error.LockfileOutOfSync;
                };
                defer scope_runtime.deinit(allocator);

                try queueLockedReplayInventory(allocator, task_reporter, lock_target, entry, false);
                var mutex_alloc = MutexAllocator{ .parent = allocator, .io = io };
                var pool = LockedReplayPool{
                    .allocator = mutex_alloc.allocator(),
                    .io = io,
                    .env = env,
                    .index_db_path_z = index_db_path_z,
                    .registries = registries,
                    .provider_options = scope_runtime.options(provider_impl.options),
                    .lua_exe = scope_runtime.lua_exe orelse host_rockspec_parser,
                    .targets = targets.items,
                    .target = lock_target,
                    .jobs = job[0..1],
                    .policy = .{
                        .offline = self.offline,
                        .allow_remote_artifacts = true,
                        .allow_source_rematerialization = true,
                    },
                    .wctx = switch (backend) {
                        .direct => null,
                        .queue => |w| w,
                        .silent => null,
                    },
                    .reporter = task_reporter,
                };
                try pool.execute(1);
                if (job.err) |err| return err;
                const candidate = job.result orelse return error.LockedReplayMissingResult;
                job.result = null;
                if (candidate.local_path == null) {
                    candidate.deinit(allocator);
                    return error.LockedReplayMissingResult;
                }
                const primary = solutionPackage(&solution, entry.name) == null;
                const realization = scoped.add(allocator, entry.name, candidate.artifact_hash, entry.lua_abi, primary) catch |err| {
                    candidate.deinit(allocator);
                    return err;
                };
                for (entry.scopes) |scope| try realization.addOwner(allocator, scope);
                if (primary) {
                    try solution.put(allocator, try allocator.dupe(u8, entry.name), candidate);
                } else {
                    realization.candidate = candidate;
                }
            }

            report.requested_targets = replay_entries.items.len;
            report.resolved_packages = solution.count();
            report.resolve_ms = elapsedMs(io, resolve_started_ns);
            profiler.spanCount("sync.lock.replay", profile_span, "packages", solution.count());
            if (emitter) |e| {
                try e.emit(io, .STATUS, name, "resolution.complete", .{
                    .requested_targets = report.requested_targets,
                    .resolved_packages = report.resolved_packages,
                    .elapsed_ms = report.resolve_ms,
                });
            }
        } else {
            if (replay_entries.items.len > 0 and !lock_deps_match and !self.json) {
                backend.phase("moonstone.toml changed; resolving a new lockfile...", .{});
            } else if (self.reconcile and !self.json) {
                backend.phase("Reconciling dependency closure...", .{});
            } else if (self.update and !self.json) {
                backend.phase("Updating lockfile within declared constraints...", .{});
            }

            var metadata_prefetch = moonstone.resolution.metadata_prefetch.RocksMetadataPrefetch.init(
                io,
                env,
                provider_impl.options,
                try provider_impl.luaMetadataInterpreter(),
            );
            defer metadata_prefetch.deinit();
            metadata_prefetch.setCancellationFlag(ctx.cancellation);
            var metadata_task_context = MetadataPrefetchTaskContext{
                .io = io,
                .reporter = task_reporter,
                .target = lock_target,
            };
            metadata_prefetch.setTaskCallback(reportMetadataPrefetchTask, @ptrCast(&metadata_task_context));

            if (!self.offline) {
                for (targets.items) |target| {
                    if (target.resolver != .rocks) continue;
                    const base = provider_impl.luarocksMetadataBaseFor(target.registry);
                    try metadata_prefetch.addVersions(
                        target.name,
                        base,
                        provider_impl.options.target orelse "",
                        provider_impl.options.runtime orelse "",
                    );
                }
            }

            if (metadata_prefetch.hasEntries()) {
                if (!self.json) backend.phase("Prefetching LuaRocks metadata...", .{});
                try metadata_prefetch.execute(jobs);

                // The solver commonly selects the newest direct candidate
                // within each declared range. Prefetch that rockspec now; if
                // PubGrub later selects an older version, it retains the
                // existing synchronous fallback and therefore its semantics.
                for (targets.items) |target| {
                    if (target.resolver != .rocks) continue;
                    const base = provider_impl.luarocksMetadataBaseFor(target.registry);
                    const versions = metadata_prefetch.findVersions(
                        target.name,
                        base,
                        provider_impl.options.target orelse "",
                        provider_impl.options.runtime orelse "",
                    ) orelse continue;
                    const version = exactVersionForMetadataPrefetch(target.range) orelse
                        preferredVersionForMetadataPrefetch(versions, target.range) orelse continue;
                    const version_text = try version.toString(allocator);
                    defer allocator.free(version_text);
                    try metadata_prefetch.addDependencies(
                        target.name,
                        version_text,
                        base,
                        provider_impl.options.target orelse "",
                        provider_impl.options.runtime orelse "",
                    );
                }
                if (metadata_prefetch.hasPendingEntries()) try metadata_prefetch.execute(jobs);
                provider_impl.setRocksMetadataPrefetch(&metadata_prefetch);
                if (!self.json) backend.phaseDone("LuaRocks metadata prepared.", .{});
            }

            profile_span = profiler.now();
            var solver = moonstone.resolution.solver.pubgrub.Solver.init(allocator, provider_impl.get_provider(), .{
                .io = io,
                .on_event = on_solver_cb,
                .on_event_context = on_solver_ctx,
            });
            defer solver.deinit();
            profiler.span("sync.pubgrub.init", profile_span);

            if (emitter) |e| {
                try e.emit(io, .STATUS, name, "resolution.begin", .{ .targets = targets.items.len });
            } else {
                backend.phase("Solving dependencies...", .{});
            }
            profile_span = profiler.now();
            solution = solver.solve(targets.items) catch |err| {
                if (err == error.StoreDependencyMetadataIncomplete) {
                    if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                    ctx.error_detail = .{ .message = .{ .msg = try allocator.dupe(u8, "A cached package lacks complete dependency metadata. Reconcile online with 'moon sync --update' before resolving offline; exact lock replay remains available.") } };
                    return err;
                }
                if (err == error.NoSolution) {
                    if (provider_impl.offline_diagnostic) |diag| {
                        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                        ctx.error_detail = .{
                            .offline_transitive_missing = .{
                                .child_name = try ctx.allocator.dupe(u8, diag.child_name),
                                .child_resolver = if (diag.child_resolver) |r|
                                    try ctx.allocator.dupe(u8, r.asString())
                                else
                                    null,
                                .child_constraint = try ctx.allocator.dupe(u8, diag.child_constraint),
                                .parent_name = try ctx.allocator.dupe(u8, diag.parent_name),
                                .parent_version = try ctx.allocator.dupe(u8, diag.parent_version),
                                .parent_resolver = if (diag.parent_resolver) |r|
                                    try ctx.allocator.dupe(u8, r.asString())
                                else
                                    null,
                                .parent_manifest_path = try ctx.allocator.dupe(u8, diag.parent_manifest_path),
                            },
                        };
                        return error.OfflineTransitiveArtifactMissing;
                    }
                    if (solver.last_conflict) |inc| {
                        var aw = std.Io.Writer.Allocating.init(allocator);
                        defer aw.deinit();
                        try moonstone.resolution.solver.report.explain(&aw.writer, inc, allocator);
                        ctx.error_detail = .{ .message = .{ .msg = try allocator.dupe(u8, aw.writer.buffer[0..aw.writer.end]) } };
                    } else {
                        ctx.error_detail = .{ .message = .{ .msg = try allocator.dupe(u8, "No compatible resolution could be found.") } };
                    }
                    return err;
                }
                if (err == error.LinkedRuntimeAbiMismatch) {
                    if (provider_impl.linked_runtime_diagnostic) |diag| {
                        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                        if (diag.suggested_role) |sr| {
                            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "linked package {s}@{s} requires Lua ABI {s}, but the root project selected ABI {s}. Linked manifest: {s}\nIf this is a development CLI tool, add it with --{s} instead.", .{ diag.package_name, diag.package_version, diag.required_abi, diag.active_abi, diag.manifest_path, sr }) } };
                        } else {
                            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "linked package {s}@{s} requires Lua ABI {s}, but the root project selected ABI {s}. Linked manifest: {s}", .{ diag.package_name, diag.package_version, diag.required_abi, diag.active_abi, diag.manifest_path }) } };
                        }
                    }
                }
                return err;
            };
            profiler.spanCount("sync.pubgrub.solve", profile_span, "packages", solution.count());
            if (!self.json) backend.phaseDone("Resolved {d} dependencies.", .{solution.count()});
            // The solver owns the complete dependency closure. Materialization
            // consumes its candidates without replacing or extending the graph.

            report.requested_targets = targets.items.len;
            report.resolved_packages = solution.count();
            report.resolve_ms = elapsedMs(io, resolve_started_ns);
            if (emitter) |e| {
                if (!self.check) {
                    try e.emit(io, .PROGRESS, name, "sync.resolved", .{
                        .dependencies = solution.count(),
                        .elapsed_ms = report.resolve_ms,
                    });
                }
            }
        }
        report.requested_targets = targets.items.len;
        report.resolved_packages = solution.count();
        report.resolve_ms = elapsedMs(io, resolve_started_ns);
        if (emitter) |e| {
            try e.emit(io, .STATUS, name, "resolution.complete", .{
                .requested_targets = report.requested_targets,
                .resolved_packages = report.resolved_packages,
                .elapsed_ms = report.resolve_ms,
            });
        }

        // Compute dependency groups for each resolved package
        var package_roles = std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)).empty;
        defer {
            var git = package_roles.iterator();
            while (git.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                for (entry.value_ptr.items) |g| allocator.free(g);
                entry.value_ptr.deinit(allocator);
            }
            package_roles.deinit(allocator);
        }

        const GroupCtx = struct {
            allocator: std.mem.Allocator,
            groups: *std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)),

            fn addGroup(gctx: *@This(), grp_pkg_name: []const u8, group: []const u8) !void {
                const gop = try gctx.groups.getOrPut(gctx.allocator, grp_pkg_name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try gctx.allocator.dupe(u8, grp_pkg_name);
                    gop.value_ptr.* = std.ArrayList([]const u8).empty;
                }
                for (gop.value_ptr.items) |existing| {
                    if (std.mem.eql(u8, existing, group)) return;
                }
                try gop.value_ptr.append(gctx.allocator, try gctx.allocator.dupe(u8, group));
            }
        };

        var group_ctx = GroupCtx{ .allocator = allocator, .groups = &package_roles };

        // Step 1: Mark direct root dependencies
        for (mt.dependencies.items) |dep| {
            const raw_spec = try dep.toSpecString(allocator);
            defer allocator.free(raw_spec);
            const spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, raw_spec);
            defer spec.deinit(allocator);
            const selected_resolver = resolverForPackageSpec(&mt, spec) catch |err| switch (err) {
                error.RegistryNotFound => {
                    if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                    ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "dependency '{s}' specifies unknown registry '{s}'", .{ dep.name, spec.registry orelse "" }) } };
                    return error.RegistryNotFound;
                },
                else => return err,
            };
            const dep_pkg_name = if (selected_resolver == .rocks) spec.name else dep.name;
            const group_name = @tagName(dep.role);
            try group_ctx.addGroup(dep_pkg_name, group_name);
        }

        // Step 2: Build dependency graph from resolved packages
        const DependencyGraphEdge = struct {
            name: []const u8,
            role: moonstone.domain.manifest.DependencyRole,
        };
        var dep_graph = std.StringArrayHashMapUnmanaged(std.ArrayList(DependencyGraphEdge)).empty;
        defer {
            var dit = dep_graph.iterator();
            while (dit.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                for (entry.value_ptr.items) |edge| allocator.free(edge.name);
                entry.value_ptr.deinit(allocator);
            }
            dep_graph.deinit(allocator);
        }

        {
            var sol_it = solution.iterator();
            while (sol_it.next()) |entry| {
                const sol_pkg_name = entry.key_ptr.*;
                const pkg = entry.value_ptr.*;

                const deps = deps_blk: {
                    var deps = std.ArrayList(DependencyGraphEdge).empty;
                    errdefer {
                        for (deps.items) |edge| allocator.free(edge.name);
                        deps.deinit(allocator);
                    }

                    if (pkg.remote_desc) |desc| {
                        for (desc.dependencies) |dep| {
                            const dep_name = dep.name;
                            try deps.append(allocator, .{
                                .name = try allocator.dupe(u8, dep_name),
                                .role = dep.role,
                            });
                        }
                    } else if (pkg.local_path) |lp| {
                        if (pkg.origin.isLocalSource()) {
                            const manifest_path = try std.fs.path.join(allocator, &.{ lp, "moonstone.toml" });
                            defer allocator.free(manifest_path);
                            var content: ?[]const u8 = null;
                            if (std.Io.Dir.cwd().access(io, manifest_path, .{})) |_| {
                                content = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
                            } else |err| {
                                if (err != error.FileNotFound) return err;
                            }
                            if (content) |c| {
                                defer allocator.free(c);
                                var lmt = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, c);
                                defer lmt.deinit(allocator);
                                for (lmt.dependencies.items) |dep| {
                                    const raw_spec = try dep.toSpecString(allocator);
                                    defer allocator.free(raw_spec);
                                    const dspec = try moonstone.domain.package_spec.parsePackageSpec(allocator, raw_spec);
                                    defer dspec.deinit(allocator);
                                    const selected_resolver = resolverForPackageSpec(&mt, dspec) catch |err| switch (err) {
                                        error.RegistryNotFound => {
                                            if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                                            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "dependency '{s}' specifies unknown registry '{s}'", .{ dep.name, dspec.registry orelse "" }) } };
                                            return error.RegistryNotFound;
                                        },
                                        else => return err,
                                    };
                                    const dname = if (selected_resolver == .rocks) dspec.name else dep.name;
                                    try deps.append(allocator, .{
                                        .name = try allocator.dupe(u8, dname),
                                        .role = dep.role,
                                    });
                                }
                            }
                        } else {
                            const manifest_path = try std.fs.path.join(allocator, &.{ lp, "manifest.toml" });
                            defer allocator.free(manifest_path);
                            var content: ?[]const u8 = null;
                            if (std.Io.Dir.cwd().access(io, manifest_path, .{})) |_| {
                                content = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
                            } else |err| {
                                if (err != error.FileNotFound) return err;
                            }
                            if (content) |c| {
                                defer allocator.free(c);
                                var sm = try moonstone.domain.manifest.StoreManifest.parse(allocator, c);
                                defer sm.deinit(allocator);
                                for (sm.dependencies) |dep| {
                                    try deps.append(allocator, .{
                                        .name = try allocator.dupe(u8, dep.name),
                                        .role = dep.role,
                                    });
                                }
                            }
                        }
                    }
                    break :deps_blk deps;
                };

                const gop = try dep_graph.getOrPut(allocator, sol_pkg_name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try allocator.dupe(u8, sol_pkg_name);
                }
                gop.value_ptr.* = deps;
            }
        }

        // Source LuaRocks candidates are still remote at this point, so their
        // manifest cannot yet provide edges above. Preserve the role-aware
        // metadata captured by the graph provider during PubGrub discovery.
        for (provider_impl.store_dependency_origins.items) |origin| {
            const parent_art = blk: {
                for (solution.keys(), solution.values()) |k, *v| {
                    if (std.ascii.eqlIgnoreCase(k, origin.parent_name)) break :blk v;
                }
                break :blk null;
            } orelse continue;
            if (!versionsMatch(origin.parent_version, parent_art.version)) continue;
            if (!solutionContainsPackage(&solution, origin.child_name)) continue;
            const gop = try dep_graph.getOrPut(allocator, origin.parent_name);
            if (!gop.found_existing) {
                gop.key_ptr.* = try allocator.dupe(u8, origin.parent_name);
                gop.value_ptr.* = std.ArrayList(DependencyGraphEdge).empty;
            }
            try gop.value_ptr.append(allocator, .{
                .name = try allocator.dupe(u8, origin.child_name),
                .role = origin.child_role,
            });
        }

        // Step 3: Propagate groups via BFS
        {
            var queue = std.ArrayList(struct { name: []const u8, group: []const u8 }).empty;
            defer {
                for (queue.items) |item| {
                    allocator.free(item.name);
                    allocator.free(item.group);
                }
                queue.deinit(allocator);
            }

            var rgit = package_roles.iterator();
            while (rgit.next()) |entry| {
                for (entry.value_ptr.items) |g| {
                    try queue.append(allocator, .{
                        .name = try allocator.dupe(u8, entry.key_ptr.*),
                        .group = try allocator.dupe(u8, g),
                    });
                }
            }

            var visited = std.StringArrayHashMapUnmanaged(void).empty;
            defer {
                var vit = visited.iterator();
                while (vit.next()) |ventry| allocator.free(ventry.key_ptr.*);
                visited.deinit(allocator);
            }

            while (queue.items.len > 0) {
                const current = queue.swapRemove(0);
                defer {
                    allocator.free(current.name);
                    allocator.free(current.group);
                }

                const vkey = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ current.name, current.group });
                defer allocator.free(vkey);
                if (visited.contains(vkey)) continue;
                try visited.put(allocator, try allocator.dupe(u8, vkey), {});

                try group_ctx.addGroup(current.name, current.group);

                if (dep_graph.get(current.name)) |children| {
                    for (children.items) |edge| {
                        const parent_role = moonstone.domain.manifest.parseDependencyRole(current.group) catch return error.InvalidDependencyRole;
                        const child_role = if (edge.role == .runtime) parent_role else edge.role;
                        try queue.append(allocator, .{
                            .name = try allocator.dupe(u8, edge.name),
                            .group = try allocator.dupe(u8, @tagName(child_role)),
                        });
                    }
                }
            }
        }

        // Tools on another Lua ABI than the project's, and what only they need.
        // Their scopes exist only in a host environment.
        var foreign_plan = if (target_is_host)
            try computeForeignScopePlan(allocator, io, idx, &mt, &solution, &dep_graph, .{ .solution = &solution }, active_lua_abi)
        else
            ForeignScopePlan{};
        defer foreign_plan.deinit(allocator);

        // 3. Materialize all chosen artifacts
        const materialize_started_ns = nowNs(io);
        profile_span = profiler.now();
        if (emitter) |e| {
            try e.emit(io, .STATUS, name, "materialization.begin", .{ .packages = report.resolved_packages });
        } else {
            backend.phase("Materializing {d} packages...", .{solution.count()});
        }

        ctx.sync_stage = "materialization";
        try ctx.checkCancellation();

        // ── Phase 1: Parallel download + materialize remote packages ───────
        var download_jobs = std.ArrayList(DownloadJob).empty;
        defer {
            for (download_jobs.items) |*job| job.deinit(allocator);
            download_jobs.deinit(allocator);
        }
        var job_map = std.StringHashMap(usize).init(allocator);
        defer job_map.deinit();
        var rocks_jobs = std.ArrayList(RocksJob).empty;
        defer {
            for (rocks_jobs.items) |*job| job.deinit(allocator);
            rocks_jobs.deinit(allocator);
        }
        var rocks_build_dependencies = std.StringArrayHashMapUnmanaged([]const []const u8).empty;
        defer {
            var build_it = rocks_build_dependencies.iterator();
            while (build_it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                for (entry.value_ptr.*) |dependency| allocator.free(dependency);
                if (entry.value_ptr.*.len > 0) allocator.free(entry.value_ptr.*);
            }
            rocks_build_dependencies.deinit(allocator);
        }

        {
            var prescan = solution.iterator();
            while (prescan.next()) |entry| {
                const p = entry.value_ptr.*;
                if (p.location == .remote and p.origin == .moonstone_registry) {
                    try download_jobs.append(allocator, .{ .pkg = entry.value_ptr });
                    try job_map.put(try allocator.dupe(u8, entry.key_ptr.*), download_jobs.items.len - 1);
                } else if (!replay_lock and p.location == .remote and p.origin == .luarocks and p.local_path == null) {
                    var job = RocksJob{ .pkg = entry.value_ptr, .defer_if_native = foreign_plan.toolOnly(p.name) };
                    job.build_dependency_names = try collectSolvedRocksDependencyNames(
                        allocator,
                        provider_impl.store_dependency_origins.items,
                        &solution,
                        p.name,
                        false,
                    );
                    errdefer {
                        for (job.build_dependency_names) |dependency_name| allocator.free(dependency_name);
                        if (job.build_dependency_names.len > 0) allocator.free(job.build_dependency_names);
                    }
                    job.scope_dependency_names = try collectSolvedRocksDependencyNames(
                        allocator,
                        provider_impl.store_dependency_origins.items,
                        &solution,
                        p.name,
                        true,
                    );
                    try rocks_jobs.append(allocator, job);
                }
            }
        }

        // Include already-local records as immediately ready package rows: a
        // materialization closure is an inventory, not merely network work.
        // This is intentionally after prescan but before either pool starts.
        if (shouldEmitResolvedInventory(replay_lock)) {
            var inventory_it = solution.iterator();
            while (inventory_it.next()) |entry| {
                const pkg = entry.value_ptr;
                try queueResolvedPackageInventory(allocator, task_reporter, lock_target, .realize, pkg, pkg.location != .remote);
            }
        }

        if (download_jobs.items.len > 0 or rocks_jobs.items.len > 0) {
            var mutex_alloc = MutexAllocator{
                .parent = allocator,
                .io = io,
            };
            const safe_allocator = mutex_alloc.allocator();
            if (download_jobs.items.len > 0) {
                var pool = DownloadPool{
                    .allocator = safe_allocator,
                    .io = io,
                    .env = env,
                    .jobs = download_jobs.items,
                    .target = lock_target,
                    .runtime_path = rt_mat_res.path,
                    .wctx = switch (backend) {
                        .direct => null,
                        .queue => |w| w,
                        .silent => null,
                    },
                    .reporter = task_reporter,
                    .on_resolve_cb = on_resolve_cb,
                    .on_resolve_ctx = on_resolve_ctx,
                };
                pool.execute(jobs) catch |err| {
                    for (pool.jobs) |*job| {
                        if (job.missing_external_paths) |missing_paths| {
                            if (ctx.error_detail) |*old| old.deinit(allocator);
                            ctx.error_detail = .{ .external_dependency_paths = missing_paths };
                            job.missing_external_paths = null;
                            break;
                        }
                    }
                    return err;
                };
            }
            if (rocks_jobs.items.len > 0) {
                const rocks_lua_exe = provider_impl.lua_exe orelse host_rockspec_parser orelse if (!target_is_host)
                    try ForeignRocksMetadataInterpreter.provide(@ptrCast(&lazy_rockspec_parser))
                else
                    null;
                var pool = RocksPool{
                    .allocator = safe_allocator,
                    .io = io,
                    .env = env,
                    .jobs = rocks_jobs.items,
                    .selected = &solution,
                    .downloaded = download_jobs.items,
                    .target = lock_target,
                    .options = .{
                        .on_event = on_resolve_cb,
                        .on_event_context = on_resolve_ctx,
                        .offline = self.offline,
                        .runtime = active_lua_abi,
                        .runtime_c_api = runtime_c_api,
                        .runtime_artifact_hash = rt_res.artifact_hash,
                        .runtime_path = rt_mat_res.path,
                        .lua_exe = rocks_lua_exe,
                        .build_env = build_env,
                        .target = lock_target,
                    },
                    .wctx = switch (backend) {
                        .direct => null,
                        .queue => |w| w,
                        .silent => null,
                    },
                    .reporter = task_reporter,
                    .preparation_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(safe_allocator),
                    .request_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(safe_allocator),
                };
                defer pool.deinit();
                pool.execute(jobs) catch |err| {
                    for (pool.jobs) |*job| {
                        if (job.missing_external_paths) |missing_paths| {
                            if (ctx.error_detail) |*old| old.deinit(allocator);
                            ctx.error_detail = .{ .external_dependency_paths = missing_paths };
                            job.missing_external_paths = null;
                            break;
                        }
                    }
                    return err;
                };
                for (pool.jobs) |job| {
                    if (job.build_dependency_names.len == 0) continue;
                    const owned_dependencies = try mergeDependencyNames(allocator, &.{}, job.build_dependency_names);
                    errdefer {
                        for (owned_dependencies) |dependency| allocator.free(dependency);
                        allocator.free(owned_dependencies);
                    }
                    try rocks_build_dependencies.put(
                        allocator,
                        try allocator.dupe(u8, job.pkg.name),
                        owned_dependencies,
                    );
                }
            }
        }

        // Check for download errors before proceeding to serial phase.
        for (download_jobs.items) |dj| {
            if (dj.err) |err| {
                // Stash error detail for the main thread.
                if (dj.pkg.name.len > 0) {
                    ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Failed to materialize {s}: {s}", .{ dj.pkg.name, @errorName(err) }) } };
                }
                return err;
            }
        }
        for (rocks_jobs.items) |*job| {
            if (job.err) |err| {
                ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Failed to materialize {s}: {s}", .{ job.pkg.name, @errorName(err) }) } };
                return err;
            }
            if (job.result) |result| {
                job.pkg.*.deinit(allocator);
                job.pkg.* = result;
                job.pkg.*.location = .local_store;
                job.result = null;
                report.materializations += 1;
            }
        }

        // Native rocks only tools on another Lua ABI need were left out of the
        // pool above: realize them on the first such tool's interpreter.
        for (foreign_plan.owners.items, 0..) |owner, owner_index| {
            var group = std.ArrayList(RocksJob).empty;
            defer {
                for (group.items) |*job| job.deinit(allocator);
                group.deinit(allocator);
            }
            for (rocks_jobs.items) |*job| {
                if (!job.deferred) continue;
                const owners_of = foreign_plan.ownersOf(job.pkg.name);
                if (owners_of.len == 0 or owners_of[0] != owner_index) continue;
                try group.append(allocator, .{
                    .pkg = job.pkg,
                    .build_dependency_names = job.build_dependency_names,
                    .scope_dependency_names = job.scope_dependency_names,
                });
                job.build_dependency_names = &.{};
                job.scope_dependency_names = &.{};
            }
            if (group.items.len == 0) continue;

            const materialized = MaterializedLookup{ .solution = &solution, .job_map = &job_map, .download_jobs = download_jobs.items };
            const scope_runtime = try scopeRuntimeFor(allocator, io, env, &solution, materialized, owner.runtime_spec, owner.abi) orelse {
                moonstone.diagnostics.error_context.setFmt(allocator, "Tool {s} runs on {s}, which was not resolved with it; its native dependencies cannot be built for its Lua ABI {s}.", .{ owner.name, owner.runtime_spec, owner.abi });
                return error.IsolatedRuntimeResolutionFailed;
            };
            defer scope_runtime.deinit(allocator);
            if (!self.json) backend.phase("Building {d} native package{s} for {s} on Lua {s}...", .{ group.items.len, if (group.items.len == 1) "" else "s", owner.name, owner.abi });

            var mutex_alloc = MutexAllocator{ .parent = allocator, .io = io };
            const safe_allocator = mutex_alloc.allocator();
            var pool = RocksPool{
                .allocator = safe_allocator,
                .io = io,
                .env = env,
                .jobs = group.items,
                .selected = &solution,
                .downloaded = download_jobs.items,
                .target = lock_target,
                .options = scope_runtime.options(.{
                    .on_event = on_resolve_cb,
                    .on_event_context = on_resolve_ctx,
                    .offline = self.offline,
                    .lua_exe = provider_impl.lua_exe orelse host_rockspec_parser,
                    .build_env = build_env,
                    .target = lock_target,
                }),
                .wctx = switch (backend) {
                    .direct => null,
                    .queue => |w| w,
                    .silent => null,
                },
                .reporter = task_reporter,
                .preparation_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(safe_allocator),
                .request_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(safe_allocator),
            };
            defer pool.deinit();
            pool.execute(jobs) catch |err| {
                for (pool.jobs) |*job| {
                    if (job.missing_external_paths) |missing_paths| {
                        if (ctx.error_detail) |*old| old.deinit(allocator);
                        ctx.error_detail = .{ .external_dependency_paths = missing_paths };
                        job.missing_external_paths = null;
                        break;
                    }
                }
                return err;
            };
            for (group.items) |*job| {
                if (job.err) |err| {
                    ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Failed to materialize {s} for {s} (Lua {s}): {s}", .{ job.pkg.name, owner.name, owner.abi, @errorName(err) }) } };
                    return err;
                }
                const result = job.result orelse continue;
                job.result = null;
                job.pkg.*.deinit(allocator);
                job.pkg.* = result;
                job.pkg.*.location = .local_store;
                report.materializations += 1;
                const realization = try scoped.add(allocator, job.pkg.name, job.pkg.artifact_hash, owner.abi, true);
                realization.new_in_lock = true;
                for (foreign_plan.ownersOf(job.pkg.name)) |other_index| {
                    const other = foreign_plan.owners.items[other_index];
                    if (moonstone.resolution.options.runtimeAbiMatches(owner.abi, other.abi)) try realization.addOwner(allocator, other.name);
                }
            }
        }

        // The solver may also have picked, from the store, a realization of
        // such a rock for the project's ABI (a previous sync made it). Only
        // tools on another ABI need it: realize it on their interpreter
        // instead of keeping one nothing can load.
        if (!replay_lock) {
            const materialized = MaterializedLookup{ .solution = &solution, .job_map = &job_map, .download_jobs = download_jobs.items };
            for (solution.keys(), solution.values()) |key, *pkg| {
                if (pkg.location == .remote or !foreign_plan.toolOnly(key)) continue;
                if (scoped.primaryFor(pkg.name, pkg.artifact_hash) != null) continue;
                const location = materialized.find(key) orelse continue;
                const stored = try storedCompatAt(allocator, io, location.path) orelse continue;
                defer stored.deinit(allocator);
                if (!stored.native or !stored.rocks) continue;
                const owner = foreign_plan.owners.items[foreign_plan.ownersOf(key)[0]];
                if (moonstone.resolution.options.runtimeAbiMatches(owner.abi, if (stored.lua_abi.len > 0) stored.lua_abi else active_lua_abi)) continue;
                const scope_runtime = try scopeRuntimeFor(allocator, io, env, &solution, materialized, owner.runtime_spec, owner.abi) orelse continue;
                defer scope_runtime.deinit(allocator);
                if (!self.json) backend.phase("Building {s}@{s} for {s} on Lua {s}...", .{ pkg.name, pkg.version, owner.name, owner.abi });
                const candidate = realizeRockForScope(allocator, io, env, pkg, &scope_runtime, provider_impl.options) catch |err| {
                    if (ctx.error_detail == null) {
                        ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Failed to materialize {s} for {s} (Lua {s}): {s}", .{ pkg.name, owner.name, owner.abi, @errorName(err) }) } };
                    }
                    return err;
                };
                pkg.deinit(allocator);
                pkg.* = candidate;
                report.materializations += 1;
                const realization = try scoped.add(allocator, pkg.name, pkg.artifact_hash, owner.abi, true);
                realization.new_in_lock = true;
                for (foreign_plan.ownersOf(key)) |other_index| {
                    const other = foreign_plan.owners.items[other_index];
                    if (moonstone.resolution.options.runtimeAbiMatches(owner.abi, other.abi)) try realization.addOwner(allocator, other.name);
                }
            }
        }

        var live_links = std.ArrayList(moonstone.project.linker.LiveLink).empty;
        defer {
            for (live_links.items) |ll| {
                allocator.free(ll.name);
                allocator.free(ll.source_path);
                allocator.free(ll.mode);
                allocator.free(ll.pkg_name);
                allocator.free(ll.pkg_version);
            }
            live_links.deinit(allocator);
        }

        var projected_artifacts = std.ArrayList(moonstone.project.linker.ProjectedArtifact).empty;
        defer {
            for (projected_artifacts.items) |pa| {
                allocator.free(pa.name);
                allocator.free(pa.version);
                allocator.free(pa.constraint);
                if (pa.resolver) |r| allocator.free(r);
                allocator.free(pa.artifact_hash);
                if (pa.lua_abi) |a| allocator.free(a);
                if (pa.lua_api) |a| allocator.free(a);
                if (pa.target) |t| allocator.free(t);
                if (pa.path) |p| allocator.free(p);
            }
            projected_artifacts.deinit(allocator);
        }

        const is_rt_live = std.mem.eql(u8, rt_mat_res.artifact_hash, "link") or std.mem.eql(u8, rt_mat_res.artifact_hash, "path");
        if (is_rt_live) {
            try live_links.append(allocator, .{
                .name = try allocator.dupe(u8, rt_res.name),
                .source_path = try allocator.dupe(u8, rt_mat_res.path),
                .mode = try allocator.dupe(u8, if (std.mem.eql(u8, rt_mat_res.artifact_hash, "link")) "link" else "path"),
                .pkg_name = try allocator.dupe(u8, rt_res.name),
                .pkg_version = try allocator.dupe(u8, rt_res.version),
                .pkg_kind = .runtime,
                .role = .runtime,
            });
        } else {
            try projected_artifacts.append(allocator, try projectedArtifactFromPkg(allocator, &mt, &rt_res, rt_mat_res.path, rt_mat_res.artifact_hash, .runtime));
        }

        // v2 and early v3 locks have a flat realization set without profile
        // ownership. They are migration input, not a second target closure to
        // preserve. Once v3 profiles exist, retain all other target profiles.
        var next_lock = if (existing_lock.version == 3 and existing_lock.profiles.items.len > 0)
            try existing_lock.clone(allocator)
        else
            moonstone.domain.lockfile.LockFile.init(allocator);
        defer next_lock.deinit();
        // A v3 lock retains realizations for every recorded target profile.
        // Re-solving only the active profile must not leave an obsolete
        // absolute path locator behind in another profile: that still leaks
        // the original checkout and makes the lock non-portable. Normalize
        // every retained path realization before serializing the new lock.
        try migratePathLockSources(allocator, project_root.path, &next_lock);
        const new_realization_start = next_lock.packages.items.len;

        if (!replay_lock) {
            try next_lock.packages.append(allocator, .{
                .name = try allocator.dupe(u8, rt_res.name),
                .version = try allocator.dupe(u8, rt_res.version),
                .kind = rt_res.kind,
                .source_hash = if (rt_res.remote_desc) |descriptor| try allocator.dupe(u8, descriptor.artifact[rt_res.artifact_idx orelse 0].hash) else &.{},
                .recipe_hash = try allocator.dupe(u8, rt_recipe_hash),
                .artifact_hash = try allocator.dupe(u8, rt_mat_res.artifact_hash),
                .runtime = try allocator.dupe(u8, rt_res.name),
                .lua_abi = try allocator.dupe(u8, active_lua_abi),
                .target = try allocator.dupe(u8, lock_target),
                .constellation = try allocator.dupe(u8, "default"),
                .resolver = try allocator.dupe(u8, "moonstone"),
                .registry = &.{},
                .source = &.{},
                .source_kind = try allocator.dupe(u8, "runtime"),
                .source_payload = &.{},
                .source_url = &.{},
                .rockspec = &.{},
                .rockspec_hash = &.{},
                .rockspec_payload = &.{},
                .replay_mode = .artifact_only,
                .roles = &.{},
            });
        }

        var sit = solution.iterator();
        var materialize_index: usize = 0;
        const materialize_total = solution.count();
        while (sit.next()) |entry| {
            materialize_index += 1;
            const pkg_name_sol = entry.key_ptr.*;
            const pkg = entry.value_ptr.*;

            if (!self.json) {
                backend.status("materialize", "Materializing [{d}/{d}] {s}@{s}...", .{ materialize_index, materialize_total, pkg.name, pkg.version });
            }

            const pkg_is_live_source = std.mem.eql(u8, pkg.artifact_hash, "link") or std.mem.eql(u8, pkg.artifact_hash, "path");
            if (!target_is_host and pkg.local_path != null and pkg_is_live_source) {
                moonstone.diagnostics.error_context.setFmt(
                    allocator,
                    "Cannot realize live {s} dependency {s}@{s} for foreign target `{s}`. Use a registry or artifact-backed dependency for cross-target profiles.",
                    .{ if (std.mem.eql(u8, pkg.artifact_hash, "link")) "link" else "path", pkg.name, pkg.version, lock_target },
                );
                return error.ForeignTargetLiveSourceUnsupported;
            }
            if (pkg.local_path) |lp| {
                // If it's a link or path, handle it separately
                const is_link = std.mem.eql(u8, pkg.artifact_hash, "link");
                const is_path = std.mem.eql(u8, pkg.artifact_hash, "path");

                if (is_link or is_path) {
                    var entry_roles = std.ArrayList([]const u8).empty;
                    defer {
                        for (entry_roles.items) |group| allocator.free(group);
                        entry_roles.deinit(allocator);
                    }
                    if (package_roles.get(pkg.name)) |groups| {
                        for (groups.items) |group| {
                            try entry_roles.append(allocator, try allocator.dupe(u8, group));
                        }
                    }
                    try next_lock.packages.append(allocator, .{
                        .name = try allocator.dupe(u8, pkg.name),
                        .version = try allocator.dupe(u8, pkg.version),
                        .kind = pkg.kind,
                        .source_hash = &.{},
                        .recipe_hash = &.{},
                        .artifact_hash = try allocator.dupe(u8, pkg.artifact_hash),
                        .runtime = try allocator.dupe(u8, active_lua_abi),
                        .lua_abi = try allocator.dupe(u8, pkg.lua_abi orelse active_lua_abi),
                        .target = try allocator.dupe(u8, lock_target),
                        .constellation = try allocator.dupe(u8, "default"),
                        .resolver = try allocator.dupe(u8, if (is_link) "link" else "path"),
                        .registry = try lockRegistryForPackage(allocator, &pkg, &existing_lock),
                        .source = if (is_path)
                            try moonstone.resolution.sources.path.lockSource(allocator, project_root.path, lp)
                        else
                            try allocator.dupe(u8, lp),
                        .source_kind = try allocator.dupe(u8, if (is_link) "live_link" else "local_path"),
                        .source_payload = &.{},
                        .source_url = &.{},
                        .rockspec = &.{},
                        .rockspec_hash = &.{},
                        .rockspec_payload = &.{},
                        .replay_mode = .artifact_only,
                        .roles = try entry_roles.toOwnedSlice(allocator),
                    });
                    try live_links.append(allocator, .{
                        .name = try allocator.dupe(u8, pkg_name_sol),
                        .source_path = try allocator.dupe(u8, lp),
                        .mode = try allocator.dupe(u8, if (is_link) "link" else "path"),
                        .pkg_name = try allocator.dupe(u8, pkg.name),
                        .pkg_version = try allocator.dupe(u8, pkg.version),
                        .pkg_kind = pkg.kind,
                        .role = roleForResolvedPackage(&mt, pkg_name_sol),
                    });
                    report.path_link_projections += 1;
                    continue;
                }

                if (pkg.artifact_hash.len > 0) {
                    if (std.mem.eql(u8, pkg.name, rt_res.name)) {
                        continue;
                    } else if (replay_lock) {
                        const lock_entry = findReplayEntry(replay_entries.items, pkg.name) orelse return error.LockfileOutOfSync;
                        if (!std.mem.eql(u8, lock_entry.version, pkg.version)) return error.LockfileOutOfSync;
                        if (moonstone.resolution.locked_realizer.requiresExactArtifactHash(lock_entry) and !std.mem.eql(u8, lock_entry.artifact_hash, pkg.artifact_hash)) {
                            moonstone.diagnostics.error_context.setFmt(
                                allocator,
                                "Locked artifact hash mismatch for {s}@{s}. Expected {s}, but replay produced {s}. Restore the exact artifact or run 'moon sync --update' to create a new lockfile.",
                                .{ pkg.name, pkg.version, lock_entry.artifact_hash, pkg.artifact_hash },
                            );
                            return error.ArtifactHashMismatch;
                        }
                        if (lock_entry.source_hash.len > 0 and pkg.source_hash.len > 0 and !std.mem.eql(u8, lock_entry.source_hash, pkg.source_hash)) return error.LockfileOutOfSync;
                    } else {
                        const recipe_hash = if (pkg.remote_desc) |rd| rd.artifact[pkg.artifact_idx orelse 0].recipe_hash else "";
                        var entry_roles = std.ArrayList([]const u8).empty;
                        defer {
                            for (entry_roles.items) |g| allocator.free(g);
                            entry_roles.deinit(allocator);
                        }
                        if (package_roles.get(pkg.name)) |glist| {
                            for (glist.items) |g| {
                                try entry_roles.append(allocator, try allocator.dupe(u8, g));
                            }
                        }
                        var store_prov_opt = @import("lock_provenance.zig").read(allocator, io, lp) catch null;
                        defer if (store_prov_opt) |*store_prov| store_prov.deinit(allocator);
                        const store_source_hash = if (store_prov_opt) |store_prov| store_prov.source_hash else "";
                        const store_recipe_hash = if (store_prov_opt) |store_prov| store_prov.recipe_hash else "";
                        const store_source = if (store_prov_opt) |store_prov| store_prov.source else "";
                        const store_source_kind = if (store_prov_opt) |store_prov| store_prov.source_kind else "";
                        const store_source_payload = if (store_prov_opt) |store_prov| store_prov.source_payload else "";
                        const store_source_url = if (store_prov_opt) |store_prov| store_prov.source_url else "";
                        const store_rockspec = if (store_prov_opt) |store_prov| store_prov.rockspec else "";
                        const store_rockspec_hash = if (store_prov_opt) |store_prov| store_prov.rockspec_hash else "";
                        const store_rockspec_payload = if (store_prov_opt) |store_prov| store_prov.rockspec_payload else "";
                        try next_lock.packages.append(allocator, .{
                            .name = try allocator.dupe(u8, pkg.name),
                            .version = try allocator.dupe(u8, pkg.version),
                            .kind = pkg.kind,
                            .source_hash = if (store_source_hash.len > 0) try allocator.dupe(u8, store_source_hash) else if (pkg.source_hash.len > 0) try allocator.dupe(u8, pkg.source_hash) else &.{},
                            .recipe_hash = if (store_recipe_hash.len > 0) try allocator.dupe(u8, store_recipe_hash) else if (pkg.recipe_hash.len > 0) try allocator.dupe(u8, pkg.recipe_hash) else try allocator.dupe(u8, recipe_hash),
                            .artifact_hash = try allocator.dupe(u8, pkg.artifact_hash),
                            .runtime = try allocator.dupe(u8, active_lua_abi),
                            .lua_abi = try allocator.dupe(u8, pkg.lua_abi orelse active_lua_abi),
                            .target = try allocator.dupe(u8, lock_target),
                            .constellation = try allocator.dupe(u8, "default"),
                            .resolver = try allocator.dupe(u8, switch (pkg.origin) {
                                .luarocks => "rocks",
                                .moonstone_registry => "moonstone",
                                .link => "link",
                                .path => "path",
                                .artifact_hash => blk: {
                                    if (existing_lock.find(pkg.name)) |ex_pkg| {
                                        if (ex_pkg.resolver.len > 0 and !std.mem.eql(u8, ex_pkg.resolver, "store")) {
                                            break :blk ex_pkg.resolver;
                                        }
                                    }
                                    if (store_rockspec.len > 0 or store_rockspec_hash.len > 0) {
                                        break :blk "rocks";
                                    }
                                    break :blk "store";
                                },
                            }),
                            .registry = try lockRegistryForPackage(allocator, &pkg, &existing_lock),
                            .source = if (store_source.len > 0) try allocator.dupe(u8, store_source) else switch (pkg.origin) {
                                .moonstone_registry => if (pkg.source.len > 0) try allocator.dupe(u8, pkg.source) else if (pkg.registry_url) |url| try allocator.dupe(u8, url) else &.{},
                                .luarocks => |r| try allocator.dupe(u8, r.url),
                                .link => |p| try allocator.dupe(u8, p),
                                .path => |p| try allocator.dupe(u8, p),
                                .artifact_hash => &.{},
                            },
                            .source_kind = if (store_source_kind.len > 0) try allocator.dupe(u8, store_source_kind) else &.{},
                            .source_payload = if (store_source_payload.len > 0) try allocator.dupe(u8, store_source_payload) else &.{},
                            .source_url = if (store_source_url.len > 0) try allocator.dupe(u8, store_source_url) else &.{},
                            .rockspec = if (store_rockspec.len > 0) try allocator.dupe(u8, store_rockspec) else if (pkg.rockspec.len > 0) try allocator.dupe(u8, pkg.rockspec) else &.{},
                            .rockspec_hash = if (store_rockspec_hash.len > 0) try allocator.dupe(u8, store_rockspec_hash) else if (pkg.rockspec_hash.len > 0) try allocator.dupe(u8, pkg.rockspec_hash) else &.{},
                            .rockspec_payload = if (store_rockspec_payload.len > 0) try allocator.dupe(u8, store_rockspec_payload) else &.{},
                            .replay_mode = blk: {
                                const sk = if (store_source_kind.len > 0) store_source_kind else "";
                                if (std.mem.eql(u8, sk, "zig_cc") or std.mem.eql(u8, sk, "cmake") or std.mem.eql(u8, sk, "native_cmodule")) {
                                    break :blk moonstone.domain.replay_contract.ReplayMode.declared_host;
                                }
                                if (moonstone.resolution.locked_realizer.assessMaterializerCapability(sk) == .source_replay_supported) {
                                    break :blk moonstone.domain.replay_contract.ReplayMode.portable_source;
                                }
                                break :blk moonstone.domain.replay_contract.ReplayMode.artifact_only;
                            },
                            .roles = try entry_roles.toOwnedSlice(allocator),
                            .build_dependencies = if (rocks_build_dependencies.get(pkg.name)) |dependencies|
                                try mergeDependencyNames(allocator, &.{}, dependencies)
                            else
                                &.{},
                        });
                    }
                    if (package_roles.get(pkg.name)) |glist| {
                        for (glist.items) |g| {
                            const role = moonstone.domain.manifest.parseDependencyRole(g) catch return error.InvalidDependencyRole;
                            try projected_artifacts.append(allocator, try projectedArtifactFromPkg(allocator, &mt, &pkg, pkg.local_path, pkg.artifact_hash, role));
                        }
                    } else {
                        try projected_artifacts.append(allocator, try projectedArtifactFromPkg(allocator, &mt, &pkg, pkg.local_path, pkg.artifact_hash, .runtime));
                    }
                    report.store_hits += 1;
                    continue;
                }
            }

            // Materialize remote or store-existing
            switch (pkg.location) {
                .remote => switch (pkg.origin) {
                    .moonstone_registry => {
                        report.downloads += 1;
                        report.materializations += 1;
                    },
                    else => {},
                },
                .local_store => report.store_hits += 1,
                .local_path => {},
            }
            // Use pre-computed result from the download pool, or handle
            // local store/path packages inline.
            const m_res = blk: {
                if (job_map.get(pkg_name_sol)) |ji| {
                    if (download_jobs.items[ji].result) |r| break :blk r;
                    // Should have errored above; defensive fallback.
                    return error.MaterializerFailed;
                }
                break :blk moonstone.materialization.materializer.MaterializeResult{
                    .path = try allocator.dupe(u8, pkg.local_path.?),
                    .artifact_hash = try allocator.dupe(u8, pkg.artifact_hash),
                };
            };
            defer m_res.deinit(allocator);

            if (replay_lock) {
                const lock_entry = findReplayEntry(replay_entries.items, pkg.name) orelse return error.LockfileOutOfSync;
                if (!std.mem.eql(u8, lock_entry.version, pkg.version)) return error.LockfileOutOfSync;
                if (moonstone.resolution.locked_realizer.requiresExactArtifactHash(lock_entry) and !std.mem.eql(u8, lock_entry.artifact_hash, m_res.artifact_hash)) {
                    moonstone.diagnostics.error_context.setFmt(
                        allocator,
                        "Locked artifact hash mismatch for {s}@{s}. Expected {s}, but replay produced {s}. Restore the exact artifact or run 'moon sync --update' to create a new lockfile.",
                        .{ pkg.name, pkg.version, lock_entry.artifact_hash, m_res.artifact_hash },
                    );
                    return error.ArtifactHashMismatch;
                }
                if (lock_entry.source_hash.len > 0 and pkg.source_hash.len > 0 and !std.mem.eql(u8, lock_entry.source_hash, pkg.source_hash)) return error.LockfileOutOfSync;
            } else if (!std.mem.eql(u8, pkg.name, rt_res.name)) {
                const recipe_hash = if (pkg.remote_desc) |rd| rd.artifact[pkg.artifact_idx orelse 0].recipe_hash else "";
                var entry_roles = std.ArrayList([]const u8).empty;
                defer {
                    for (entry_roles.items) |g| allocator.free(g);
                    entry_roles.deinit(allocator);
                }
                if (package_roles.get(pkg.name)) |glist| {
                    for (glist.items) |g| {
                        try entry_roles.append(allocator, try allocator.dupe(u8, g));
                    }
                }
                var store_prov_opt = @import("lock_provenance.zig").read(allocator, io, m_res.path) catch null;
                defer if (store_prov_opt) |*store_prov| store_prov.deinit(allocator);
                const store_source_hash = if (store_prov_opt) |store_prov| store_prov.source_hash else "";
                const store_recipe_hash = if (store_prov_opt) |store_prov| store_prov.recipe_hash else "";
                const store_source = if (store_prov_opt) |store_prov| store_prov.source else "";
                const store_source_kind = if (store_prov_opt) |store_prov| store_prov.source_kind else "";
                const store_source_payload = if (store_prov_opt) |store_prov| store_prov.source_payload else "";
                const store_source_url = if (store_prov_opt) |store_prov| store_prov.source_url else "";
                const store_rockspec = if (store_prov_opt) |store_prov| store_prov.rockspec else "";
                const store_rockspec_hash = if (store_prov_opt) |store_prov| store_prov.rockspec_hash else "";
                const store_rockspec_payload = if (store_prov_opt) |store_prov| store_prov.rockspec_payload else "";
                try next_lock.packages.append(allocator, .{
                    .name = try allocator.dupe(u8, pkg.name),
                    .version = try allocator.dupe(u8, pkg.version),
                    .kind = pkg.kind,
                    .source_hash = if (store_source_hash.len > 0) try allocator.dupe(u8, store_source_hash) else if (pkg.source_hash.len > 0) try allocator.dupe(u8, pkg.source_hash) else &.{},
                    .recipe_hash = if (store_recipe_hash.len > 0) try allocator.dupe(u8, store_recipe_hash) else if (pkg.recipe_hash.len > 0) try allocator.dupe(u8, pkg.recipe_hash) else try allocator.dupe(u8, recipe_hash),
                    .artifact_hash = try allocator.dupe(u8, m_res.artifact_hash),
                    .runtime = try allocator.dupe(u8, active_lua_abi),
                    .lua_abi = try allocator.dupe(u8, pkg.lua_abi orelse active_lua_abi),
                    .target = try allocator.dupe(u8, lock_target),
                    .constellation = try allocator.dupe(u8, "default"),
                    .resolver = try allocator.dupe(u8, switch (pkg.origin) {
                        .luarocks => "rocks",
                        .moonstone_registry => "moonstone",
                        .link => "link",
                        .path => "path",
                        else => "store",
                    }),
                    .registry = try lockRegistryForPackage(allocator, &pkg, &existing_lock),
                    .source = if (store_source.len > 0) try allocator.dupe(u8, store_source) else switch (pkg.origin) {
                        .moonstone_registry => if (pkg.source.len > 0) try allocator.dupe(u8, pkg.source) else if (pkg.registry_url) |url| try allocator.dupe(u8, url) else &.{},
                        .luarocks => |r| try allocator.dupe(u8, r.url),
                        .link => |p| try allocator.dupe(u8, p),
                        .path => |p| try allocator.dupe(u8, p),
                        .artifact_hash => &.{},
                    },
                    .source_kind = if (store_source_kind.len > 0) try allocator.dupe(u8, store_source_kind) else &.{},
                    .source_payload = if (store_source_payload.len > 0) try allocator.dupe(u8, store_source_payload) else &.{},
                    .source_url = if (store_source_url.len > 0) try allocator.dupe(u8, store_source_url) else &.{},
                    .rockspec = if (store_rockspec.len > 0) try allocator.dupe(u8, store_rockspec) else if (pkg.rockspec.len > 0) try allocator.dupe(u8, pkg.rockspec) else &.{},
                    .rockspec_hash = if (store_rockspec_hash.len > 0) try allocator.dupe(u8, store_rockspec_hash) else if (pkg.rockspec_hash.len > 0) try allocator.dupe(u8, pkg.rockspec_hash) else &.{},
                    .rockspec_payload = if (store_rockspec_payload.len > 0) try allocator.dupe(u8, store_rockspec_payload) else &.{},
                    .replay_mode = blk: {
                        const sk = if (store_source_kind.len > 0) store_source_kind else "";
                        if (std.mem.eql(u8, sk, "zig_cc") or std.mem.eql(u8, sk, "cmake") or std.mem.eql(u8, sk, "native_cmodule")) {
                            break :blk moonstone.domain.replay_contract.ReplayMode.declared_host;
                        }
                        if (moonstone.resolution.locked_realizer.assessMaterializerCapability(sk) == .source_replay_supported) {
                            break :blk moonstone.domain.replay_contract.ReplayMode.portable_source;
                        }
                        break :blk moonstone.domain.replay_contract.ReplayMode.artifact_only;
                    },
                    .roles = try entry_roles.toOwnedSlice(allocator),
                });
            }
            if (!std.mem.eql(u8, pkg.name, rt_res.name)) {
                if (package_roles.get(pkg.name)) |glist| {
                    for (glist.items) |g| {
                        const role = moonstone.domain.manifest.parseDependencyRole(g) catch return error.InvalidDependencyRole;
                        try projected_artifacts.append(allocator, try projectedArtifactFromPkg(allocator, &mt, &pkg, m_res.path, m_res.artifact_hash, role));
                    }
                } else {
                    try projected_artifacts.append(allocator, try projectedArtifactFromPkg(allocator, &mt, &pkg, m_res.path, m_res.artifact_hash, .runtime));
                }
            }
        }
        // Tool runtime scopes and .moonstone/env are host-process concepts.
        // Foreign targets realize/store closures only in this first slice.
        if (target_is_host) {
            try ensureIsolatedRuntimes(
                allocator,
                io,
                stdout,
                ctx,
                &solution,
                &coordinator,
                idx,
                registries,
                &mat,
                active_lua_abi,
                self.offline,
                &report,
                emitter,
                backend,
                task_reporter,
                lock_target,
                on_resolve_cb,
                on_resolve_ctx,
            );
        }

        // A native package a foreign scope reaches that is realized only for
        // another Lua ABI (the project's own, or a lock written before tool
        // scopes had their own realizations) gets a second realization on the
        // tool's interpreter, linked into that tool's scope only.
        var lock_gains_scoped_realizations = false;
        {
            // Download results were released by the loop above; the
            // projections carry their paths.
            const materialized = MaterializedLookup{ .solution = &solution, .projected = projected_artifacts.items };
            for (foreign_plan.owners.items, 0..) |owner, owner_index| {
                for (foreign_plan.needs.keys(), foreign_plan.needs.values()) |needed_name, owner_indexes| {
                    if (std.mem.indexOfScalar(usize, owner_indexes.items, owner_index) == null) continue;
                    if (scoped.findCompatible(needed_name, owner.abi)) |realization| {
                        try realization.addOwner(allocator, owner.name);
                        continue;
                    }
                    const pkg = solutionPackage(&solution, needed_name) orelse continue;
                    if (std.mem.eql(u8, pkg.artifact_hash, "link") or std.mem.eql(u8, pkg.artifact_hash, "path")) continue;
                    const location = materialized.find(pkg.name) orelse continue;
                    const stored = try storedCompatAt(allocator, io, location.path) orelse continue;
                    defer stored.deinit(allocator);
                    if (!stored.native) continue;
                    const realized_abi = if (stored.lua_abi.len > 0) stored.lua_abi else pkg.lua_abi orelse active_lua_abi;
                    if (moonstone.resolution.options.runtimeAbiMatches(owner.abi, realized_abi)) continue;

                    if (self.locked) {
                        moonstone.diagnostics.error_context.setFmt(
                            allocator,
                            "moonstone.lock realizes the native package {s}@{s} only for Lua {s}, but tool {s} runs on Lua {s}. Run `moon sync` to add the tool's own realization.",
                            .{ pkg.name, pkg.version, realized_abi, owner.name, owner.abi },
                        );
                        return error.LockfileOutOfSync;
                    }
                    const is_rocks = stored.rocks or switch (pkg.origin) {
                        .luarocks => true,
                        else => false,
                    };
                    if (!is_rocks) {
                        moonstone.diagnostics.error_context.setFmt(
                            allocator,
                            "{s}@{s} is a native dependency of tool {s}, which runs on Lua {s}, but it is realized only for Lua {s}. Moonstone realizes LuaRocks packages for a tool's own Lua ABI; publish an artifact of {s} for Lua {s}.",
                            .{ pkg.name, pkg.version, owner.name, owner.abi, realized_abi, pkg.name, owner.abi },
                        );
                        return error.ScopeDependencyAbiMismatch;
                    }
                    const scope_runtime = try scopeRuntimeFor(allocator, io, env, &solution, materialized, owner.runtime_spec, owner.abi) orelse {
                        moonstone.diagnostics.error_context.setFmt(allocator, "Tool {s} runs on {s}, which was not resolved with it; its native dependency {s} cannot be built for its Lua ABI {s}.", .{ owner.name, owner.runtime_spec, pkg.name, owner.abi });
                        return error.IsolatedRuntimeResolutionFailed;
                    };
                    defer scope_runtime.deinit(allocator);
                    if (!self.json) backend.phase("Building {s}@{s} for {s} on Lua {s}...", .{ pkg.name, pkg.version, owner.name, owner.abi });

                    const candidate = realizeRockForScope(allocator, io, env, pkg, &scope_runtime, provider_impl.options) catch |err| {
                        if (ctx.error_detail == null) {
                            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Failed to materialize {s} for {s} (Lua {s}): {s}", .{ pkg.name, owner.name, owner.abi, @errorName(err) }) } };
                        }
                        return err;
                    };
                    const realization = scoped.add(allocator, pkg.name, candidate.artifact_hash, owner.abi, false) catch |err| {
                        candidate.deinit(allocator);
                        return err;
                    };
                    realization.candidate = candidate;
                    realization.new_in_lock = true;
                    try realization.addOwner(allocator, owner.name);
                    report.materializations += 1;
                    if (replay_lock) lock_gains_scoped_realizations = true;
                }
            }
        }
        for (projected_artifacts.items) |*artifact| {
            const realization = scoped.primaryFor(artifact.name, artifact.artifact_hash) orelse continue;
            artifact.scoped = true;
            if (artifact.lua_abi) |abi| allocator.free(abi);
            artifact.lua_abi = try allocator.dupe(u8, realization.abi);
        }
        for (scoped.items.items) |*realization| {
            if (realization.primary) continue;
            if (realization.candidate) |*candidate| {
                var artifact = try projectedArtifactFromPkg(allocator, &mt, candidate, candidate.local_path, candidate.artifact_hash, .tool);
                if (artifact.lua_abi) |abi| allocator.free(abi);
                artifact.lua_abi = try allocator.dupe(u8, realization.abi);
                artifact.scoped = true;
                try projected_artifacts.append(allocator, artifact);
            }
        }

        report.materialize_ms = elapsedMs(io, materialize_started_ns);
        profiler.spanCount("sync.materialize", profile_span, "packages", solution.count());
        if (emitter) |e| {
            try e.emit(io, .STATUS, name, "materialization.complete", .{
                .store_hits = report.store_hits,
                .downloads = report.downloads,
                .materializations = report.materializations,
                .path_link_projections = report.path_link_projections,
                .elapsed_ms = report.materialize_ms,
            });
        }

        if (!replay_lock) {
            for (next_lock.packages.items[new_realization_start..]) |*entry| {
                const realization = scoped.primaryFor(entry.name, entry.artifact_hash) orelse continue;
                if (entry.scopes.len == 0) entry.scopes = try realization.lockScopes(allocator);
                allocator.free(entry.lua_abi);
                entry.lua_abi = try allocator.dupe(u8, realization.abi);
            }
            for (scoped.items.items) |*realization| {
                if (realization.primary or !realization.new_in_lock) continue;
                if (realization.candidate) |*candidate| {
                    try next_lock.packages.append(allocator, try scopedLockEntry(allocator, io, candidate, candidate.local_path orelse continue, candidate.artifact_hash, realization, active_lua_abi, lock_target, &existing_lock));
                }
            }
            for (next_lock.packages.items[new_realization_start..]) |*entry| {
                entry.realization_hash = try moonstone.domain.lockfile.computeRealizationHash(allocator, entry.*);
            }
            var profile_refs = std.ArrayList(moonstone.domain.resolution_profile.ProfilePackageRef).empty;
            errdefer {
                for (profile_refs.items) |reference| reference.deinit(allocator);
                profile_refs.deinit(allocator);
            }
            for (next_lock.packages.items[new_realization_start..]) |entry| {
                try profile_refs.append(allocator, .{
                    .package_name = try allocator.dupe(u8, entry.name),
                    .package_version = try allocator.dupe(u8, entry.version),
                    .realization_hash = try allocator.dupe(u8, entry.realization_hash),
                });
            }
            const profile_id = try moonstone.domain.resolution_profile.generateProfileId(allocator, lock_target, rt_res.name, active_lua_abi);
            try next_lock.upsertProfile(.{
                .id = profile_id,
                .target = try allocator.dupe(u8, lock_target),
                .runtime = try allocator.dupe(u8, rt_res.name),
                .lua_abi = try allocator.dupe(u8, active_lua_abi),
                .requirements_hash = try allocator.dupe(u8, requirements),
                .packages = try profile_refs.toOwnedSlice(allocator),
                .edges = &.{},
            });
            next_lock.deduplicateRealizations();
            try next_lock.validateProfiles();
            next_lock.pruneUnreferencedRealizations();
        } else if (lock_gains_scoped_realizations) {
            // A replayed lock that predates the tool-scoped realizations it
            // needs: record them in the replayed profile, leaving the rest as is.
            const profile = selected_profile orelse return error.LockfileOutOfSync;
            const first_new = next_lock.packages.items.len;
            for (scoped.items.items) |*realization| {
                if (realization.primary or !realization.new_in_lock) continue;
                if (realization.candidate) |*candidate| {
                    try next_lock.packages.append(allocator, try scopedLockEntry(allocator, io, candidate, candidate.local_path orelse continue, candidate.artifact_hash, realization, active_lua_abi, lock_target, &existing_lock));
                }
            }
            for (next_lock.packages.items[first_new..]) |*entry| {
                entry.realization_hash = try moonstone.domain.lockfile.computeRealizationHash(allocator, entry.*);
            }
            {
                var updated = try profile.clone(allocator);
                var refs = std.ArrayList(moonstone.domain.resolution_profile.ProfilePackageRef).empty;
                refs.appendSlice(allocator, updated.packages) catch |err| {
                    updated.deinit(allocator);
                    return err;
                };
                if (updated.packages.len > 0) allocator.free(updated.packages);
                updated.packages = &.{};
                errdefer {
                    for (refs.items) |reference| reference.deinit(allocator);
                    refs.deinit(allocator);
                    updated.deinit(allocator);
                }
                for (next_lock.packages.items[first_new..]) |entry| {
                    try refs.append(allocator, try (moonstone.domain.resolution_profile.ProfilePackageRef{
                        .package_name = entry.name,
                        .package_version = entry.version,
                        .realization_hash = entry.realization_hash,
                    }).clone(allocator));
                }
                updated.packages = try refs.toOwnedSlice(allocator);
                try next_lock.upsertProfile(updated);
            }
            next_lock.deduplicateRealizations();
            try next_lock.validateProfiles();
            next_lock.pruneUnreferencedRealizations();
        }

        const rendered = if (!replay_lock or lock_gains_scoped_realizations)
            try moonstone.domain.lockfile.render(allocator, &next_lock, lock_snapshot)
        else
            null;
        defer if (rendered) |bytes| allocator.free(bytes);
        const replacement = if (rendered != null and lock_snapshot != null and std.mem.eql(u8, rendered.?, lock_snapshot.?)) null else rendered;
        errdefer {
            const prior = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prior);
            _ = publication.recover(root, io, allocator) catch {
                ctx.error_detail = .{ .message = .{ .msg = "Sync recovery is pending. Run 'moon sync' again before using this project." } };
            };
        }
        const old_revision = if (emitter != null and lock_snapshot != null) try moonstone.domain.lock_protocol.storageRevision(allocator, lock_snapshot.?) else null;
        defer if (old_revision) |value| allocator.free(value);
        const new_revision = if (emitter != null and replacement != null) try moonstone.domain.lock_protocol.storageRevision(allocator, replacement.?) else null;
        defer if (new_revision) |value| allocator.free(value);

        ctx.sync_stage = "staging";
        try ctx.checkCancellation();
        try publication.prepare(root, io, replacement);
        if (target_is_host) {
            const link_started_ns = nowNs(io);
            profile_span = profiler.now();
            if (emitter) |e| {
                try e.emit(io, .STATUS, name, "env.link.begin", .{ .artifacts = projected_artifacts.items.len, .links = live_links.items.len });
            } else {
                backend.phase("Linking project environment...", .{});
            }
            try moonstone.project.linker.link_project_env_at(allocator, io, std.Io.Dir.cwd(), idx, projected_artifacts.items, live_links.items, publication.staged, env, rt_res.name, .{
                .name = mt.package.name,
                .version = mt.package.version,
                .kind = mt.package.kind.as_string(),
                .description = mt.package.description,
            });
            const projected = findLockedRuntimeProfile(&next_lock, lock_target, rt_res.name, mt.runtimeName(), active_lua_abi) orelse return error.LockfileOutOfSync;
            const revision = try projectionRevision(allocator, projected, &mt);
            try root.writeFile(io, .{ .sub_path = publication.staged ++ "/profile.revision", .data = &revision });
            if (try countEnvIssues(allocator, io, publication.staged, ctx) != 0) {
                ctx.error_detail = .{ .message = .{ .msg = "The staged environment has missing files or broken links. The previous environment was preserved. Run 'moon doctor' to inspect the store." } };
                return error.InvalidStagedEnvironment;
            }
            report.linked = projected_artifacts.items.len + live_links.items.len;
            report.env_refreshed = true;
            report.link_ms = elapsedMs(io, link_started_ns);
            profiler.spanCount("sync.env.link", profile_span, "artifacts", projected_artifacts.items.len + live_links.items.len);
        }
        publication.verifyInputs(root, io, allocator, mt_content, lock_snapshot) catch |err| {
            if (err == error.ProjectChangedDuringSync) ctx.error_detail = .{ .message = .{ .msg = "The manifest or lockfile changed during sync. No staged changes were published. Review the changes and retry." } };
            return err;
        };
        ctx.sync_stage = "publication";
        var cleanup_pending = false;
        try ctx.checkCancellation();
        {
            const prior = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prior);
            try publication.publish(root, io, target_is_host, replacement);
            ctx.recordPublication();
            // A failed cleanup is safe to retry on the next sync. The final
            // rename has committed and must never be reported as a rollback.
            _ = publication.recover(root, io, allocator) catch {
                cleanup_pending = true;
            };
        }
        if (target_is_host) moonstone.project.linker.refreshLspConfig(allocator, io, root, active_lua_abi);
        report.total_ms = elapsedMs(io, started_ns);
        if (emitter) |e| {
            try finishSync(ctx, e, "sync.complete", .{
                .summary = report,
                .target = lock_target,
                .runtime = rt_res.name,
                .lua_abi = active_lua_abi,
                .projected = target_is_host,
                .previous_revision = old_revision,
                .storage_revision = new_revision orelse old_revision,
                .cleanup_pending = cleanup_pending,
            });
        } else if (target_is_host) {
            backend.phaseDone("Project environment synchronized.", .{});
        } else {
            backend.phaseDone("Target profile synchronized; host environment was not projected.", .{});
        }
    }

    fn finishSync(ctx: *router.Context, emitter: *ndjson.Emitter, value: []const u8, data: anytype) !void {
        if (!std.mem.eql(u8, emitter.command, name)) {
            try emitter.emit(ctx.io, .STATUS, ctx.working_directory orelse name, value, data);
        } else try emitter.terminate(ctx.io, name, value, data);
    }

    fn runCheck(self: SyncCommand, ctx: *router.Context, mt: *moonstone.domain.manifest.MoonstoneToml, idx: *moonstone.store.driver.StoreDriver) !void {
        const allocator = ctx.allocator;
        const io = ctx.io;
        const stdout = ctx.stdout;

        const emitter = if (self.json) ctx.events(name) else null;

        if (emitter) |e| {
            try e.emit(io, .START, name, "check.begin", .{});
        } else {
            try stdout.print("Checking Moonstone project...\n", .{});
        }

        var issues: usize = 0;

        var lf = blk: {
            const lock_content = std.Io.Dir.cwd().readFileAlloc(io, "moonstone.lock", allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
                if (err == error.FileNotFound) {
                    issues += 1;
                    try reportCheck(emitter, io, stdout, "lockfile", false, "moonstone.lock is missing; run 'moon sync'.");
                    break :blk moonstone.domain.lockfile.LockFile.init(allocator);
                }
                return err;
            };
            defer allocator.free(lock_content);
            break :blk moonstone.domain.lockfile.LockFile.parse(allocator, lock_content) catch |err| {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, "moonstone.lock is invalid: {s}", .{@errorName(err)});
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, "lockfile", false, msg);
                break :blk moonstone.domain.lockfile.LockFile.init(allocator);
            };
        };
        defer lf.deinit();

        // Each host needs only its own projection and store artifacts. Foreign
        // profiles can also be checked explicitly without a local environment.
        const target = self.target_arg orelse moonstone.platform.target.hostTargetLiteral();
        moonstone.platform.target.validate(target) catch return error.UnsupportedTarget;
        var entries = std.ArrayList(*const moonstone.domain.lockfile.LockEntry).empty;
        defer entries.deinit(allocator);
        var active_profile: ?*const moonstone.domain.resolution_profile.ResolutionProfile = null;
        if (lf.version == 3 and issues == 0) {
            const runtime = moonstone.domain.package_spec.canonicalOfficialRuntime(mt.runtimeName());
            if (findLockedRuntimeProfile(&lf, target, runtime, mt.runtimeName(), mt.runtimeAbi())) |profile| {
                active_profile = profile;
                const requirements = try requirementsHash(allocator, mt.dependencies.items);
                defer allocator.free(requirements);
                if (!profileRequirementsMatch(profile, requirements)) {
                    issues += 1;
                    try reportCheck(emitter, io, stdout, "lockfile", false, "The selected lock profile has different direct requirements. Run 'moon sync'.");
                }
                for (profile.packages) |reference| {
                    const entry = lf.findRealization(reference.realization_hash) orelse return error.LockfileOutOfSync;
                    try entries.append(allocator, entry);
                }
            } else {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, "moonstone.lock has no profile for {s}, {s}, Lua ABI {s}; run 'moon sync --target {s}'.", .{ target, runtime, mt.runtimeAbi(), target });
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, "lockfile", false, msg);
            }
        } else if (lf.version == 2) {
            for (lf.packages.items) |*entry| try entries.append(allocator, entry);
        }

        try rejectLegacySources(entries.items);
        issues += try self.checkDependencies(allocator, io, emitter, stdout, "dependencies", mt.dependencies.items, entries.items, idx);

        if (entries.items.len > 0) {
            var missing_artifacts: usize = 0;
            for (entries.items) |pkg| {
                if (pkg.artifact_hash.len == 0) continue;
                if (std.mem.eql(u8, pkg.artifact_hash, "link") or std.mem.eql(u8, pkg.artifact_hash, "path")) continue;
                if (!(idx.has_artifact(pkg.artifact_hash) catch false)) missing_artifacts += 1;
            }
            if (missing_artifacts > 0) {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, "{d} lockfile artifact(s) are missing from the store; run 'moon sync'.", .{missing_artifacts});
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, "lockfile_artifacts", false, msg);
            } else {
                try reportCheck(emitter, io, stdout, "lockfile_artifacts", true, "ok");
            }
        }

        if (moonstone.platform.target.isHost(target)) {
            const env_issues = try countEnvIssues(allocator, io, ".moonstone/env", null);
            if (env_issues > 0) {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, ".moonstone/env has {d} issue(s); run 'moon sync'.", .{env_issues});
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, "env", false, msg);
            } else if (active_profile == null or !try projectionMatches(allocator, io, active_profile.?, mt)) {
                issues += 1;
                try reportCheck(emitter, io, stdout, "env", false, ".moonstone/env does not match the active lock profile; run 'moon sync'.");
            } else {
                try reportCheck(emitter, io, stdout, "env", true, "ok");
            }
        }

        if (issues > 0) {
            if (emitter) |e| {
                try e.fail(io, name, "error.LockfileOutOfSync", .{ .issues = issues });
                return @import("command.zig").CommonError.AlreadyReported;
            }
            return error.LockfileOutOfSync;
        }

        if (emitter) |e| {
            try finishSync(ctx, e, "ok", .{ .issues = issues });
        } else {
            try stdout.print("Project is up to date.\n", .{});
        }
    }

    fn checkDependencies(
        self: SyncCommand,
        allocator: std.mem.Allocator,
        io: std.Io,
        emitter: ?*ndjson.Emitter,
        stdout: *std.Io.Writer,
        about: []const u8,
        deps: []const moonstone.domain.manifest.StoreDependency,
        entries: []const *const moonstone.domain.lockfile.LockEntry,
        idx: *moonstone.store.driver.StoreDriver,
    ) !usize {
        _ = self;
        var issues: usize = 0;
        for (deps) |dep| {
            const dep_name = dep.name;

            // `moon add path:../lib` records only the constraint; infer the
            // local resolver from its scheme so the check never compares a
            // locked version against "path:..." as if it were a semver range.
            const inferred_resolver: ?[]const u8 = if (dep.resolver) |r| r else if (std.mem.startsWith(u8, dep.constraint, "path:"))
                "path"
            else if (std.mem.startsWith(u8, dep.constraint, "link:"))
                "link"
            else if (std.mem.startsWith(u8, dep.constraint, "artifact:"))
                "artifact"
            else
                null;
            if (inferred_resolver) |resolver_name| {
                const resolver = moonstone.resolution.ResolverKind.fromString(resolver_name) catch null;
                if (resolver) |res| {
                    switch (res) {
                        .path => {
                            const path_target = if (std.mem.startsWith(u8, dep.constraint, "path:")) dep.constraint["path:".len..] else dep.constraint;
                            std.Io.Dir.cwd().access(io, path_target, .{}) catch {
                                issues += 1;
                                const msg = try std.fmt.allocPrint(allocator, "path dependency {s} target does not exist: {s}", .{ dep_name, path_target });
                                defer allocator.free(msg);
                                try reportCheck(emitter, io, stdout, about, false, msg);
                            };
                            continue;
                        },
                        .link => {
                            const link_store = moonstone.store.links.LinkStore.init(idx);
                            if (try link_store.get(dep.constraint)) |link_entry| {
                                var mut_entry = link_entry;
                                mut_entry.deinit(allocator);
                            } else {
                                issues += 1;
                                const msg = try std.fmt.allocPrint(allocator, "link dependency {s} is not registered; run 'moon link' from the {s} project directory, then retry 'moon add link:{s}'.", .{ dep_name, dep.constraint, dep.constraint });
                                defer allocator.free(msg);
                                try reportCheck(emitter, io, stdout, about, false, msg);
                            }
                            continue;
                        },
                        .artifact => {
                            if (!(idx.has_artifact(dep.constraint) catch false)) {
                                issues += 1;
                                const msg = try std.fmt.allocPrint(allocator, "artifact dependency {s} is missing from the store: {s}", .{ dep_name, dep.constraint });
                                defer allocator.free(msg);
                                try reportCheck(emitter, io, stdout, about, false, msg);
                            }
                            continue;
                        },
                        else => {},
                    }
                }
            }

            const lock_entry = findReplayEntry(entries, normalizedLockDependencyName(dep_name)) orelse {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, "moonstone.lock is missing dependency {s}; run 'moon sync'.", .{dep_name});
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, about, false, msg);
                continue;
            };

            const constraint = normalizedLockConstraint(if (dep.constraint.len > 0) dep.constraint else "*");
            if (!moonstone.domain.semver.matches(lock_entry.version, constraint)) {
                issues += 1;
                const msg = try std.fmt.allocPrint(allocator, "locked dependency {s}@{s} does not satisfy {s}; run 'moon sync'.", .{ dep_name, lock_entry.version, constraint });
                defer allocator.free(msg);
                try reportCheck(emitter, io, stdout, about, false, msg);
            }
        }
        if (issues == 0) try reportCheck(emitter, io, stdout, about, true, "ok");
        return issues;
    }
};

fn packageNamesMatch(index_name: []const u8, requested_name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(index_name, requested_name)) return true;

    const canonical_req = if (std.mem.eql(u8, requested_name, "lua")) @as([]const u8, "moonstone/lua") else if (std.mem.eql(u8, requested_name, "luajit")) @as([]const u8, "moonstone/luajit") else if (std.mem.eql(u8, requested_name, "love")) @as([]const u8, "moonstone/love") else requested_name;

    const canonical_idx = if (std.mem.eql(u8, index_name, "lua")) @as([]const u8, "moonstone/lua") else if (std.mem.eql(u8, index_name, "luajit")) @as([]const u8, "moonstone/luajit") else if (std.mem.eql(u8, index_name, "love")) @as([]const u8, "moonstone/love") else index_name;

    return std.ascii.eqlIgnoreCase(canonical_idx, canonical_req);
}

fn lockedDependenciesMatch(
    deps: []const moonstone.domain.manifest.StoreDependency,
    lf: *moonstone.domain.lockfile.LockFile,
) bool {
    if (deps.len == 0) for (lf.packages.items) |entry| {
        if (entry.kind != .runtime) return false;
    };

    for (deps) |dep| {
        const dep_name = normalizedLockDependencyName(dep.name);

        if (dep.resolver) |r| {
            if (std.mem.eql(u8, r, "link") or std.mem.eql(u8, r, "path") or std.mem.eql(u8, r, "artifact")) continue;
        }

        var satisfies_constraint = false;
        for (lf.packages.items) |*entry| {
            if (!packageNamesMatch(entry.name, dep_name)) continue;
            const constraint = normalizedLockConstraint(if (dep.constraint.len > 0) dep.constraint else "*");
            if (moonstone.domain.semver.matches(entry.version, constraint)) {
                satisfies_constraint = true;
                break;
            }
        }
        if (!satisfies_constraint) return false;
    }
    return true;
}

fn lockPathSourcesNeedMigration(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    lf: *const moonstone.domain.lockfile.LockFile,
) !bool {
    for (lf.packages.items) |entry| {
        if (!std.mem.eql(u8, entry.resolver, "path") and !std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (entry.source.len == 0) continue;
        if (try moonstone.resolution.sources.path.lockSourceNeedsMigration(allocator, project_root, entry.source)) return true;
    }
    return false;
}

fn migratePathLockSources(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    lf: *moonstone.domain.lockfile.LockFile,
) !void {
    for (lf.packages.items) |*entry| {
        if (!std.mem.eql(u8, entry.resolver, "path") and !std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (!std.fs.path.isAbsolute(entry.source)) continue;
        const portable = try moonstone.resolution.sources.path.lockSource(allocator, project_root, entry.source);
        if (std.fs.path.isAbsolute(portable)) {
            allocator.free(portable);
            continue;
        }
        // `source` participates in the realization identity.  A migration
        // from an absolute locator to a project-relative one must therefore
        // move every profile reference to the newly computed identity; leaving
        // the old hash behind makes the lock impossible to parse on its next
        // read (RealizationHashMismatch).
        const previous_hash = entry.realization_hash;
        allocator.free(entry.source);
        entry.source = portable;
        entry.realization_hash = try moonstone.domain.lockfile.computeRealizationHash(allocator, entry.*);
        for (lf.profiles.items) |*profile| {
            for (profile.packages) |*reference| {
                if (!std.mem.eql(u8, reference.realization_hash, previous_hash)) continue;
                allocator.free(reference.realization_hash);
                reference.realization_hash = try allocator.dupe(u8, entry.realization_hash);
            }
        }
        allocator.free(previous_hash);
    }
}

test "path lock migration rehashes retained profile references" {
    const allocator = std.testing.allocator;
    var lock = moonstone.domain.lockfile.LockFile.init(allocator);
    defer lock.deinit();

    var entry = moonstone.domain.lockfile.LockEntry{
        .name = try allocator.dupe(u8, "local-lib"),
        .version = try allocator.dupe(u8, "1.0.0"),
        .kind = .lib,
        .artifact_hash = try allocator.dupe(u8, "path"),
        .runtime = try allocator.dupe(u8, "lua@5.4"),
        .lua_abi = try allocator.dupe(u8, "5.4"),
        .target = try allocator.dupe(u8, "x86_64-macos"),
        .constellation = try allocator.dupe(u8, "default"),
        .resolver = try allocator.dupe(u8, "path"),
        .source = try allocator.dupe(u8, "/tmp/portable-lock/app/../local-lib"),
    };
    entry.realization_hash = try moonstone.domain.lockfile.computeRealizationHash(allocator, entry);
    const old_hash = try allocator.dupe(u8, entry.realization_hash);
    try lock.packages.append(allocator, entry);

    inline for ([_][]const u8{ "active", "retained" }) |id| {
        try lock.profiles.append(allocator, .{
            .id = try allocator.dupe(u8, id),
            .target = try allocator.dupe(u8, if (std.mem.eql(u8, id, "active")) "x86_64-macos" else "x86_64-linux-gnu"),
            .runtime = try allocator.dupe(u8, "lua@5.4"),
            .lua_abi = try allocator.dupe(u8, "5.4"),
            .packages = try allocator.dupe(moonstone.domain.resolution_profile.ProfilePackageRef, &.{.{
                .package_name = try allocator.dupe(u8, "local-lib"),
                .package_version = try allocator.dupe(u8, "1.0.0"),
                .realization_hash = try allocator.dupe(u8, old_hash),
            }}),
        });
    }
    defer allocator.free(old_hash);

    try migratePathLockSources(allocator, "/tmp/portable-lock/app", &lock);
    try lock.validateProfiles();
    const migrated = lock.packages.items[0].realization_hash;
    try std.testing.expect(!std.mem.eql(u8, old_hash, migrated));
    try std.testing.expectEqualStrings("../local-lib", lock.packages.items[0].source);
    for (lock.profiles.items) |profile| {
        try std.testing.expectEqualStrings(migrated, profile.packages[0].realization_hash);
    }

    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    try lock.serialize(allocator, &writer.writer);
    var replay = try moonstone.domain.lockfile.LockFile.parse(allocator, writer.written());
    defer replay.deinit();
    try replay.validateProfiles();
}

/// The profile's own realization of `name`; a tool-scoped realization only
/// when the package has no other (see `LockEntry.scopes`).
fn findReplayEntry(entries: []const *const moonstone.domain.lockfile.LockEntry, name: []const u8) ?*const moonstone.domain.lockfile.LockEntry {
    var scoped: ?*const moonstone.domain.lockfile.LockEntry = null;
    for (entries) |entry| {
        if (!packageNamesMatch(entry.name, name)) continue;
        if (entry.scopes.len == 0) return entry;
        if (scoped == null) scoped = entry;
    }
    return scoped;
}

fn lockedRuntimeEntry(
    lockfile: *const moonstone.domain.lockfile.LockFile,
    profile: *const moonstone.domain.resolution_profile.ResolutionProfile,
) ?*const moonstone.domain.lockfile.LockEntry {
    for (profile.packages) |reference| {
        const realization = lockfile.findRealization(reference.realization_hash) orelse continue;
        if (realization.kind != .runtime) continue;
        if (packageNamesMatch(realization.name, profile.runtime)) return realization;
    }
    return null;
}

fn findLockedRuntimeProfile(
    lockfile: *const moonstone.domain.lockfile.LockFile,
    target: []const u8,
    canonical_runtime_name: []const u8,
    declared_runtime_name: []const u8,
    lua_abi: []const u8,
) ?*const moonstone.domain.resolution_profile.ResolutionProfile {
    for (lockfile.profiles.items) |*profile| {
        if (profile.target.len > 0 and target.len > 0 and !std.mem.eql(u8, profile.target, target)) continue;
        if (profile.lua_abi) |profile_abi| {
            if (lua_abi.len > 0 and !std.mem.eql(u8, profile_abi, lua_abi)) continue;
        } else if (lua_abi.len > 0) continue;
        if (packageNamesMatch(profile.runtime, canonical_runtime_name) or packageNamesMatch(profile.runtime, declared_runtime_name)) {
            return profile;
        }
    }
    return lockfile.findExactProfile(target, canonical_runtime_name, lua_abi) orelse
        if (!std.mem.eql(u8, canonical_runtime_name, declared_runtime_name))
            lockfile.findExactProfile(target, declared_runtime_name, lua_abi)
        else
            null;
}

fn lockedRuntimeFromStore(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: *moonstone.store.driver.StoreDriver,
    entry: *const moonstone.domain.lockfile.LockEntry,
) !?moonstone.resolution.candidate.Candidate {
    if (!moonstone.resolution.locked_realizer.requiresExactArtifactHash(entry)) return null;

    var stored = try index.get_candidate_by_hash(entry.artifact_hash) orelse return null;
    defer stored.deinit(allocator);

    if (stored.kind != .runtime or !std.mem.eql(u8, stored.version, entry.version)) return null;
    std.Io.Dir.cwd().access(io, stored.path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            index.delete_artifact(entry.artifact_hash) catch {};
            return null;
        }
        return err;
    };

    return .{
        .name = try allocator.dupe(u8, entry.name),
        .version = try allocator.dupe(u8, entry.version),
        .kind = .runtime,
        .origin = .{ .artifact_hash = try allocator.dupe(u8, entry.artifact_hash) },
        .location = .local_store,
        .artifact_hash = try allocator.dupe(u8, entry.artifact_hash),
        .runtime = if (stored.runtime) |runtime| try allocator.dupe(u8, runtime) else null,
        .lua_api = if (stored.lua_api) |api| try allocator.dupe(u8, api) else null,
        .lua_abi = if (stored.lua_abi) |abi| try allocator.dupe(u8, abi) else try allocator.dupe(u8, entry.lua_abi),
        .runtime_artifact_hash = if (stored.runtime_artifact_hash) |hash| try allocator.dupe(u8, hash) else "",
        .local_path = try allocator.dupe(u8, stored.path),
    };
}

fn lockedEntriesDependenciesMatch(
    deps: []const moonstone.domain.manifest.StoreDependency,
    entries: []const *const moonstone.domain.lockfile.LockEntry,
) bool {
    if (deps.len == 0) for (entries) |entry| {
        if (entry.kind != .runtime) return false;
    };
    for (deps) |dep| {
        if (dep.resolver) |resolver| {
            if (std.mem.eql(u8, resolver, "path")) {
                // A named path is a required realization even though its
                // constraint is a locator, not a semver range.
                if (dep.name.len > 0 and findReplayEntry(entries, dep.name) == null) return false;
                continue;
            }
            if (std.mem.eql(u8, resolver, "link") or std.mem.eql(u8, resolver, "artifact")) continue;
        }
        const entry = findReplayEntry(entries, normalizedLockDependencyName(dep.name)) orelse return false;
        const constraint = normalizedLockConstraint(if (dep.constraint.len > 0) dep.constraint else "*");
        if (!moonstone.domain.semver.matches(entry.version, constraint)) return false;
    }
    return true;
}

fn normalizedLockDependencyName(raw: []const u8) []const u8 {
    if (std.mem.startsWith(u8, raw, "rocks:")) return raw["rocks:".len..];
    return raw;
}

fn isResolvableRuntimeSpec(runtime_spec: []const u8) bool {
    if (runtime_spec.len == 0) return false;
    if (std.mem.eql(u8, runtime_spec, "lua@unknown")) return false;
    if (std.mem.startsWith(u8, runtime_spec, "table:")) return false;
    if (std.mem.indexOfScalar(u8, runtime_spec, '@')) |at| {
        return at > 0 and at + 1 < runtime_spec.len;
    }
    return true;
}

fn lockedRuntimeMatches(
    lf: *const moonstone.domain.lockfile.LockFile,
    runtime_name: []const u8,
    runtime_version: []const u8,
    active_lua_abi: []const u8,
) bool {
    for (lf.packages.items) |entry| {
        if (packageNamesMatch(entry.name, runtime_name)) {
            return std.mem.eql(u8, entry.version, runtime_version);
        }
    }

    for (lf.packages.items) |entry| {
        if (std.mem.eql(u8, entry.artifact_hash, "link") or std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (entry.runtime.len == 0) continue;
        if (!moonstone.resolution.options.runtimeAbiMatches(active_lua_abi, entry.runtime)) return false;
    }

    return true;
}

fn lockedEntriesRuntimeMatch(
    entries: []const *const moonstone.domain.lockfile.LockEntry,
    runtime_name: []const u8,
    runtime_version: []const u8,
    active_lua_abi: []const u8,
) bool {
    if (findReplayEntry(entries, runtime_name)) |entry| {
        return std.mem.eql(u8, entry.version, runtime_version);
    }
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.artifact_hash, "link") or std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (entry.runtime.len == 0) continue;
        if (!moonstone.resolution.options.runtimeAbiMatches(active_lua_abi, entry.runtime)) return false;
    }
    return true;
}

const LockReplayTargetState = enum {
    compatible,
    legacy_native,
    incompatible,
};

/// A lock records one concrete host realization. `native` was an older
/// context-sensitive spelling and cannot prove that the selected artifact is
/// valid for this host. Normal sync refreshes it; `--locked` refuses it.
fn lockReplayTargetState(lf: *const moonstone.domain.lockfile.LockFile, host_target: []const u8) LockReplayTargetState {
    for (lf.packages.items) |entry| {
        if (std.mem.eql(u8, entry.artifact_hash, "link") or std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (std.mem.eql(u8, entry.target, "native")) return .legacy_native;
        if (!std.mem.eql(u8, entry.target, host_target)) return .incompatible;
    }
    return .compatible;
}

fn lockReplayEntriesTargetState(entries: []const *const moonstone.domain.lockfile.LockEntry, target: []const u8) LockReplayTargetState {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.artifact_hash, "link") or std.mem.eql(u8, entry.artifact_hash, "path")) continue;
        if (std.mem.eql(u8, entry.target, "native")) return .legacy_native;
        if (!std.mem.eql(u8, entry.target, target)) return .incompatible;
    }
    return .compatible;
}

fn normalizedLockConstraint(raw: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, raw, ':') != null) {
        if (std.mem.lastIndexOfScalar(u8, raw, '@')) |at| {
            return raw[at + 1 ..];
        }
        return "*";
    }
    return raw;
}

fn reportCheck(emitter: ?*ndjson.Emitter, io: std.Io, stdout: *std.Io.Writer, about: []const u8, ok: bool, message: []const u8) !void {
    if (emitter) |e| {
        try e.emit(io, if (ok) .STATUS else .ERROR, about, if (ok) "ok" else "check.failed", .{ .message = message });
    } else {
        try stdout.print("[{s}] {s}: {s}\n", .{ if (ok) "OK" else "FAIL", about, message });
    }
}

fn compareLines(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// Older v3 profiles have no direct root inventory. Keep their existing
// replay rules until a solve replaces that specific profile.
fn profileRequirementsMatch(profile: *const moonstone.domain.resolution_profile.ResolutionProfile, requirements: []const u8) bool {
    const expected = profile.requirements_hash orelse return true;
    return std.mem.eql(u8, expected, requirements);
}

// Hash the declared strings before resolving local paths. Use an explicit
// wire shape so unrelated changes to StoreDependency cannot alter v1.
fn requirementsHash(allocator: std.mem.Allocator, deps: []const moonstone.domain.manifest.StoreDependency) ![]u8 {
    var lines = std.ArrayList([]const u8).empty;
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }
    try lines.ensureTotalCapacity(allocator, deps.len);
    for (deps) |dep| {
        lines.appendAssumeCapacity(try std.json.Stringify.valueAlloc(allocator, .{
            .name = dep.name,
            .constraint = dep.constraint,
            .resolver = dep.resolver,
            .registry = dep.registry,
            .role = @tagName(dep.role),
            .optional = dep.optional,
        }, .{}));
    }
    std.mem.sort([]const u8, lines.items, {}, compareLines);
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update("moonstone:requirements:v1\n");
    for (lines.items) |line| {
        hasher.update(line);
        hasher.update("\n");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.allocPrint(allocator, "b3:{s}", .{std.fmt.bytesToHex(digest, .lower)});
}

// A lock may contain multiple targets. Only the selected profile determines
// the host projection. Realization hashes include sources, versions and roles.
fn projectionRevision(allocator: std.mem.Allocator, profile: *const moonstone.domain.resolution_profile.ResolutionProfile, mt: *const moonstone.domain.manifest.MoonstoneToml) ![64]u8 {
    const hashes = try allocator.alloc([]const u8, profile.packages.len);
    defer allocator.free(hashes);
    for (profile.packages, hashes) |ref, *hash| hash.* = ref.realization_hash;
    std.mem.sort([]const u8, hashes, {}, compareLines);
    const requirements = try requirementsHash(allocator, mt.dependencies.items);
    defer allocator.free(requirements);
    const identity = try std.json.Stringify.valueAlloc(allocator, .{
        .name = mt.package.name,
        .version = mt.package.version,
        .kind = mt.package.kind.as_string(),
        .description = mt.package.description,
    }, .{});
    defer allocator.free(identity);
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update(profile.id);
    hasher.update("\n");
    hasher.update(mt.runtimeConstraint());
    hasher.update("\n");
    hasher.update(identity);
    hasher.update(requirements);
    for (hashes) |hash| {
        hasher.update("\n");
        hasher.update(hash);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn projectionMatches(allocator: std.mem.Allocator, io: std.Io, profile: *const moonstone.domain.resolution_profile.ResolutionProfile, mt: *const moonstone.domain.manifest.MoonstoneToml) !bool {
    const expected = try projectionRevision(allocator, profile, mt);
    var buf: [65]u8 = undefined;
    const actual = std.Io.Dir.cwd().readFile(io, ".moonstone/env/profile.revision", &buf) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return std.mem.eql(u8, actual, &expected);
}

fn checkEnvFile(dir: std.Io.Dir, io: std.Io, name: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        // Wine's handle-relative NtQueryAttributesFile is unreliable for
        // projected files. Open the actual target, including through symlinks,
        // and require a readable non-directory instead.
        const file = try dir.openFile(io, name, .{ .allow_directory = false });
        file.close(io);
    } else {
        try dir.access(io, name, .{});
    }
}

fn countEnvIssues(allocator: std.mem.Allocator, io: std.Io, path: []const u8, staging: ?*router.Context) !usize {
    var issues: usize = 0;
    var env_dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return 1;
        return err;
    };
    defer env_dir.close(io);

    const interpreter = if (builtin.os.tag == .windows) "bin\\lua.exe" else "bin/lua";
    for ([_][]const u8{ interpreter, "env.toml", "dependencies.toml" }) |required| {
        checkEnvFile(env_dir, io, required) catch |err| {
            if (staging) |ctx| {
                ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "Cannot open staged {s} ({s}). The previous environment was preserved. Run 'moon doctor' to inspect the store.", .{ required, @errorName(err) }) } };
                return error.InvalidStagedEnvironment;
            }
            issues += 1;
        };
    }
    const env_abs = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch try allocator.dupe(u8, path);
    defer allocator.free(env_abs);
    issues += try countBrokenSymlinks(allocator, io, env_dir, env_abs);
    return issues;
}

fn countBrokenSymlinks(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, abs_dir_path: []const u8) !usize {
    var broken: usize = 0;
    var iterable_dir = dir;
    var it = iterable_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            var child_dir = try iterable_dir.openDir(io, entry.name, .{ .iterate = true });
            defer child_dir.close(io);
            const child_abs = try std.fs.path.join(allocator, &.{ abs_dir_path, entry.name });
            defer allocator.free(child_abs);
            broken += try countBrokenSymlinks(allocator, io, child_dir, child_abs);
        } else if (entry.kind == .sym_link) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const len = iterable_dir.readLink(io, entry.name, &buf) catch {
                broken += 1;
                continue;
            };
            const target = buf[0..len];
            const target_path = if (std.fs.path.isAbsolute(target))
                try allocator.dupe(u8, target)
            else
                try std.fs.path.join(allocator, &.{ abs_dir_path, target });
            defer allocator.free(target_path);
            std.Io.Dir.cwd().access(io, target_path, .{}) catch {
                broken += 1;
            };
        }
    }
    return broken;
}
fn checkLinkedRuntimeAbiForReplay(
    allocator: std.mem.Allocator,
    io: std.Io,
    ctx: *router.Context,
    mt: *const moonstone.domain.manifest.MoonstoneToml,
    active_lua_abi: []const u8,
    pkg_name: []const u8,
    pkg_version: []const u8,
    source_path: []const u8,
) !void {
    if (source_path.len == 0) return;
    const role = roleForResolvedPackage(mt, pkg_name);
    const policy = role.getProjectionPolicy();
    if (policy.expose_tool_scope or policy.expose_helper_scope) return;

    const manifest_path = try std.fs.path.join(allocator, &.{ source_path, "moonstone.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer allocator.free(content);

    var linked_mt = try moonstone.domain.manifest.MoonstoneToml.parse(allocator, content);
    defer linked_mt.deinit(allocator);

    if (!try moonstone.resolution.sources.path.linkedTreeAbiAccepted(allocator, io, active_lua_abi, source_path, &linked_mt)) {
        const suggested_role: ?[]const u8 = if (linked_mt.package.kind == .script or linked_mt.package.kind == .bin)
            "tool"
        else
            null;
        if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
        if (suggested_role) |sr| {
            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "linked package {s}@{s} requires Lua ABI {s}, but the root project selected ABI {s}. Linked manifest: {s}\nIf this is a development CLI tool, add it with --{s} instead.", .{ pkg_name, pkg_version, linked_mt.runtime.abi, active_lua_abi, manifest_path, sr }) } };
        } else {
            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "linked package {s}@{s} requires Lua ABI {s}, but the root project selected ABI {s}. Linked manifest: {s}", .{ pkg_name, pkg_version, linked_mt.runtime.abi, active_lua_abi, manifest_path }) } };
        }
        return error.LinkedRuntimeAbiMismatch;
    }
}

fn checkLocalSourceAvailableForReplay(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg_name: []const u8,
    pkg_version: []const u8,
    resolver: []const u8,
    source_path: []const u8,
) !void {
    if (source_path.len == 0) {
        moonstone.diagnostics.error_context.setFmt(allocator, "Locked local {s} dependency {s}@{s} has no source path. Restore the source or update the dependency, then run 'moon sync --update'.", .{ resolver, pkg_name, pkg_version });
        return error.LocalSourceUnavailable;
    }

    var source_dir = std.Io.Dir.cwd().openDir(io, source_path, .{}) catch {
        moonstone.diagnostics.error_context.setFmt(allocator, "Locked local {s} dependency {s}@{s} is unavailable at '{s}'. Restore the source or update the dependency, then run 'moon sync --update'.", .{ resolver, pkg_name, pkg_version, source_path });
        return error.LocalSourceUnavailable;
    };
    source_dir.close(io);
}

fn runtimeSpecFromLinkedPackage(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_path: []const u8,
) !?[]const u8 {
    const manifest_path = try std.fs.path.join(allocator, &.{ source_path, "moonstone.toml" });
    defer allocator.free(manifest_path);
    if (std.Io.Dir.cwd().access(io, manifest_path, .{})) |_| {
        const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch null;
        if (content) |c| {
            defer allocator.free(c);
            var linked_mt: ?moonstone.domain.manifest.MoonstoneToml = moonstone.domain.manifest.MoonstoneToml.parse(allocator, c) catch null;
            defer if (linked_mt) |*lmt| lmt.deinit(allocator);
            if (linked_mt) |*mt| {
                if (mt.runtime.name.len > 0 and mt.runtime.version.len > 0) {
                    return try std.fmt.allocPrint(allocator, "{s}@{s}", .{ mt.runtime.name, mt.runtime.version });
                }
            }
        }
    } else |_| {}
    return null;
}

/// Registry metadata is allowed to omit a package runtime once its artifact
/// has been materialized: the store manifest remains the authoritative
/// compatibility record.  Isolated tool scopes must consult it, otherwise a
/// `role = "tool"` binary silently runs without the interpreter it declares.
fn runtimeSpecFromStoredArtifact(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: moonstone.store.driver.StoreDriver,
    artifact_hash: []const u8,
) !?[]const u8 {
    const source_path = try index.get_artifact_path(artifact_hash) orelse return null;
    defer allocator.free(source_path);
    const manifest_path = try std.fs.path.join(allocator, &.{ source_path, "manifest.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer allocator.free(content);

    var stored = try moonstone.domain.manifest.StoreManifest.parse(allocator, content);
    defer stored.deinit(allocator);
    if (!isResolvableRuntimeSpec(stored.compat.runtime_version)) return null;
    return try allocator.dupe(u8, stored.compat.runtime_version);
}

fn runtimeInStore(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: moonstone.store.driver.StoreDriver,
    rt_spec: []const u8,
) !bool {
    var spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, rt_spec);
    defer spec.deinit(allocator);

    var runtime_name = moonstone.domain.package_spec.canonicalOfficialRuntime(spec.name);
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
        for (candidates) |cand| {
            const candidate_name = if (std.mem.startsWith(u8, cand.name, "moonstone/")) cand.name["moonstone/".len..] else cand.name;
            if (!std.mem.eql(u8, candidate_name, runtime_name) or !moonstone.domain.semver.matches(cand.version, runtime_constraint)) continue;

            // Registry metadata is indexed before its payload is materialized.
            // It describes an available runtime, not an installed one; treating
            // it as installed left tool scopes without their interpreter.
            std.Io.Dir.cwd().access(io, cand.path, .{}) catch continue;
            const bin_path = try std.fs.path.join(allocator, &.{ cand.path, "files", "bin" });
            defer allocator.free(bin_path);
            std.Io.Dir.cwd().access(io, bin_path, .{}) catch continue;
            return true;
        }
    }
    return false;
}

fn resolveAndMaterializeRuntime(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    ctx: *router.Context,
    pkg_name: []const u8,
    pkg_version: []const u8,
    pkg_lua_abi: ?[]const u8,
    rt_spec: []const u8,
    coordinator: *moonstone.resolution.coordinator.Coordinator,
    index: moonstone.store.driver.StoreDriver,
    registries: []const moonstone.registry.core.ResolvedRegistry,
    mat: *moonstone.materialization.materializer.Materializer,
    active_lua_abi: []const u8,
    offline: bool,
    report: *SyncReport,
    emitter: ?*ndjson.Emitter,
    backend: progress_runtime.ProgressBackend,
    reporter: task_protocol.Reporter,
    target: []const u8,
    on_resolve_cb: ?moonstone.resolution.options.ResolveCallback,
    on_resolve_ctx: ?*anyopaque,
    fail_hard: bool,
) !void {
    _ = stdout;
    var spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, rt_spec);
    defer spec.deinit(allocator);

    var runtime_name = moonstone.domain.package_spec.canonicalOfficialRuntime(spec.name);
    if (std.mem.startsWith(u8, runtime_name, "moonstone/")) {
        runtime_name = runtime_name["moonstone/".len..];
    }
    const runtime_constraint = spec.constraint orelse "*";
    const target_abi = pkg_lua_abi orelse active_lua_abi;

    if (emitter) |e| {
        try e.emit(io, .STATUS, pkg_name, "isolated_runtime.resolve", .{ .runtime = rt_spec });
    } else {
        backend.status("isolated-runtime", "Resolving isolated interpreter {s} for {s}@{s}...", .{ rt_spec, pkg_name, pkg_version });
    }

    const rt_res_iso = coordinator.resolve(runtime_name, runtime_constraint, index, registries, .{
        .offline = offline,
        .prefer_local = true,
        .target = target,
        .runtime = target_abi,
        .on_event = on_resolve_cb,
        .on_event_context = on_resolve_ctx,
    }, ctx.env) catch |err| {
        if (fail_hard) {
            if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
            ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "package {s}@{s} requires isolated runtime {s}, but it could not be resolved: {s}", .{ pkg_name, pkg_version, rt_spec, @errorName(err) }) } };
            return error.IsolatedRuntimeResolutionFailed;
        }
        return;
    };
    defer rt_res_iso.deinit(allocator);

    switch (rt_res_iso.location) {
        .local_store, .local_path => {},
        .remote => switch (rt_res_iso.origin) {
            .moonstone_registry => |r| {
                // `mat` is shared by the sync caller.  Copy its value before
                // attaching this stack-local attribution context; assigning
                // the pointer itself aliases the shared materializer and
                // leaves it holding a dangling context after this call.
                var iso_mat = mat.*;
                var iso_task_buf: [512]u8 = undefined;
                const iso_task_id = task_protocol.formatId(&iso_task_buf, .realize, target, runtimeProgressResolver(.isolated_tool), rt_res_iso.name, rt_res_iso.version) catch rt_res_iso.name;
                var iso_progress_ctx = AttributedResolveProgressContext{
                    .wctx = reporter.wctx,
                    .task_id = iso_task_id,
                    .forward = mat.on_event,
                    .forward_context = mat.on_event_context,
                };
                iso_mat.on_event = onAttributedResolveEvent;
                iso_mat.on_event_context = @ptrCast(&iso_progress_ctx);

                queueRuntimeMaterializationInventory(reporter, target, .isolated_tool, &rt_res_iso);
                reportRuntimeMaterializationState(reporter, io, target, .isolated_tool, &rt_res_iso, 1, "running", "materializing isolated tool runtime");
                _ = iso_mat.materialize_remote(
                    r.url,
                    r.token,
                    r.descriptor_path,
                    rt_res_iso.remote_desc.?,
                    r.artifact_idx,
                ) catch |err| {
                    reportRuntimeMaterializationState(reporter, io, target, .isolated_tool, &rt_res_iso, 2, "failed", @errorName(err));
                    return err;
                };
                reportRuntimeMaterializationState(reporter, io, target, .isolated_tool, &rt_res_iso, 2, "completed", "isolated tool runtime materialized");
                report.downloads += 1;
                report.materializations += 1;
            },
            else => {
                if (fail_hard) {
                    if (ctx.error_detail) |*old| old.deinit(ctx.allocator);
                    ctx.error_detail = .{ .message = .{ .msg = try std.fmt.allocPrint(allocator, "package {s}@{s} requires isolated runtime {s}, but it has an unsupported origin", .{ pkg_name, pkg_version, rt_spec }) } };
                    return error.IsolatedRuntimeResolutionFailed;
                }
            },
        },
    }
}

// ── Tool scopes on another Lua ABI ────────────────────────────────────────
//
// A tool that declares its own interpreter (an isolated runtime) whose Lua ABI
// differs from the project's owns a "foreign" scope. Pure-Lua packages of its
// closure are shared with the project as before. A package that builds native
// code (a LuaRocks C module) is realized for the tool's own interpreter
// instead: only for it when nothing on the project's ABI needs the package,
// and as a second, tool-scoped realization (`LockEntry.scopes`) when both do.

const ForeignScopeOwner = struct {
    name: []const u8,
    /// Normalized Lua ABI of the owner's interpreter ("5.4").
    abi: []const u8,
    runtime_spec: []const u8,
};

const ForeignScopePlan = struct {
    owners: std.ArrayList(ForeignScopeOwner) = .empty,
    /// Lower-cased names of packages something on the project's ABI reaches.
    project_needed: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Lower-cased package name -> indexes into `owners` whose closure has it.
    needs: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty,

    fn deinit(self: *ForeignScopePlan, allocator: std.mem.Allocator) void {
        for (self.owners.items) |owner| {
            allocator.free(owner.name);
            allocator.free(owner.abi);
            allocator.free(owner.runtime_spec);
        }
        self.owners.deinit(allocator);
        for (self.project_needed.keys()) |key| allocator.free(key);
        self.project_needed.deinit(allocator);
        for (self.needs.keys(), self.needs.values()) |key, *value| {
            allocator.free(key);
            value.deinit(allocator);
        }
        self.needs.deinit(allocator);
    }

    fn ownerIndex(self: *const ForeignScopePlan, name: []const u8) ?usize {
        for (self.owners.items, 0..) |owner, index| {
            if (std.ascii.eqlIgnoreCase(owner.name, name)) return index;
        }
        return null;
    }

    fn ownersOf(self: *const ForeignScopePlan, name: []const u8) []const usize {
        for (self.needs.keys(), self.needs.values()) |key, value| {
            if (std.ascii.eqlIgnoreCase(key, name)) return value.items;
        }
        return &.{};
    }

    fn projectNeeds(self: *const ForeignScopePlan, name: []const u8) bool {
        for (self.project_needed.keys()) |key| {
            if (std.ascii.eqlIgnoreCase(key, name)) return true;
        }
        return false;
    }

    /// Only tools on another Lua ABI need this package.
    fn toolOnly(self: *const ForeignScopePlan, name: []const u8) bool {
        return self.ownersOf(name).len > 0 and !self.projectNeeds(name);
    }
};

fn lowerDup(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const copy = try allocator.dupe(u8, value);
    for (copy) |*byte| byte.* = std.ascii.toLower(byte.*);
    return copy;
}

fn solutionPackage(solution: *const ResolvedSolution, name: []const u8) ?*moonstone.resolution.candidate.ResolvedArtifact {
    for (solution.keys(), solution.values()) |key, *value| {
        if (std.ascii.eqlIgnoreCase(key, name)) return value;
    }
    return null;
}

fn bareRuntimeName(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "moonstone/")) name["moonstone/".len..] else name;
}

const StoredCompat = struct {
    runtime_version: []const u8,
    lua_abi: []const u8,
    native: bool,
    rocks: bool,

    fn deinit(self: StoredCompat, allocator: std.mem.Allocator) void {
        allocator.free(self.runtime_version);
        allocator.free(self.lua_abi);
    }
};

/// The compatibility facts of a materialized artifact directory.
fn storedCompatAt(allocator: std.mem.Allocator, io: std.Io, artifact_path: []const u8) !?StoredCompat {
    const manifest_path = try std.fs.path.join(allocator, &.{ artifact_path, "manifest.toml" });
    defer allocator.free(manifest_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer allocator.free(content);
    var stored = try moonstone.domain.manifest.StoreManifest.parse(allocator, content);
    defer stored.deinit(allocator);
    return .{
        .runtime_version = try allocator.dupe(u8, stored.compat.runtime_version),
        .lua_abi = try allocator.dupe(u8, stored.compat.lua_abi),
        .native = stored.provides.lua_cmodule.len > 0,
        .rocks = std.mem.eql(u8, stored.origin.resolver, "rocks"),
    };
}

/// Where a solution package is materialized: once projected, the projection's
/// record; before that, a download job's result during a fresh resolution;
/// else the candidate's own local path.
const MaterializedLookup = struct {
    solution: *const ResolvedSolution,
    job_map: ?*const std.StringHashMap(usize) = null,
    download_jobs: []const DownloadJob = &.{},
    projected: []const moonstone.project.linker.ProjectedArtifact = &.{},

    const Location = struct { path: []const u8, artifact_hash: []const u8 };

    fn find(self: MaterializedLookup, name: []const u8) ?Location {
        for (self.projected) |artifact| {
            if (artifact.scoped or !packageNamesMatch(artifact.name, name)) continue;
            if (artifact.path) |path| return .{ .path = path, .artifact_hash = artifact.artifact_hash };
        }
        for (self.solution.keys(), self.solution.values()) |key, *pkg| {
            if (!packageNamesMatch(key, name) and !packageNamesMatch(pkg.name, name)) continue;
            if (self.job_map) |job_map| {
                if (job_map.get(key)) |job_index| {
                    if (self.download_jobs[job_index].result) |result| return .{ .path = result.path, .artifact_hash = result.artifact_hash };
                }
            }
            const path = pkg.local_path orelse return null;
            return .{ .path = path, .artifact_hash = pkg.artifact_hash };
        }
        return null;
    }
};

fn computeForeignScopePlan(
    allocator: std.mem.Allocator,
    io: std.Io,
    idx: moonstone.store.driver.StoreDriver,
    mt: *const moonstone.domain.manifest.MoonstoneToml,
    solution: *const ResolvedSolution,
    dep_graph: anytype,
    materialized: MaterializedLookup,
    active_lua_abi: []const u8,
) !ForeignScopePlan {
    var plan = ForeignScopePlan{};
    errdefer plan.deinit(allocator);

    for (solution.values()) |*pkg| {
        if (pkg.kind == .runtime) continue;
        if (std.mem.eql(u8, pkg.artifact_hash, "link") or std.mem.eql(u8, pkg.artifact_hash, "path")) continue;
        var stored: ?StoredCompat = null;
        defer if (stored) |value| value.deinit(allocator);
        if (materialized.find(pkg.name)) |location| stored = try storedCompatAt(allocator, io, location.path);
        const abi = pkg.lua_abi orelse if (stored) |value| value.lua_abi else "";
        if (abi.len == 0 or moonstone.resolution.options.runtimeAbiMatches(active_lua_abi, abi)) continue;
        const runtime_spec = blk: {
            if (pkg.runtime) |runtime| if (isResolvableRuntimeSpec(runtime)) break :blk try allocator.dupe(u8, runtime);
            if (stored) |value| if (isResolvableRuntimeSpec(value.runtime_version)) break :blk try allocator.dupe(u8, value.runtime_version);
            if (pkg.artifact_hash.len > 0) if (try runtimeSpecFromStoredArtifact(allocator, io, idx, pkg.artifact_hash)) |spec| break :blk spec;
            break :blk null;
        } orelse continue;
        errdefer allocator.free(runtime_spec);
        var abi_buf: [8]u8 = undefined;
        const normalized = moonstone.resolution.options.normalizeRuntimeAbi(abi, &abi_buf);
        const owner_name = try allocator.dupe(u8, pkg.name);
        errdefer allocator.free(owner_name);
        const owner_abi = try allocator.dupe(u8, normalized);
        errdefer allocator.free(owner_abi);
        try plan.owners.append(allocator, .{ .name = owner_name, .abi = owner_abi, .runtime_spec = runtime_spec });
    }
    if (plan.owners.items.len == 0) return plan;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Graph = struct {
        fn children(graph: @TypeOf(dep_graph), name: []const u8) []const @TypeOf(dep_graph.values()[0].items[0]) {
            if (graph.get(name)) |edges| return edges.items;
            for (graph.keys(), graph.values()) |key, edges| {
                if (std.ascii.eqlIgnoreCase(key, name)) return edges.items;
            }
            return &.{};
        }
    };

    // Everything the project's own dependencies reach, without entering a
    // foreign scope.
    {
        var queue = std.ArrayList([]const u8).empty;
        for (mt.dependencies.items) |dep| {
            const raw_spec = try dep.toSpecString(arena);
            const spec = try moonstone.domain.package_spec.parsePackageSpec(arena, raw_spec);
            const resolver = resolverForPackageSpec(mt, spec) catch continue;
            const root_name = if (resolver == .rocks) spec.name else dep.name;
            if (plan.ownerIndex(root_name) != null) continue;
            try queue.append(arena, root_name);
        }
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const name = queue.items[cursor];
            const key = try lowerDup(allocator, name);
            const entry = plan.project_needed.getOrPut(allocator, key) catch |err| {
                allocator.free(key);
                return err;
            };
            if (entry.found_existing) {
                allocator.free(key);
                continue;
            }
            if (solutionPackage(solution, name)) |pkg| if (pkg.kind == .runtime) continue;
            for (Graph.children(dep_graph, name)) |edge| {
                if (plan.ownerIndex(edge.name) != null) continue;
                try queue.append(arena, edge.name);
            }
        }
    }

    // Each foreign owner's closure, up to the next owner.
    for (plan.owners.items, 0..) |owner, owner_index| {
        var visited = std.StringArrayHashMapUnmanaged(void).empty;
        var queue = std.ArrayList([]const u8).empty;
        for (Graph.children(dep_graph, owner.name)) |edge| try queue.append(arena, edge.name);
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const name = queue.items[cursor];
            if (plan.ownerIndex(name) != null) continue;
            const key = try lowerDup(arena, name);
            if ((try visited.getOrPut(arena, key)).found_existing) continue;
            const pkg = solutionPackage(solution, name) orelse continue;
            if (pkg.kind == .runtime) continue;
            const need = try plan.needs.getOrPut(allocator, key);
            if (!need.found_existing) {
                need.key_ptr.* = try allocator.dupe(u8, key);
                need.value_ptr.* = .empty;
            }
            try need.value_ptr.append(allocator, owner_index);
            for (Graph.children(dep_graph, name)) |edge| try queue.append(arena, edge.name);
        }
    }
    return plan;
}

/// The interpreter a foreign scope builds its native dependencies against.
const ScopeRuntime = struct {
    name: []const u8,
    abi: []const u8,
    lua_api: ?[]const u8,
    path: []const u8,
    artifact_hash: []const u8,
    lua_exe: ?[]const u8,

    fn deinit(self: ScopeRuntime, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.abi);
        if (self.lua_api) |api| allocator.free(api);
        allocator.free(self.path);
        allocator.free(self.artifact_hash);
        if (self.lua_exe) |exe| allocator.free(exe);
    }

    fn options(self: *const ScopeRuntime, base: moonstone.resolution.options.ResolveOptions) moonstone.resolution.options.ResolveOptions {
        var result = base;
        result.runtime = self.abi;
        result.runtime_c_api = moonstone.runtime.c_api.fromRuntime(self.name, self.lua_api, self.abi);
        result.runtime_artifact_hash = self.artifact_hash;
        result.runtime_path = self.path;
        if (self.lua_exe) |exe| result.lua_exe = exe;
        return result;
    }
};

/// Find the materialized interpreter `runtime_spec` names in the solution
/// (the solver resolves a tool's declared runtime with its closure).
fn scopeRuntimeFor(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    solution: *const ResolvedSolution,
    materialized: MaterializedLookup,
    runtime_spec: []const u8,
    abi: []const u8,
) !?ScopeRuntime {
    var spec = try moonstone.domain.package_spec.parsePackageSpec(allocator, runtime_spec);
    defer spec.deinit(allocator);
    const wanted = bareRuntimeName(moonstone.domain.package_spec.canonicalOfficialRuntime(spec.name));

    var selected: ?*const moonstone.resolution.candidate.ResolvedArtifact = null;
    for (solution.values()) |*candidate| {
        if (candidate.kind != .runtime) continue;
        if (!std.ascii.eqlIgnoreCase(bareRuntimeName(candidate.name), wanted)) continue;
        if (selected == null) selected = candidate;
        if (spec.constraint) |constraint| {
            if (std.mem.startsWith(u8, candidate.version, constraint) or moonstone.domain.semver.matches(candidate.version, constraint)) {
                selected = candidate;
                break;
            }
        }
    }
    const runtime = selected orelse return null;
    const location = materialized.find(runtime.name) orelse return null;

    var abi_buf: [8]u8 = undefined;
    const normalized = moonstone.resolution.options.normalizeRuntimeAbi(abi, &abi_buf);
    const lua_exe: ?[]const u8 = moonstone.resolution.sources.luarocks.find_runtime_lua_executable(allocator, io, location.path, env) catch null;
    errdefer if (lua_exe) |exe| allocator.free(exe);
    const name_copy = try allocator.dupe(u8, runtime.name);
    errdefer allocator.free(name_copy);
    const abi_copy = try allocator.dupe(u8, normalized);
    errdefer allocator.free(abi_copy);
    const api_copy = if (runtime.lua_api) |api| try allocator.dupe(u8, api) else null;
    errdefer if (api_copy) |api| allocator.free(api);
    const path_copy = try allocator.dupe(u8, location.path);
    errdefer allocator.free(path_copy);
    return .{
        .name = name_copy,
        .abi = abi_copy,
        .lua_api = api_copy,
        .path = path_copy,
        .artifact_hash = try allocator.dupe(u8, location.artifact_hash),
        .lua_exe = lua_exe,
    };
}

/// Realize LuaRocks package `pkg` (at its solved version) on a foreign
/// scope's interpreter.
fn realizeRockForScope(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    scope_runtime: *const ScopeRuntime,
    base_options: moonstone.resolution.options.ResolveOptions,
) !moonstone.resolution.candidate.ResolvedArtifact {
    const lookup_name = try lowerDup(allocator, pkg.name);
    defer allocator.free(lookup_name);
    const rocks_base: ?[]const u8 = switch (pkg.origin) {
        .luarocks => |rocks| rocks.url,
        else => null,
    };
    var candidate = try moonstone.resolution.sources.luarocks.resolve(
        allocator,
        io,
        lookup_name,
        pkg.version,
        scope_runtime.options(base_options),
        env,
        rocks_base,
        pkg.registry_name orelse "rocks",
    );
    candidate.location = .local_store;
    return candidate;
}

/// A realization made for one or more foreign scopes.
const ScopedRealization = struct {
    name: []const u8,
    artifact_hash: []const u8,
    abi: []const u8,
    owners: std.ArrayList([]const u8) = .empty,
    /// The package's only realization; it lives in the solution. Otherwise
    /// `candidate` holds this second realization.
    primary: bool,
    candidate: ?moonstone.resolution.candidate.ResolvedArtifact = null,
    /// Realized during this sync and not yet recorded in the lock.
    new_in_lock: bool = false,

    fn deinit(self: *ScopedRealization, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.artifact_hash);
        allocator.free(self.abi);
        for (self.owners.items) |owner| allocator.free(owner);
        self.owners.deinit(allocator);
        if (self.candidate) |candidate| candidate.deinit(allocator);
    }

    fn addOwner(self: *ScopedRealization, allocator: std.mem.Allocator, owner: []const u8) !void {
        for (self.owners.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, owner)) return;
        }
        try self.owners.append(allocator, try allocator.dupe(u8, owner));
    }

    /// Sorted, owned copy for the lock.
    fn lockScopes(self: *const ScopedRealization, allocator: std.mem.Allocator) ![]const []const u8 {
        const scopes = try allocator.alloc([]const u8, self.owners.items.len);
        var filled: usize = 0;
        errdefer {
            for (scopes[0..filled]) |scope| allocator.free(scope);
            allocator.free(scopes);
        }
        for (self.owners.items) |owner| {
            scopes[filled] = try allocator.dupe(u8, owner);
            filled += 1;
        }
        std.mem.sort([]const u8, scopes, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);
        return scopes;
    }
};

const ScopedRealizations = struct {
    items: std.ArrayList(ScopedRealization) = .empty,

    fn deinit(self: *ScopedRealizations, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| item.deinit(allocator);
        self.items.deinit(allocator);
    }

    fn add(
        self: *ScopedRealizations,
        allocator: std.mem.Allocator,
        name: []const u8,
        artifact_hash: []const u8,
        abi: []const u8,
        primary: bool,
    ) !*ScopedRealization {
        var abi_buf: [8]u8 = undefined;
        const normalized = moonstone.resolution.options.normalizeRuntimeAbi(abi, &abi_buf);
        var item = ScopedRealization{
            .name = try allocator.dupe(u8, name),
            .artifact_hash = undefined,
            .abi = undefined,
            .primary = primary,
        };
        errdefer allocator.free(item.name);
        item.artifact_hash = try allocator.dupe(u8, artifact_hash);
        errdefer allocator.free(item.artifact_hash);
        item.abi = try allocator.dupe(u8, normalized);
        errdefer allocator.free(item.abi);
        try self.items.append(allocator, item);
        return &self.items.items[self.items.items.len - 1];
    }

    fn findCompatible(self: *ScopedRealizations, name: []const u8, abi: []const u8) ?*ScopedRealization {
        for (self.items.items) |*item| {
            if (!std.ascii.eqlIgnoreCase(item.name, name)) continue;
            if (moonstone.resolution.options.runtimeAbiMatches(abi, item.abi)) return item;
        }
        return null;
    }

    fn primaryFor(self: *const ScopedRealizations, name: []const u8, artifact_hash: []const u8) ?*const ScopedRealization {
        for (self.items.items) |*item| {
            if (!item.primary) continue;
            if (std.ascii.eqlIgnoreCase(item.name, name) and std.mem.eql(u8, item.artifact_hash, artifact_hash)) return item;
        }
        return null;
    }
};

/// The lock record of a realization built for a foreign scope, with the same
/// provenance the solution's own records carry.
fn scopedLockEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    pkg: *const moonstone.resolution.candidate.ResolvedArtifact,
    artifact_path: []const u8,
    artifact_hash: []const u8,
    realization: *const ScopedRealization,
    active_lua_abi: []const u8,
    lock_target: []const u8,
    existing_lock: *const moonstone.domain.lockfile.LockFile,
) !moonstone.domain.lockfile.LockEntry {
    var provenance = try @import("lock_provenance.zig").read(allocator, io, artifact_path);
    defer provenance.deinit(allocator);
    const roles = try allocator.alloc([]const u8, 1);
    roles[0] = try allocator.dupe(u8, "tool");
    const source_kind = provenance.source_kind;
    const replay_mode: moonstone.domain.replay_contract.ReplayMode = if (std.mem.eql(u8, source_kind, "zig_cc") or std.mem.eql(u8, source_kind, "cmake") or std.mem.eql(u8, source_kind, "native_cmodule"))
        .declared_host
    else if (moonstone.resolution.locked_realizer.assessMaterializerCapability(source_kind) == .source_replay_supported)
        .portable_source
    else
        .artifact_only;
    return .{
        .name = try allocator.dupe(u8, pkg.name),
        .version = try allocator.dupe(u8, pkg.version),
        .kind = pkg.kind,
        .source_hash = if (provenance.source_hash.len > 0) try allocator.dupe(u8, provenance.source_hash) else if (pkg.source_hash.len > 0) try allocator.dupe(u8, pkg.source_hash) else &.{},
        .recipe_hash = if (provenance.recipe_hash.len > 0) try allocator.dupe(u8, provenance.recipe_hash) else try allocator.dupe(u8, pkg.recipe_hash),
        .artifact_hash = try allocator.dupe(u8, artifact_hash),
        // `runtime` is the profile's, as for every realization of the profile;
        // `lua_abi` is the one the realization was built for.
        .runtime = try allocator.dupe(u8, active_lua_abi),
        .lua_abi = try allocator.dupe(u8, realization.abi),
        .target = try allocator.dupe(u8, lock_target),
        .constellation = try allocator.dupe(u8, "default"),
        .resolver = try allocator.dupe(u8, switch (pkg.origin) {
            .luarocks => "rocks",
            .moonstone_registry => "moonstone",
            else => if (provenance.rockspec.len > 0 or provenance.rockspec_hash.len > 0) "rocks" else "store",
        }),
        .registry = try lockRegistryForPackage(allocator, pkg, existing_lock),
        .source = if (provenance.source.len > 0) try allocator.dupe(u8, provenance.source) else switch (pkg.origin) {
            .luarocks => |r| try allocator.dupe(u8, r.url),
            else => &.{},
        },
        .source_kind = if (source_kind.len > 0) try allocator.dupe(u8, source_kind) else &.{},
        .source_payload = if (provenance.source_payload.len > 0) try allocator.dupe(u8, provenance.source_payload) else &.{},
        .source_url = if (provenance.source_url.len > 0) try allocator.dupe(u8, provenance.source_url) else &.{},
        .rockspec = if (provenance.rockspec.len > 0) try allocator.dupe(u8, provenance.rockspec) else if (pkg.rockspec.len > 0) try allocator.dupe(u8, pkg.rockspec) else &.{},
        .rockspec_hash = if (provenance.rockspec_hash.len > 0) try allocator.dupe(u8, provenance.rockspec_hash) else if (pkg.rockspec_hash.len > 0) try allocator.dupe(u8, pkg.rockspec_hash) else &.{},
        .rockspec_payload = if (provenance.rockspec_payload.len > 0) try allocator.dupe(u8, provenance.rockspec_payload) else &.{},
        .replay_mode = replay_mode,
        .roles = roles,
        .scopes = try realization.lockScopes(allocator),
    };
}

fn ensureIsolatedRuntimes(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    ctx: *router.Context,
    solution: *const std.StringArrayHashMapUnmanaged(moonstone.resolution.candidate.ResolvedArtifact),
    coordinator: *moonstone.resolution.coordinator.Coordinator,
    idx: moonstone.store.driver.StoreDriver,
    registries: []const moonstone.registry.core.ResolvedRegistry,
    mat: *moonstone.materialization.materializer.Materializer,
    active_lua_abi: []const u8,
    offline: bool,
    report: *SyncReport,
    emitter: ?*ndjson.Emitter,
    backend: progress_runtime.ProgressBackend,
    reporter: task_protocol.Reporter,
    target: []const u8,
    on_resolve_cb: ?moonstone.resolution.options.ResolveCallback,
    on_resolve_ctx: ?*anyopaque,
) !void {
    var seen = std.StringArrayHashMapUnmanaged(void).empty;
    defer {
        var sit = seen.iterator();
        while (sit.next()) |entry| allocator.free(entry.key_ptr.*);
        seen.deinit(allocator);
    }

    var it = solution.iterator();
    while (it.next()) |entry| {
        const pkg = entry.value_ptr.*;
        if (pkg.kind == .runtime) continue;

        const is_link_or_path = std.mem.eql(u8, pkg.artifact_hash, "link") or std.mem.eql(u8, pkg.artifact_hash, "path");

        const rt_spec: ?[]const u8 = blk: {
            if (is_link_or_path) {
                if (pkg.local_path) |lp| {
                    if (try runtimeSpecFromLinkedPackage(allocator, io, lp)) |linked_rt| {
                        break :blk linked_rt;
                    }
                }
                break :blk null;
            }
            if (pkg.runtime) |r| {
                if (isResolvableRuntimeSpec(r)) break :blk try allocator.dupe(u8, r);
            }
            if (try runtimeSpecFromStoredArtifact(allocator, io, idx, pkg.artifact_hash)) |stored_rt| {
                break :blk stored_rt;
            }
            break :blk null;
        };
        defer if (rt_spec) |r| allocator.free(r);
        const rt = rt_spec orelse continue;

        if (seen.contains(rt)) {
            continue;
        }
        try seen.put(allocator, try allocator.dupe(u8, rt), {});

        const in_store = try runtimeInStore(allocator, io, idx, rt);
        if (in_store) continue;

        try resolveAndMaterializeRuntime(
            allocator,
            io,
            stdout,
            ctx,
            pkg.name,
            pkg.version,
            pkg.lua_abi,
            rt,
            coordinator,
            idx,
            registries,
            mat,
            active_lua_abi,
            offline,
            report,
            emitter,
            backend,
            reporter,
            target,
            on_resolve_cb,
            on_resolve_ctx,
            !is_link_or_path,
        );
    }
}

test "locked replay does not emit a second realize inventory" {
    try std.testing.expect(!shouldEmitResolvedInventory(true));
    try std.testing.expect(shouldEmitResolvedInventory(false));
}

test "locked replay inventories mixed remote link and path closure exactly once" {
    const remote = moonstone.domain.lockfile.LockEntry{ .name = "remote", .version = "1.0", .resolver = "moonstone", .artifact_hash = "b3:remote" };
    const linked = moonstone.domain.lockfile.LockEntry{ .name = "linked", .version = "1.0", .resolver = "link", .artifact_hash = "link" };
    const path = moonstone.domain.lockfile.LockEntry{ .name = "path", .version = "1.0", .resolver = "path", .artifact_hash = "path" };

    var queue = try progress_runtime.ProgressQueue.init(std.testing.allocator, std.testing.io);
    defer queue.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var worker = progress_runtime.WorkerContext{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .env = &env,
        .queue = &queue,
        .cancel = &cancelled,
    };
    const reporter = task_protocol.Reporter{ .wctx = &worker };
    const target = "x86_64-linux-gnu";

    // Direct link/path reconstruction contributes ready records; the remote
    // replay scheduler contributes the sole non-reused record for `remote`.
    try queueLockedReplayInventory(std.testing.allocator, reporter, target, &linked, true);
    reportLockedReplayReady(reporter, std.testing.io, target, &linked);
    try queueLockedReplayInventory(std.testing.allocator, reporter, target, &path, true);
    reportLockedReplayReady(reporter, std.testing.io, target, &path);
    try queueLockedReplayInventory(std.testing.allocator, reporter, target, &remote, false);
    reportLockedReplayReady(reporter, std.testing.io, target, &remote);

    var output: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    var ui = progress_runtime.ProgressUi.init(&writer, false, std.testing.io, 80, null);
    defer ui.deinit();
    while (queue.tryRecv()) |event| ui.apply(event);
    const counts = ui.packageCounts();
    try std.testing.expectEqual(@as(usize, 3), counts.total());
    try std.testing.expectEqual(@as(usize, 3), counts.ready);
    try std.testing.expectEqualStrings("replay:x86_64-linux-gnu:link:linked@1.0", ui.package_rows.items[0].task_id);
    try std.testing.expectEqualStrings("replay:x86_64-linux-gnu:moonstone:remote@1.0", ui.package_rows.items[1].task_id);
    try std.testing.expectEqualStrings("replay:x86_64-linux-gnu:path:path@1.0", ui.package_rows.items[2].task_id);
}

test "runtime progress records distinguish selected host-parser and isolated phases" {
    var remote_runtime = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "lua",
        .version = "5.4.8",
        .kind = .runtime,
        .origin = .{ .moonstone_registry = .{
            .url = "https://registry.invalid",
            .token = null,
            .descriptor_path = "lua/package.toml",
            .artifact_idx = 0,
        } },
        .artifact_hash = "b3:lua-548",
    };
    const store_runtime = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "lua",
        .version = "5.4.8",
        .kind = .runtime,
        .origin = .{ .artifact_hash = "b3:lua-548" },
        .location = .local_store,
        .artifact_hash = "b3:lua-548",
    };
    const unsupported_remote_runtime = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "lua",
        .version = "5.4.8",
        .kind = .runtime,
        .origin = .{ .artifact_hash = "b3:lua-548" },
        .artifact_hash = "b3:lua-548",
    };
    try std.testing.expect(runtimeRequiresProgressRecord(&remote_runtime));
    try std.testing.expect(!runtimeRequiresProgressRecord(&store_runtime));
    try std.testing.expect(!runtimeRequiresProgressRecord(&unsupported_remote_runtime));

    var queue = try progress_runtime.ProgressQueue.init(std.testing.allocator, std.testing.io);
    defer queue.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var worker = progress_runtime.WorkerContext{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .env = &env,
        .queue = &queue,
        .cancel = &cancelled,
    };
    const reporter = task_protocol.Reporter{ .wctx = &worker };
    const scopes = [_]RuntimeProgressScope{ .selected, .host_parser, .isolated_tool };
    const targets = [_][]const u8{ "aarch64-linux-gnu", "x86_64-darwin", "x86_64-darwin" };
    for (scopes, targets) |scope, target| {
        queueRuntimeMaterializationInventory(reporter, target, scope, &remote_runtime);
        reportRuntimeMaterializationState(reporter, std.testing.io, target, scope, &remote_runtime, 1, "running", "materializing");
        reportRuntimeMaterializationState(reporter, std.testing.io, target, scope, &remote_runtime, 2, "completed", "done");
    }

    var output: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    var ui = progress_runtime.ProgressUi.init(&writer, false, std.testing.io, 80, null);
    defer ui.deinit();
    while (queue.tryRecv()) |event| ui.apply(event);
    const counts = ui.packageCounts();
    try std.testing.expectEqual(@as(usize, 3), counts.total());
    try std.testing.expectEqual(@as(usize, 3), counts.ready);
    try std.testing.expectEqualStrings("realize:aarch64-linux-gnu:moonstone:lua@5.4.8", ui.package_rows.items[0].task_id);
    try std.testing.expectEqualStrings("realize:x86_64-darwin:runtime-host-parser:lua@5.4.8", ui.package_rows.items[1].task_id);
    try std.testing.expectEqualStrings("realize:x86_64-darwin:runtime-isolated-tool:lua@5.4.8", ui.package_rows.items[2].task_id);
}

test "selected runtime pre-materialization and solution inventory reduce to one record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "lua",
        .version = "5.4.8",
        .kind = .runtime,
        .origin = .{ .moonstone_registry = .{ .url = "https://registry.invalid", .token = null, .descriptor_path = "lua/package.toml", .artifact_idx = 0 } },
        .artifact_hash = "b3:runtime",
    };
    var dependency = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "normal-dependency",
        .version = "1.0.0",
        .kind = .lib,
        .origin = .{ .moonstone_registry = .{ .url = "https://registry.invalid", .token = null, .descriptor_path = "normal/package.toml", .artifact_idx = 0 } },
        .artifact_hash = "b3:normal",
    };
    var queue = try progress_runtime.ProgressQueue.init(std.testing.allocator, std.testing.io);
    defer queue.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var worker = progress_runtime.WorkerContext{ .allocator = allocator, .io = std.testing.io, .env = &env, .queue = &queue, .cancel = &cancelled };
    const reporter = task_protocol.Reporter{ .wctx = &worker };
    const target = "x86_64-linux-gnu";

    queueRuntimeMaterializationInventory(reporter, target, .selected, &runtime);
    reportRuntimeMaterializationState(reporter, std.testing.io, target, .selected, &runtime, 1, "running", "materializing");
    reportRuntimeMaterializationState(reporter, std.testing.io, target, .selected, &runtime, 2, "completed", "done");
    // The solver's closure later contains that runtime and a normal package.
    // Re-inventorying the identical canonical runtime ID must be a no-op.
    try queueResolvedPackageInventory(allocator, reporter, target, .realize, &runtime, false);
    try queueResolvedPackageInventory(allocator, reporter, target, .realize, &dependency, false);
    reporter.report(std.testing.io, "realize:x86_64-linux-gnu:moonstone:normal-dependency@1.0.0", 1, "completed", "done", .{});

    var output: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    var ui = progress_runtime.ProgressUi.init(&writer, false, std.testing.io, 80, null);
    defer ui.deinit();
    while (queue.tryRecv()) |event| ui.apply(event);
    const counts = ui.packageCounts();
    try std.testing.expectEqual(@as(usize, 2), counts.total());
    try std.testing.expectEqual(@as(usize, 2), counts.ready);
}

test "rocks preparation coordination elects one leader for an identical resolved source" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();

    var first = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "same-rock",
        .version = "1.0-1",
        .kind = .lib,
        .origin = .{ .luarocks = .{ .url = "https://rocks.example", .rockspec_path = "" } },
        .registry_name = "rocks",
    };
    var second = moonstone.resolution.candidate.ResolvedArtifact{
        .name = "same-rock",
        .version = "1.0-1",
        .kind = .lib,
        .origin = .{ .luarocks = .{ .url = "https://rocks.example", .rockspec_path = "" } },
        .registry_name = "rocks",
    };
    var jobs = [_]RocksJob{
        .{ .pkg = &first },
        .{ .pkg = &second },
    };
    var pool = RocksPool{
        .allocator = allocator,
        .io = std.testing.io,
        .env = &env,
        .jobs = &jobs,
        .target = "x86_64-linux-gnu",
        .options = .{
            .runtime = "lua54",
            .runtime_artifact_hash = "b3:runtime",
            .target = "x86_64-linux-gnu",
        },
        .wctx = null,
        .reporter = .{},
        .preparation_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(allocator),
        .request_coordinator = moonstone.realization.request_coordinator.RequestCoordinator.init(allocator),
    };
    defer pool.deinit();

    try pool.selectPreparationLeaders();
    try std.testing.expectEqual(@as(?usize, 0), jobs[0].preparation_leader);
    try std.testing.expectEqual(@as(?usize, 0), jobs[1].preparation_leader);
}

test "attributed resolve event delivers determinate progress to package row" {
    const allocator = std.testing.allocator;
    var queue = try progress_runtime.ProgressQueue.init(std.testing.allocator, 16);
    defer queue.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var worker = progress_runtime.WorkerContext{ .allocator = allocator, .io = std.testing.io, .env = &env, .queue = &queue, .cancel = &cancelled };
    const reporter = task_protocol.Reporter{ .wctx = &worker };

    const task_id = "realize:x86_64-linux-gnu:moonstone:demo@1.0.0";
    queue.send(.{ .package_inventory = .{ .task_id = task_id, .name = "demo", .detail = "1.0.0", .total_bytes = 1000 } });
    reporter.report(std.testing.io, task_id, 1, "downloading", "demo@1.0.0", .{});

    var progress_context = AttributedResolveProgressContext{
        .wctx = &worker,
        .task_id = task_id,
        .forward = null,
        .forward_context = null,
    };

    onAttributedResolveEvent(&progress_context, .{ .download_progress = .{
        .url = "https://registry.example/demo-1.0.0.tar.gz",
        .pkg_name = "demo",
        .downloaded_bytes = 500,
        .total_bytes = 1000,
    } });

    var output: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    var ui = progress_runtime.ProgressUi.init(&writer, false, std.testing.io, 80, null);
    defer ui.deinit();

    while (queue.tryRecv()) |event| ui.apply(event);

    try std.testing.expectEqual(@as(usize, 1), ui.package_rows.items.len);
    const row = &ui.package_rows.items[0];
    try std.testing.expectEqual(progress_runtime.PackageState.active, row.state);
    try std.testing.expectEqual(progress_runtime.PackageStatus.downloading, row.status);
    try std.testing.expectEqual(@as(u64, 500), row.done);
    try std.testing.expectEqual(@as(?u64, 1000), row.total);

    var progress_cell_buf: [64]u8 = undefined;
    var cell_writer = std.Io.Writer.fixed(&progress_cell_buf);
    try ui.writePackageProgress(&cell_writer, row);
    // At 50% done in 80-column layout (width 5), braille cells must not be empty or fully filled
    try std.testing.expect(cell_writer.buffered().len > 0);
    try std.testing.expect(!std.mem.eql(u8, cell_writer.buffered(), "     "));
    try std.testing.expect(!std.mem.eql(u8, cell_writer.buffered(), "⣿⣿⣿⣿⣿"));
}

test "requirements hash ignores declaration order and includes local locators" {
    const allocator = std.testing.allocator;
    const local = moonstone.domain.manifest.StoreDependency{ .name = "helper", .resolver = "path", .constraint = "../helper" };
    const other = moonstone.domain.manifest.StoreDependency{ .name = "second", .constraint = "^1.0.0" };
    const original = try requirementsHash(allocator, &.{ local, other });
    defer allocator.free(original);
    const reordered = try requirementsHash(allocator, &.{ other, local });
    defer allocator.free(reordered);
    try std.testing.expectEqualStrings(original, reordered);
    var moved = local;
    moved.constraint = "../different";
    const changed = try requirementsHash(allocator, &.{ moved, other });
    defer allocator.free(changed);
    try std.testing.expect(!std.mem.eql(u8, original, changed));
    try std.testing.expect(!lockedEntriesDependenciesMatch(&.{local}, &.{}));
}

test "runtime-only project can replay a fresh lock without dependencies" {
    const runtime = moonstone.domain.lockfile.LockEntry{ .name = "moonstone/lua", .kind = .runtime };
    const library = moonstone.domain.lockfile.LockEntry{ .name = "stale-library", .kind = .lib };
    try std.testing.expect(lockedEntriesDependenciesMatch(&.{}, &.{&runtime}));
    try std.testing.expect(!lockedEntriesDependenciesMatch(&.{}, &.{ &runtime, &library }));
}

fn rejectLegacySources(entries: []const *const moonstone.domain.lockfile.LockEntry) !void {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.source_kind, "workspace") or std.mem.eql(u8, entry.resolver, "workspace"))
            return error.LegacyOrbitLock;
    }
}
