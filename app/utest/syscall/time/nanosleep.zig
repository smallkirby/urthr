test "fails with EINVAL when tv_nsec is out of range" {
    const req: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_s };
    const ret = linux.nanosleep(&req, null);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "sleeps for the requested relative duration" {
    const req: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    var rem: linux.timespec = .{ .sec = -1, .nsec = 0 };
    const ret = linux.nanosleep(&req, &rem);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(i64, 0), rem.sec);
    try testing.expectEqual(@as(u32, 0), rem.nsec);
}

test "fails with EINTR and reports the remaining time when signaled" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            handler_called = false;
            const sender = try signalParentLater(markSignaled);

            const req: linux.timespec = .{ .sec = 5, .nsec = 0 };
            var rem: linux.timespec = .{ .sec = -1, .nsec = 0 };
            const ret = linux.nanosleep(&req, &rem);
            try testing.expectEqual(.INTR, linux.errno(ret));
            try testing.expect(handler_called);
            try testing.expect(rem.sec >= 0 and rem.sec < 5);
            try testing.expect(rem.sec > 0 or rem.nsec > 0);

            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "not restarted even signaled with handler with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            handler_called = false;

            const sa: linux.Sigaction = .{
                .handler = .{ .handler = markSignaled },
                .mask = linux.sigemptyset(),
                .flags = linux.SA.RESTART,
            };
            try testing.expectEqual(.SUCCESS, linux.errno(
                linux.sigaction(.USR1, &sa, null),
            ));

            const parent = linux.getpid();
            const sender = linux.fork();
            if (sender == 0) {
                utest.sleepMs(50);
                _ = linux.kill(parent, .USR1);
                linux.exit_group(0);
            }

            const req: linux.timespec = .{ .sec = 5, .nsec = 0 };
            try testing.expectEqual(.INTR, linux.errno(
                linux.nanosleep(&req, null),
            ));

            try testing.expect(handler_called);
            try utest.expectWaitChild(@intCast(sender), 0);
        }
    });
}

test "not interrupted by an ignored signal" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const sender = try signalParentLater(linux.SIG.IGN);

            const req: linux.timespec = .{
                .sec = 0,
                .nsec = 200 * std.time.ns_per_ms,
            };
            try testing.expectEqual(.SUCCESS, linux.errno(
                linux.nanosleep(&req, null),
            ));

            try utest.expectWaitChild(sender, 0);
        }
    });
}

// =============================================================
// Helpers
// =============================================================

/// Whether signal handler is called.
var handler_called = false;

fn markSignaled(_: linux.SIG) callconv(.c) void {
    handler_called = true;
}

/// Set the SIGUSR1 handler and spawn a child that sends the signal to the caller.
///
/// Returns the TID of the spawned child.
fn signalParentLater(handler: ?linux.Sigaction.handler_fn) !linux.pid_t {
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.sigaction(.USR1, &sa, null),
    ));

    const parent = linux.getpid();
    const ret = linux.fork();
    if (ret == 0) {
        utest.sleepMs(50);
        _ = linux.kill(parent, .USR1);
        linux.exit_group(0);
    }

    return @intCast(ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
