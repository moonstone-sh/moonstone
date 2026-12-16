const std = @import("std");
const moonstone_version = @import("../domain/moonstone_version.zig");
const error_context = @import("../diagnostics/error_context.zig");
const version_incompatibility = @import("../diagnostics/version_incompatibility.zig");

pub const ProjectRoot = struct {
    path: []const u8,

    pub fn deinit(self: ProjectRoot, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub fn findRoot(allocator: std.mem.Allocator, io: std.Io, start_path: []const u8) !ProjectRoot {
    const search_path = try std.Io.Dir.cwd().realPathFileAlloc(io, start_path, allocator);
    defer allocator.free(search_path);

    var current_path = try allocator.dupe(u8, search_path);
    defer allocator.free(current_path);

    while (true) {
        const manifest_path = try std.fs.path.join(allocator, &.{ current_path, "moonstone.toml" });
        defer allocator.free(manifest_path);

        if (std.Io.Dir.cwd().access(io, manifest_path, .{})) |_| {
            try enforceMoonstoneRequirement(allocator, io, manifest_path, moonstone_version.running);
            return .{ .path = try allocator.dupe(u8, current_path) };
        } else |err| {
            if (err != error.FileNotFound) return err;
        }

        const parent = std.fs.path.dirname(current_path) orelse break;
        if (std.mem.eql(u8, parent, current_path)) break;

        const next = try allocator.dupe(u8, parent);
        allocator.free(current_path);
        current_path = next;
    }

    return error.NotInsideMoonstoneProject;
}

pub fn enterRoot(allocator: std.mem.Allocator, io: std.Io, start_path: []const u8) !ProjectRoot {
    const root = try findRoot(allocator, io, start_path);
    errdefer root.deinit(allocator);
    try @import("../platform/fs.zig").setCurrentPath(io, root.path);
    return root;
}

/// Enforces the `[package].moonstone` requirement of the project at
/// `project_root`, if it has a manifest. For commands that locate a project
/// by its synced environment rather than through `findRoot`.
pub fn enforceMoonstoneRequirementAt(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8) !void {
    const manifest_path = try std.fs.path.join(allocator, &.{ project_root, "moonstone.toml" });
    defer allocator.free(manifest_path);
    return enforceMoonstoneRequirement(allocator, io, manifest_path, moonstone_version.running);
}

/// Every command that uses a project finds it here, so this is where a
/// project's `[package].moonstone` requirement is enforced: before the rest of
/// the manifest, which may use syntax this Moonstone does not know, is parsed.
fn enforceMoonstoneRequirement(allocator: std.mem.Allocator, io: std.Io, manifest_path: []const u8, running: []const u8) !void {
    const source = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| switch (err) {
        // The command's own manifest read reports an unreadable manifest.
        error.OutOfMemory => return err,
        else => return,
    };
    defer allocator.free(source);
    return checkManifestRequirement(allocator, source, running);
}

fn checkManifestRequirement(allocator: std.mem.Allocator, source: []const u8, running: []const u8) !void {
    const declared = moonstone_version.readProjectRequirement(allocator, source) catch |err| {
        if (err == error.InvalidMoonstoneRequirement) {
            error_context.setFmt(allocator, "moonstone.toml [package].moonstone must be a version requirement string, such as \">=0.11\".", .{});
        }
        return err;
    } orelse return;
    defer declared.deinit(allocator);

    const status = moonstone_version.checkRequirement(declared.requirement, running) catch |err| {
        if (err == error.InvalidMoonstoneRequirement) {
            error_context.setFmt(allocator, "moonstone.toml [package].moonstone = \"{s}\" is not a version requirement; use the dependency constraint syntax, such as \">=0.11\".", .{declared.requirement});
        }
        return err;
    };
    if (status == .satisfied) return;
    version_incompatibility.record(.{ .project = .{
        .project = declared.name,
        .requirement = declared.requirement,
        .running = running,
    } });
    return error.ProjectRequiresNewerMoonstone;
}

test "a project without a Moonstone requirement is accepted" {
    try checkManifestRequirement(std.testing.allocator,
        \\[package]
        \\name = "demo"
        \\
    , "0.11.7");
}

test "a satisfied Moonstone requirement is accepted" {
    try checkManifestRequirement(std.testing.allocator,
        \\[package]
        \\name = "demo"
        \\moonstone = ">=0.11"
        \\
    , "0.11.7");
}

test "an unsatisfied Moonstone requirement names the project and both versions" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.ProjectRequiresNewerMoonstone, checkManifestRequirement(allocator,
        \\[package]
        \\name = "demo"
        \\moonstone = ">=0.11"
        \\
        \\[some_future_table]
        \\key = "a newer Moonstone's syntax"
        \\
    , "0.7.1"));
    const recorded = version_incompatibility.take(allocator).?;
    defer recorded.deinit(allocator);
    try std.testing.expectEqualStrings("demo", recorded.project.project);
    try std.testing.expectEqualStrings(">=0.11", recorded.project.requirement);
    try std.testing.expectEqualStrings("0.7.1", recorded.project.running);
}

test "a malformed Moonstone requirement is rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkManifestRequirement(allocator,
        \\[package]
        \\name = "demo"
        \\moonstone = "soon"
        \\
    , "0.11.7"));
    const message = error_context.take(allocator).?;
    defer allocator.free(message);
    try std.testing.expect(std.mem.indexOf(u8, message, "\"soon\"") != null);
}
