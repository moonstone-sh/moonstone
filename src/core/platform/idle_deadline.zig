// A deadline follows the last observed byte, not the start of an operation.
// Keep the result in the caller so a completion racing the timer never leaks
// an allocated response. The select owns only void notifications.
const std = @import("std");
const Io = std.Io;

pub const Activity = struct {
    last_ms: std.atomic.Value(i64),

    fn now(io: Io) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    pub fn touch(self: *Activity, io: Io) void {
        self.last_ms.store(now(io), .monotonic);
    }

    fn watch(self: *Activity, io: Io, timeout_ms: u32) void {
        while (true) {
            const remaining = self.last_ms.load(.monotonic) + timeout_ms - now(io);
            if (remaining <= 0) return;
            Io.sleep(io, Io.Duration.fromMilliseconds(remaining), .awake) catch return;
        }
    }
};

pub fn run(comptime T: type, io: Io, timeout_ms: u32, comptime work: anytype, args: anytype, timeout_error: anyerror) anyerror!T {
    const Result = anyerror!T;
    const Job = struct {
        fn execute(result: *Result, activity: *Activity, arguments: @TypeOf(args)) void {
            result.* = @call(.auto, work, .{activity} ++ arguments);
        }
    };
    const Event = union(enum) { done, timeout };
    var buffer: [2]Event = undefined;
    var select = Io.Select(Event).init(io, &buffer);
    var activity = Activity{ .last_ms = .init(Activity.now(io)) };
    var result: Result = error.Canceled;
    try select.concurrent(.timeout, Activity.watch, .{ &activity, io, timeout_ms });
    errdefer select.cancelDiscard();
    try select.concurrent(.done, Job.execute, .{ &result, &activity, args });
    const event = select.await() catch null;
    select.cancelDiscard();
    // A successfully completed response belongs to the caller even if its
    // notification raced cancellation. Otherwise preserve the reason.
    if (result) |value| return value else |err| {
        if (event == null) return error.Canceled;
        if (event.? == .timeout) return timeout_error;
        return err;
    }
}
