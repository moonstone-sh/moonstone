const std = @import("std");

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    env: *std.process.Environ.Map,
    command_events: ?@import("commands/ndjson.zig").Emitter = null,
    cancellation: ?*const std.atomic.Value(bool) = null,
    published_count: usize = 0,
    sync_stage: []const u8 = "startup",

    working_directory: ?[]const u8 = null,
    root: ?*const @import("router.zig").CommandNode = null,
    error_detail: ?@import("commands/command.zig").CliErrorDetail = null,
    all_args: []const []const u8 = &.{},

    pub fn events(self: *Context, command: []const u8) *@import("commands/ndjson.zig").Emitter {
        if (self.command_events == null) self.command_events = @import("commands/ndjson.zig").Emitter.init(self.allocator, self.stdout, command);
        return &self.command_events.?;
    }

    pub fn checkCancellation(self: *const Context) !void {
        if (self.cancellation) |flag| if (flag.load(.acquire)) return error.Cancelled;
        try std.Io.checkCancel(self.io);
    }

    pub fn recordPublication(self: *Context) void {
        self.published_count += 1;
        self.sync_stage = "published";
    }
};
