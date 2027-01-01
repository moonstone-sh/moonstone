// Test-only process. Hook the real publication module's filesystem calls,
// never the production CLI or the user's environment.
const std = @import("std");
const publication = @import("publication");
const Dir = std.Io.Dir;

var original: *const std.Io.VTable = undefined;
var boundary: usize = 0;
var remaining: usize = 0;
var no_space = false;

fn fault(data: ?*anyopaque, from: Dir, src: []const u8, to: Dir, dest: []const u8) Dir.RenameError!void {
    remaining -= 1;
    if (remaining == 0 and no_space) return error.NoSpaceLeft;
    try original.dirRename(data, from, src, to, dest);
    if (remaining == 0) std.posix.raise(.KILL) catch unreachable;
}

fn deleteFileFault(data: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteFileError!void {
    try original.dirDeleteFile(data, dir, path);
    if (std.mem.eql(u8, path, ".moonstone/sync-stage/prepared")) std.posix.raise(.KILL) catch unreachable;
}

fn deleteDirFault(data: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteDirError!void {
    try original.dirDeleteDir(data, dir, path);
    if (std.mem.eql(u8, path, ".moonstone/sync-stage/previous")) std.posix.raise(.KILL) catch unreachable;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) return error.InvalidArguments;
    const root = Dir.cwd();
    const io = init.io;
    // Only operate inside the disposable test directory created by the runner.
    try root.access(io, ".sync-fault-fixture", .{});
    const writer = try publication.acquire(root, io);
    defer writer.close(io);
    boundary = try std.fmt.parseInt(usize, args[2], 10);
    if (std.mem.eql(u8, args[1], "recover")) {
        _ = try publication.recover(root, io, allocator);
        const bytes = (try publication.readLock(root, io, allocator)) orelse return error.MissingLock;
        const committed = boundary == 4;
        if (!std.mem.eql(u8, bytes, if (committed) "new" else "old")) return error.IncorrectLock;
        try root.access(io, if (committed) ".moonstone/env/new" else ".moonstone/env/old", .{});
        if (try publication.recover(root, io, allocator) != .none) return error.IncompleteCleanup;
        return;
    }

    original = io.vtable;
    var hooked = original.*;
    hooked.dirRename = fault;
    var faulty_io = io;
    faulty_io.vtable = &hooked;
    remaining = boundary;
    no_space = std.mem.eql(u8, args[1], "full");
    if (std.mem.eql(u8, args[1], "interrupt-recovery")) {
        // 1 and 2 interrupt rollback renames. 3 and 4 kill after removing
        // the retired generation and the journal, respectively.
        if (boundary == 3) hooked.dirDeleteDir = deleteDirFault;
        if (boundary == 4) hooked.dirDeleteFile = deleteFileFault;
        _ = try publication.recover(root, faulty_io, allocator);
        return error.FaultNotTriggered;
    }
    try publication.prepare(root, io, "old");
    try root.createDirPath(io, publication.staged ++ "/old");
    try publication.publish(root, io, true, "old");
    _ = try publication.recover(root, io, allocator);
    try publication.prepare(root, io, "new");
    try root.createDirPath(io, publication.staged ++ "/new");
    publication.publish(root, faulty_io, true, "new") catch |err| {
        if (no_space and err == error.NoSpaceLeft) return;
        return err;
    };
    return error.FaultNotTriggered;
}
