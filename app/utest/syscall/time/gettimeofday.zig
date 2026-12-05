test "returns the same time as CLOCK_REALTIME" {
    var before: linux.timespec = undefined;
    _ = time.clockGetTime(time.CLOCK_REALTIME, &before);

    var tv: linux.timeval = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.gettimeofday(&tv, null)));

    var after: linux.timespec = undefined;
    _ = time.clockGetTime(time.CLOCK_REALTIME, &after);

    const before_us = @as(i64, before.sec) * std.time.us_per_s + @divTrunc(before.nsec, std.time.ns_per_us);
    const after_us = @as(i64, after.sec) * std.time.us_per_s + @divTrunc(after.nsec, std.time.ns_per_us);
    const tv_us = @as(i64, tv.sec) * std.time.us_per_s + tv.usec;
    try testing.expect(tv.usec >= 0 and tv.usec < std.time.us_per_s);
    try testing.expect(before_us <= tv_us and tv_us <= after_us);
}

test "fills the timezone with zeros" {
    var tz: linux.timezone = .{ .minuteswest = -1, .dsttime = -1 };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.gettimeofday(null, &tz)));
    try testing.expectEqual(0, tz.minuteswest);
    try testing.expectEqual(0, tz.dsttime);
}

test "fails with EFAULT for an unmapped buffer" {
    const ret = linux.gettimeofday(@ptrFromInt(0xDEAD0000), null);
    try testing.expectEqual(.FAULT, linux.errno(ret));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const time = utest.time;
