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

    try publication.prepare(root, io, "old");
    try root.createDirPath(io, publication.staged ++ "/old");
    try publication.publish(root, io, true, true);
    _ = try publication.recover(root, io, allocator);
    try publication.prepare(root, io, "new");
    try root.createDirPath(io, publication.staged ++ "/new");
    original = io.vtable;
    var hooked = original.*;
    hooked.dirRename = fault;
    var faulty_io = io;
    faulty_io.vtable = &hooked;
    remaining = boundary;
    no_space = std.mem.eql(u8, args[1], "full");
    publication.publish(root, faulty_io, true, true) catch |err| {
        if (no_space and err == error.NoSpaceLeft) return;
        return err;
    };
    return error.FaultNotTriggered;
}
