// SPDX-License-Identifier: Apache-2.0

//! Which Moonstone a project or a lockfile needs.
//!
//! A project states the Moonstone versions it supports in
//! `[package].moonstone`, a version requirement in the dependency constraint
//! syntax (e.g. `">=0.11"`). A lockfile records the Moonstone that wrote it in
//! `generated_by`. Both let a Moonstone that is too old say so, instead of
//! failing later with an unrelated parse or hash error.

const std = @import("std");
const toml = @import("toml");
const build_options = @import("build_options");
const semver = @import("semver.zig");

/// The version of the running Moonstone.
pub const running: []const u8 = build_options.version;

pub const Check = enum { satisfied, unsatisfied };

/// Checks `version` against a `[package].moonstone` requirement.
/// An empty or unparsable requirement is `error.InvalidMoonstoneRequirement`.
pub fn checkRequirement(requirement: []const u8, version: []const u8) !Check {
    const trimmed = std.mem.trim(u8, requirement, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidMoonstoneRequirement;
    const parsed_version = semver.Version.parse(version) catch return error.InvalidMoonstoneVersion;
    var buffer: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const range = semver.VersionRange.parse(fba.allocator(), trimmed) catch return error.InvalidMoonstoneRequirement;
    return if (range.contains(parsed_version)) .satisfied else .unsatisfied;
}

pub fn validateRequirement(requirement: []const u8) !void {
    _ = try checkRequirement(requirement, "0.0.0");
}

/// Whether `written_by` names a later Moonstone than `version`. Unparsable
/// input is never newer: the caller then reports the original error.
pub fn isNewer(written_by: []const u8, version: []const u8) bool {
    const writer = semver.Version.parse(written_by) catch return false;
    const reader = semver.Version.parse(version) catch return false;
    return writer.compare(reader) > 0;
}

pub const ProjectRequirement = struct {
    name: []const u8,
    requirement: []const u8,

    pub fn deinit(self: ProjectRequirement, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.requirement);
    }
};

/// Reads only `[package].name` and `[package].moonstone` from a manifest, so
/// the requirement can be checked before the rest of the manifest, which a
/// newer Moonstone may have written with syntax this one does not know, is
/// parsed. Returns null when the manifest declares no requirement or is not
/// readable TOML (the full parse then reports the problem).
pub fn readProjectRequirement(allocator: std.mem.Allocator, manifest_source: []const u8) !?ProjectRequirement {
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    var parsed = parser.parseString(manifest_source) catch return null;
    defer parsed.deinit();

    const package = parsed.value.get("package") orelse return null;
    if (package != .table) return null;
    const requirement = package.table.get("moonstone") orelse return null;
    if (requirement != .string) return error.InvalidMoonstoneRequirement;
    const name = if (package.table.get("name")) |value| switch (value) {
        .string => |text| text,
        else => "",
    } else "";

    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    return .{ .name = owned_name, .requirement = try allocator.dupe(u8, requirement.string) };
}

pub const LockfileHeader = struct {
    lockfile_version: ?i64 = null,
    generated_by: ?[]const u8 = null,

    pub fn deinit(self: LockfileHeader, allocator: std.mem.Allocator) void {
        if (self.generated_by) |text| allocator.free(text);
    }
};

/// Reads `lockfile_version` and `generated_by` without interpreting the rest
/// of the lockfile. Returns null when the content is not readable TOML.
pub fn readLockfileHeader(allocator: std.mem.Allocator, content: []const u8) !?LockfileHeader {
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    var parsed = parser.parseString(content) catch return null;
    defer parsed.deinit();

    var header = LockfileHeader{};
    if (parsed.value.get("lockfile_version")) |value| {
        if (value == .integer) header.lockfile_version = value.integer;
    }
    if (parsed.value.get("generated_by")) |value| {
        if (value == .string) header.generated_by = try allocator.dupe(u8, value.string);
    }
    return header;
}

test "requirement satisfied" {
    try std.testing.expectEqual(Check.satisfied, try checkRequirement(">=0.11", "0.11.7"));
    try std.testing.expectEqual(Check.satisfied, try checkRequirement(">=0.11.7", "0.11.7"));
    try std.testing.expectEqual(Check.satisfied, try checkRequirement(">=0.11, <0.13", "0.12.0"));
    try std.testing.expectEqual(Check.satisfied, try checkRequirement("^0.11", "0.11.9"));
    try std.testing.expectEqual(Check.satisfied, try checkRequirement("*", "0.1.0"));
}

test "requirement unsatisfied" {
    try std.testing.expectEqual(Check.unsatisfied, try checkRequirement(">=0.11", "0.7.1"));
    try std.testing.expectEqual(Check.unsatisfied, try checkRequirement(">=0.11.8", "0.11.7"));
    try std.testing.expectEqual(Check.unsatisfied, try checkRequirement(">=0.11, <0.12", "0.12.0"));
}

test "requirement malformed" {
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkRequirement("", "0.11.7"));
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkRequirement("   ", "0.11.7"));
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkRequirement("latest", "0.11.7"));
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkRequirement(">=", "0.11.7"));
    try std.testing.expectError(error.InvalidMoonstoneRequirement, checkRequirement(">=0.x", "0.11.7"));
    try std.testing.expectError(error.InvalidMoonstoneRequirement, validateRequirement("eleven"));
    try validateRequirement(">=0.11");
}

test "requirement read from a manifest" {
    const allocator = std.testing.allocator;
    const declared = (try readProjectRequirement(allocator,
        \\manifest_version = 2
        \\[package]
        \\name = "demo"
        \\version = "0.1.0"
        \\kind = "script"
        \\moonstone = ">=0.11"
        \\
    )).?;
    defer declared.deinit(allocator);
    try std.testing.expectEqualStrings("demo", declared.name);
    try std.testing.expectEqualStrings(">=0.11", declared.requirement);
}

test "requirement absent from a manifest" {
    const allocator = std.testing.allocator;
    try std.testing.expect((try readProjectRequirement(allocator,
        \\[package]
        \\name = "demo"
        \\version = "0.1.0"
        \\kind = "script"
        \\
    )) == null);
    // Unreadable TOML is left to the full manifest parse to report.
    try std.testing.expect((try readProjectRequirement(allocator, "[package\nname =")) == null);
}

test "requirement of the wrong type is malformed" {
    try std.testing.expectError(error.InvalidMoonstoneRequirement, readProjectRequirement(std.testing.allocator,
        \\[package]
        \\name = "demo"
        \\moonstone = 11
        \\
    ));
}

test "a later writer is newer" {
    try std.testing.expect(isNewer("0.12.0", "0.11.7"));
    try std.testing.expect(isNewer("0.11.8", "0.11.7"));
    try std.testing.expect(!isNewer("0.11.7", "0.11.7"));
    try std.testing.expect(!isNewer("0.7.1", "0.11.7"));
    try std.testing.expect(!isNewer("unknown", "0.11.7"));
}

test "lockfile header is read without the body" {
    const allocator = std.testing.allocator;
    const header = (try readLockfileHeader(allocator,
        \\lockfile_version = 4
        \\generated_by = "0.13.0"
        \\
        \\[[something_new]]
        \\name = "x"
        \\
    )).?;
    defer header.deinit(allocator);
    try std.testing.expectEqual(@as(?i64, 4), header.lockfile_version);
    try std.testing.expectEqualStrings("0.13.0", header.generated_by.?);
}
