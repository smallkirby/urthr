test "fails with EINVAL for an invalid clock ID" {
    const ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = time.clockSetTime(time.CLOCK_INVALID, &ts);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "fails with EINVAL for CLOCK_MONOTONIC" {
    var ts: linux.timespec = undefined;
    _ = time.clockGetTime(time.CLOCK_MONOTONIC, &ts);
    const ret = time.clockSetTime(time.CLOCK_MONOTONIC, &ts);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "fails with EINVAL when tv_nsec is out of range" {
    var ts: linux.timespec = undefined;
    _ = time.clockGetTime(time.CLOCK_REALTIME, &ts);
    ts.nsec = std.time.ns_per_s;
    const ret = time.clockSetTime(time.CLOCK_REALTIME, &ts);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "fails with EINVAL for a time earlier than the monotonic clock" {
    const ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = time.clockSetTime(time.CLOCK_REALTIME, &ts);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "fails with EFAULT for an unmapped buffer" {
    const ret = time.clockSetTime(time.CLOCK_REALTIME, @ptrFromInt(0xDEAD0000));
    try testing.expectEqual(.FAULT, linux.errno(ret));
}

test "fails with EPERM for an unprivileged process" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            try testing.expectEqual(0, linux.setuid(1000));

            var ts: linux.timespec = undefined;
            _ = time.clockGetTime(time.CLOCK_REALTIME, &ts);
            const ret = time.clockSetTime(time.CLOCK_REALTIME, &ts);
            try testing.expectEqual(.PERM, linux.errno(ret));
        }
    });
}

test "sets CLOCK_REALTIME without affecting CLOCK_MONOTONIC" {
    const shift = std.time.s_per_hour;

    const mono0 = now(time.CLOCK_MONOTONIC);
    const real0 = now(time.CLOCK_REALTIME);

    // Move the wall clock forward.
    var ts: linux.timespec = .{ .sec = real0.sec + shift, .nsec = real0.nsec };
    try testing.expectEqual(.SUCCESS, linux.errno(time.clockSetTime(time.CLOCK_REALTIME, &ts)));
    const real1 = now(time.CLOCK_REALTIME);
    const mono1 = now(time.CLOCK_MONOTONIC);

    // Restore the wall clock.
    ts = .{ .sec = real1.sec - shift + 1, .nsec = real1.nsec };
    try testing.expectEqual(.SUCCESS, linux.errno(time.clockSetTime(time.CLOCK_REALTIME, &ts)));

    try testing.expect(real1.sec >= real0.sec + shift);
    try testing.expect(real1.sec <= real0.sec + shift + 1);
    try testing.expect(mono1.sec - mono0.sec <= 1);
}

// =============================================================
// Helpers
// =============================================================

fn now(clock: u32) linux.timespec {
    var ts: linux.timespec = undefined;
    _ = time.clockGetTime(clock, &ts);
    return ts;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const time = utest.time;
