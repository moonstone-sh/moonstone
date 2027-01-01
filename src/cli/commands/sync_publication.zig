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
    if (@import("builtin").os.tag == .windows) return acquireWindows(root);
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

// Wine does not implement the NtLockFile mode used by Zig 0.16. Denying
// sharing on the writer handle serializes opens atomically on Windows and
// Wine. OPEN_IF preserves an existing marker and closing the handle (also on
// process death) releases the lock. Resolve relative to the caller's root.
fn acquireWindows(root: Dir) !Io.File {
    const w = std.os.windows;
    const name = std.unicode.utf8ToUtf16LeStringLiteral(".moonstone\\sync.writer");
    var handle: w.HANDLE = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .WRITE = true } },
        &.{ .RootDirectory = root.handle, .ObjectName = @constCast(&w.UNICODE_STRING.init(name)) },
        &status,
        null,
        .{ .NORMAL = true },
        .{}, // no FILE_SHARE_READ, WRITE or DELETE
        .OPEN_IF,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .SHARING_VIOLATION, .DELETE_PENDING => return error.ProjectSyncBusy,
        .ACCESS_DENIED => return error.AccessDenied,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .NOT_A_DIRECTORY => return error.NotDir,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .DISK_FULL => return error.NoSpaceLeft,
        .CANCELLED => return error.Canceled,
        else => |err| return w.unexpectedStatus(err),
    }
}

fn exists(root: Dir, io: Io, path: []const u8) !bool {
    _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn presentAs(root: Dir, io: Io, path: []const u8, kind: Io.File.Kind) !bool {
    const stat = root.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != kind) return error.InvalidSyncJournal;
    return true;
}

pub fn needsRecovery(root: Dir, io: Io) !bool {
    if (!try presentAs(root, io, transaction, .directory)) return false;
    return try presentAs(root, io, journal, .file) or try presentAs(root, io, previous, .directory);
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

fn fingerprint(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

// The old environment may not exist on first sync. Record that fact before
// moving anything, so losing a staged directory cannot turn an old live
// environment into a rollback victim. A missing next.lock alone is not proof
// that it was promoted.
const Journal = struct {
    had_env: bool,
    next_hash: ?[64]u8,

    fn save(self: Journal, root: Dir, io: Io) !void {
        var buffer: [67]u8 = undefined;
        buffer[0..3].* = if (self.had_env) "1:1".* else "1:0".*;
        if (self.next_hash) |hash| buffer[3..].* = hash;
        try write(root, io, journal, if (self.next_hash == null) buffer[0..3] else &buffer);
    }

    fn parse(bytes: []const u8) !Journal {
        if (bytes.len != 3 and bytes.len != 67) return error.InvalidSyncJournal;
        if (!std.mem.eql(u8, bytes[0..2], "1:") or (bytes[2] != '0' and bytes[2] != '1'))
            return error.InvalidSyncJournal;
        for (bytes[3..]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidSyncJournal;
        return .{ .had_env = bytes[2] == '1', .next_hash = if (bytes.len == 67) bytes[3..][0..64].* else null };
    }
};

pub fn recover(root: Dir, io: Io, allocator: Allocator) !Recovery {
    if (!try presentAs(root, io, transaction, .directory)) return .none;
    const backup = try presentAs(root, io, previous, .directory);
    if (!try presentAs(root, io, journal, .file)) {
        // The previous generation is never scratch space. Do not sweep an
        // orphaned backup even if the journal was removed out of band.
        if (backup) return error.InvalidSyncJournal;
        try root.deleteTree(io, transaction);
        return .discarded;
    }
    const bytes = root.readFileAlloc(io, journal, allocator, .limited(68)) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidSyncJournal,
        else => return err,
    };
    defer allocator.free(bytes);
    const record = try Journal.parse(bytes);
    const candidate = try presentAs(root, io, staged, .directory);
    const projected = try presentAs(root, io, live, .directory);
    const lock_pending = try presentAs(root, io, pending, .file);
    if ((!record.had_env and backup) or (record.next_hash == null and lock_pending))
        return error.InvalidSyncJournal;

    const committed = if (record.next_hash != null) !lock_pending else !candidate;
    if (committed) {
        if (candidate or !projected) return error.InvalidSyncJournal;
        if (record.next_hash) |expected| {
            if (!try presentAs(root, io, lock_path, .file)) return error.InvalidSyncJournal;
            const current = (try readLock(root, io, allocator)) orelse return error.InvalidSyncJournal;
            defer allocator.free(current);
            if (!std.mem.eql(u8, &expected, &fingerprint(current))) return error.InvalidSyncJournal;
        }
        // Keep the journal through deletion of the backup. A crash during
        // recursive cleanup must be distinguishable from a lost journal.
        if (backup) try root.deleteTree(io, previous);
    } else {
        // Before promotion, the original is either live or parked. After
        // promotion it must be parked. Check this before the first rename.
        if (candidate) {
            if (backup and projected or (backup or projected) != record.had_env)
                return error.InvalidSyncJournal;
        } else {
            if (!projected or backup != record.had_env) return error.InvalidSyncJournal;
            try root.rename(live, root, staged, io);
        }
        if (backup) try root.rename(previous, root, live, io);
    }
    try root.deleteFile(io, journal);
    try root.deleteTree(io, transaction);
    return if (committed) .committed else .rolled_back;
}

pub fn publish(root: Dir, io: Io, project_env: bool, replacement: ?[]const u8) !void {
    if (project_env) {
        if (!try presentAs(root, io, staged, .directory)) return error.InvalidStagedEnvironment;
        const record: Journal = .{
            .had_env = try presentAs(root, io, live, .directory),
            .next_hash = if (replacement) |bytes| fingerprint(bytes) else null,
        };
        try record.save(root, io);
        if (record.had_env) try root.rename(live, root, previous, io);
        try root.rename(staged, root, live, io);
    }
    // Foreign sync only publishes the lock. On host locked replay the env
    // promotion above was the commit point and no lock bytes are rewritten.
    if (replacement != null) try root.rename(pending, root, lock_path, io);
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
                try publish(root, io, false, "initial");
                _ = try recover(root, io, allocator);
                if (had_env) try root.createDirPath(io, live ++ "/old");
                try prepare(root, io, if (replace_lock) "replacement" else null);
                try root.createDirPath(io, staged ++ "/new");
                if (stop >= 1) try (Journal{ .had_env = had_env, .next_hash = if (replace_lock) fingerprint("replacement") else null }).save(root, io);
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
    try publish(root, io, false, "foreign");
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
    if (publish(root, io, true, "candidate")) |_| return error.UnexpectedCommit else |_| {}
    try std.testing.expect(try exists(root, io, live ++ "/new"));
    try std.testing.expectEqual(Recovery.rolled_back, try recover(root, io, allocator));
    try std.testing.expect(try exists(root, io, live ++ "/old"));
    try std.testing.expect(try exists(root, io, lock_path ++ "/obstacle"));
}

test "missing pending file cannot falsely prove the lock was committed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |had_env| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = tmp.dir;
        try write(root, io, lock_path, "old");
        try prepare(root, io, "candidate");
        try root.createDirPath(io, staged ++ "/new");
        if (had_env) try root.createDirPath(io, live ++ "/old");
        try (Journal{ .had_env = had_env, .next_hash = fingerprint("candidate") }).save(root, io);
        if (had_env) try root.rename(live, root, previous, io);
        try root.rename(staged, root, live, io);
        try root.deleteFile(io, pending);
        try std.testing.expectError(error.InvalidSyncJournal, recover(root, io, allocator));
        try std.testing.expect(try needsRecovery(root, io));
        try std.testing.expectEqual(had_env, try exists(root, io, previous ++ "/old"));
        try std.testing.expect(try exists(root, io, live ++ "/new"));
        const current = (try readLock(root, io, allocator)).?;
        defer allocator.free(current);
        try std.testing.expectEqualStrings("old", current);
    }
}

test "orphaned backup and malformed journal are retained for inspection" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir;
    try root.createDirPath(io, previous ++ "/old");
    try std.testing.expect(try needsRecovery(root, io));
    try std.testing.expectError(error.InvalidSyncJournal, recover(root, io, allocator));
    for ([_][]const u8{ "", "1:2", "1:1bad", "1:0" ++ "z" ** 64, "x" ** 120 }) |malformed| {
        try write(root, io, journal, malformed);
        try std.testing.expectError(error.InvalidSyncJournal, recover(root, io, allocator));
        try std.testing.expect(try exists(root, io, previous ++ "/old"));
    }
}

test "missing stage cannot cause recovery to remove an untouched live environment" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir;
    try root.createDirPath(io, live ++ "/old");
    try prepare(root, io, "candidate");
    try (Journal{ .had_env = true, .next_hash = fingerprint("candidate") }).save(root, io);
    try std.testing.expectError(error.InvalidSyncJournal, recover(root, io, std.testing.allocator));
    try std.testing.expect(try exists(root, io, live ++ "/old"));
    try std.testing.expect(try exists(root, io, pending));
}

test "first sync, locked replay, and repeated cleanup leave no transaction" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir;
    const contents = "version = 3\n";
    for ([_]?[]const u8{ contents, null }) |replacement| {
        try prepare(root, io, replacement);
        try root.createDirPath(io, staged ++ "/bin");
        try publish(root, io, true, replacement);
        try std.testing.expect(try needsRecovery(root, io));
        try std.testing.expectEqual(Recovery.committed, try recover(root, io, allocator));
        try std.testing.expectEqual(Recovery.none, try recover(root, io, allocator));
        try std.testing.expect(!try exists(root, io, transaction));
        try std.testing.expect(try exists(root, io, live ++ "/bin"));
        const lock = (try readLock(root, io, allocator)).?;
        defer allocator.free(lock);
        try std.testing.expectEqualStrings(contents, lock);
    }
}
