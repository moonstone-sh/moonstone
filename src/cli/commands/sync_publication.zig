// One publisher per project. Readers still use .moonstone/env. The old
// generation is retained until the final rename commits the new pair.
const std = @import("std");
const Dir = std.Io.Dir;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const transaction = ".moonstone/sync-stage";
pub const staged = transaction ++ "/env";
const previous = transaction ++ "/previous";
const pending = transaction ++ "/next.lock";
const journal = transaction ++ "/prepared";
const live = ".moonstone/env";
const lock_path = "moonstone.lock";

pub const Recovery = enum { none, discarded, rolled_back, committed };

pub fn acquire(root: Dir, io: Io) !Io.File {
    try root.createDirPath(io, ".moonstone");
    // A nonblocking lock also prevents recursive sync from deadlocking a build.
    return root.createFile(io, ".moonstone/sync.writer", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => error.ProjectSyncBusy,
        else => err,
    };
}

fn exists(root: Dir, io: Io, path: []const u8) !bool {
    _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn needsRecovery(root: Dir, io: Io) !bool {
    return exists(root, io, journal);
}

pub fn readLock(root: Dir, io: Io, allocator: Allocator) !?[]u8 {
    return root.readFileAlloc(io, lock_path, allocator, .limited(10 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn verifyInputs(root: Dir, io: Io, allocator: Allocator, manifest: []const u8, lock: ?[]const u8) !void {
    const now = try root.readFileAlloc(io, "moonstone.toml", allocator, .limited(1024 * 1024));
    defer allocator.free(now);
    if (!std.mem.eql(u8, manifest, now)) return error.ProjectChangedDuringSync;
    const current = try readLock(root, io, allocator);
    defer if (current) |bytes| allocator.free(bytes);
    if ((lock == null) != (current == null)) return error.ProjectChangedDuringSync;
    if (lock) |bytes| if (!std.mem.eql(u8, bytes, current.?)) return error.ProjectChangedDuringSync;
}

fn write(root: Dir, io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try root.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

pub fn prepare(root: Dir, io: Io, bytes: ?[]const u8) !void {
    try root.createDirPath(io, transaction);
    if (bytes) |data| try write(root, io, pending, data);
}

// If publication was interrupted before the commit rename, put the old
// projection back. Every rollback rename is restartable. Never discard the
// previous generation until the journal has been interpreted successfully.
pub fn recover(root: Dir, io: Io, allocator: Allocator) !Recovery {
    if (!try exists(root, io, transaction)) return .none;
    if ((try root.statFile(io, transaction, .{ .follow_symlinks = false })).kind != .directory)
        return error.InvalidSyncJournal;
    var result: Recovery = .discarded;
    if (try needsRecovery(root, io)) {
        const mode = try root.readFileAlloc(io, journal, allocator, .limited(32));
        defer allocator.free(mode);
        const with_lock = std.mem.eql(u8, mode, "env+lock");
        if (!with_lock and !std.mem.eql(u8, mode, "env")) return error.InvalidSyncJournal;
        const uncommitted = try exists(root, io, if (with_lock) pending else staged);
        if (uncommitted) {
            if (!try exists(root, io, staged)) try root.rename(live, root, staged, io);
            if (try exists(root, io, previous)) {
                if (try exists(root, io, live)) return error.InvalidSyncJournal;
                try root.rename(previous, root, live, io);
            }
            result = .rolled_back;
        } else {
            if (!try exists(root, io, live)) return error.InvalidSyncJournal;
            result = .committed;
        }
        try root.deleteFile(io, journal);
    }
    try root.deleteTree(io, transaction);
    return result;
}

pub fn publish(root: Dir, io: Io, project_env: bool, replace_lock: bool) !void {
    if (project_env) {
        try write(root, io, journal, if (replace_lock) "env+lock" else "env");
        if (try exists(root, io, live)) try root.rename(live, root, previous, io);
        try root.rename(staged, root, live, io);
    }
    // Foreign sync only publishes the lock. On host locked replay the env
    // promotion above was the commit point and no lock bytes are rewritten.
    if (replace_lock) try root.rename(pending, root, lock_path, io);
}

test "interrupted publication recovers a complete generation at every rename boundary" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |had_env| {
        for ([_]bool{ false, true }) |replace_lock| {
            // Recreate the persistent filesystem state surviving process death.
            // No error cleanup runs between the last operation and recovery.
            for (0..5) |stop| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                const root = tmp.dir;
                try prepare(root, io, "initial");
                try publish(root, io, false, true);
                _ = try recover(root, io, allocator);
                if (had_env) try root.createDirPath(io, live ++ "/old");
                try prepare(root, io, if (replace_lock) "replacement" else null);
                try root.createDirPath(io, staged ++ "/new");
                if (stop >= 1) try write(root, io, journal, if (replace_lock) "env+lock" else "env");
                if (stop >= 2 and had_env) try root.rename(live, root, previous, io);
                if (stop >= 3) try root.rename(staged, root, live, io);
                if (stop >= 4 and replace_lock) try root.rename(pending, root, lock_path, io);
                const committed = stop >= @as(usize, if (replace_lock) 4 else 3);
                const result = try recover(root, io, allocator);
                try std.testing.expectEqual(if (committed) Recovery.committed else if (stop == 0) Recovery.discarded else Recovery.rolled_back, result);
                try std.testing.expectEqual(Recovery.none, try recover(root, io, allocator));
                try std.testing.expectEqual(had_env and !committed, try exists(root, io, live ++ "/old"));
                try std.testing.expectEqual(committed, try exists(root, io, live ++ "/new"));
                const lock = (try readLock(root, io, allocator)).?;
                defer allocator.free(lock);
                try std.testing.expectEqualStrings(if (replace_lock and committed) "replacement" else "initial", lock);
            }
        }
    }
}

test "publication rejects concurrent writer and revisions changed during resolution" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir;
    const guard = try acquire(root, io);
    defer guard.close(io);
    try std.testing.expectError(error.ProjectSyncBusy, acquire(root, io));
    try write(root, io, "moonstone.toml", "manifest");
    try verifyInputs(root, io, allocator, "manifest", null);
    try std.testing.expectError(error.ProjectChangedDuringSync, verifyInputs(root, io, allocator, "stale", null));
    try prepare(root, io, "foreign");
    try publish(root, io, false, true);
    try std.testing.expectError(error.ProjectChangedDuringSync, verifyInputs(root, io, allocator, "manifest", null));
    try std.testing.expectError(error.ProjectChangedDuringSync, verifyInputs(root, io, allocator, "manifest", "stale"));
}

test "failed lock replacement rolls back an already promoted environment" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir;
    try root.createDirPath(io, live ++ "/old");
    try prepare(root, io, "candidate");
    try root.createDirPath(io, staged ++ "/new");
    // A non-empty directory at the destination forces the final rename to fail.
    try root.createDirPath(io, lock_path ++ "/obstacle");
    if (publish(root, io, true, true)) |_| return error.UnexpectedCommit else |_| {}
    try std.testing.expect(try exists(root, io, live ++ "/new"));
    try std.testing.expectEqual(Recovery.rolled_back, try recover(root, io, allocator));
    try std.testing.expect(try exists(root, io, live ++ "/old"));
    try std.testing.expect(try exists(root, io, lock_path ++ "/obstacle"));
}
