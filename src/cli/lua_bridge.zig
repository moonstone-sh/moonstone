// Private, non-executable wire protocol shared with moonstone.transport.
// Only hex arguments cross the shell. The child receives literal argv.
const std = @import("std");
const Writer = std.Io.Writer;

fn string(w: *Writer, bytes: []const u8, binary: bool) !void {
    if (binary) {
        try w.print("b{d}:", .{bytes.len});
        return w.writeAll(bytes);
    }
    try w.print("s{d}:{x}", .{ bytes.len, bytes });
}

fn write(w: *Writer, v: std.json.Value, depth: usize, binary: bool) !void {
    if (depth > 128) return error.ResponseTooDeep;
    switch (v) {
        .null => try w.writeByte('n'),
        .bool => |b| try w.writeByte(if (b) 't' else 'f'),
        .integer => |i| try w.print("d{d}:", .{i}),
        .float => |f| try w.print("d{d}:", .{f}),
        .number_string, .string => |s| try string(w, s, binary),
        .array => |a| {
            try w.print("a{d}:", .{a.items.len});
            for (a.items) |item| try write(w, item, depth + 1, binary);
        },
        .object => |o| {
            try w.print("o{d}:", .{o.count()});
            var it = o.iterator();
            while (it.next()) |entry| {
                try string(w, entry.key_ptr.*, binary);
                try write(w, entry.value_ptr.*, depth + 1, binary);
            }
        },
    }
}

pub fn run(a: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, args: []const []const u8, w: *Writer) !void {
    if (args.len < 3) return error.InvalidArguments;
    // Older generated transports and Windows text pipes require hex. This
    // private opt-in belongs only to this hop, never to the executed program.
    const binary = @import("builtin").os.tag != .windows and
        std.mem.eql(u8, env.get("MOONSTONE_LUA_BINARY") orelse "", "1");
    _ = env.swapRemove("MOONSTONE_LUA_BINARY");
    const depth = std.fmt.parseInt(u8, env.get("MOONSTONE_LUA_DEPTH") orelse "0", 10) catch 0;
    if (depth >= 12) return error.RecursionLimit;
    try env.put("MOONSTONE_LUA_DEPTH", try std.fmt.allocPrint(a, "{d}", .{depth + 1}));
    const argv = try a.alloc([]const u8, args.len + 1);
    argv[0] = try std.process.executablePathAlloc(io, a);
    argv[1] = "-C";
    for (args[1..], argv[2..]) |arg, *out| {
        if (arg.len == 0 or arg[0] != 'x') return error.InvalidArguments;
        out.* = try std.fmt.hexToBytes(try a.alloc(u8, arg.len / 2), arg[1..]);
        if (std.mem.indexOfScalar(u8, out.*, 0) != null) return error.InvalidArguments;
    }
    if (!std.mem.eql(u8, argv[2], ".")) _ = env.swapRemove("MOONSTONE_TARGET");
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
    });
    try w.print("d{d}:", .{if (result.term == .exited) result.term.exited else @as(u8, 1)});
    try string(w, result.stdout, binary);
    try string(w, result.stderr, binary);
    if (std.mem.eql(u8, args[0], "json")) {
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const value = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
                try w.writeByte('!');
                return;
            };
            try write(w, value, 0, binary);
        }
    }
    try w.writeByte('.');
}
