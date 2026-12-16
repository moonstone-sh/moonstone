// SPDX-License-Identifier: Apache-2.0

//! The facts behind `error.ProjectRequiresNewerMoonstone` and
//! `error.LockfileRequiresNewerMoonstone`, kept until the CLI reports them.
//! Like `error_context`, the record outlives the error's unwinding; the
//! reporter takes it only for those two errors.

const std = @import("std");

pub const Incompatibility = union(enum) {
    /// `[package].moonstone` excludes the running Moonstone.
    project: struct {
        project: []const u8,
        requirement: []const u8,
        running: []const u8,
    },
    /// `moonstone.lock` was written by a later Moonstone and could not be read.
    lockfile: struct {
        generated_by: ?[]const u8,
        lockfile_version: ?i64,
        /// The error this Moonstone hit reading the lockfile.
        cause: []const u8,
        running: []const u8,
    },

    pub fn deinit(self: Incompatibility, allocator: std.mem.Allocator) void {
        switch (self) {
            .project => |p| {
                allocator.free(p.project);
                allocator.free(p.requirement);
                allocator.free(p.running);
            },
            .lockfile => |l| {
                if (l.generated_by) |text| allocator.free(text);
                allocator.free(l.cause);
                allocator.free(l.running);
            },
        }
    }

    fn clone(self: Incompatibility, allocator: std.mem.Allocator) !Incompatibility {
        switch (self) {
            .project => |p| {
                const project = try allocator.dupe(u8, p.project);
                errdefer allocator.free(project);
                const requirement = try allocator.dupe(u8, p.requirement);
                errdefer allocator.free(requirement);
                return .{ .project = .{ .project = project, .requirement = requirement, .running = try allocator.dupe(u8, p.running) } };
            },
            .lockfile => |l| {
                const generated_by = if (l.generated_by) |text| try allocator.dupe(u8, text) else null;
                errdefer if (generated_by) |text| allocator.free(text);
                const cause = try allocator.dupe(u8, l.cause);
                errdefer allocator.free(cause);
                return .{ .lockfile = .{ .generated_by = generated_by, .lockfile_version = l.lockfile_version, .cause = cause, .running = try allocator.dupe(u8, l.running) } };
            },
        }
    }
};

var pending: ?Incompatibility = null;

/// Records `incompatibility` (copied), replacing any earlier record.
pub fn record(incompatibility: Incompatibility) void {
    const owned = incompatibility.clone(std.heap.page_allocator) catch return;
    if (pending) |previous| previous.deinit(std.heap.page_allocator);
    pending = owned;
}

/// Returns the pending record, owned by `allocator`, and clears it.
pub fn take(allocator: std.mem.Allocator) ?Incompatibility {
    const current = pending orelse return null;
    pending = null;
    defer current.deinit(std.heap.page_allocator);
    return current.clone(allocator) catch null;
}

test "a record is taken once" {
    const allocator = std.testing.allocator;
    record(.{ .project = .{ .project = "demo", .requirement = ">=0.12", .running = "0.11.7" } });
    const taken = take(allocator).?;
    defer taken.deinit(allocator);
    try std.testing.expectEqualStrings("demo", taken.project.project);
    try std.testing.expect(take(allocator) == null);
}
