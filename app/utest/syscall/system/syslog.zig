test "syslog READ_ALL returns the kernel log" {
    // Get the total size of kernel log buffer.
    const size = syslog(.size_buffer, null);
    try utest.expectSuccess(size);
    try testing.expect(size > 0);

    // Prepare buffer for reading the log.
    const buf = try std.posix.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(buf);

    // Read all logs.
    const n = syslog(.read_all, buf);
    try utest.expectSuccess(n);
    try testing.expect(n > 0);
    try testing.expect(n <= buf.len);

    const log = buf[0..n];
    try testing.expectEqual('\n', log[log.len - 1]);

    var lines = std.mem.splitScalar(u8, log[0 .. log.len - 1], '\n');
    while (lines.next()) |line| {
        try testing.expect(line.len >= 4);
        try testing.expectEqual('<', line[0]);

        // Priority.
        const end = std.mem.indexOfScalar(u8, line, '>') orelse return error.TestUnexpectedResult;
        const prio = try std.fmt.parseInt(u8, line[1..end], 10);
        try testing.expect(prio <= 7);

        // Timestamp.
        try testing.expectEqual('[', line[end + 1]);
        const close = std.mem.indexOfScalar(u8, line, ']') orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOfScalar(u8, line[end + 2 .. close], '.') != null);
    }
}

test "SIZE_BUFFER is a positive and stable size" {
    const size1 = syslog(.size_buffer, null);
    try utest.expectSuccess(size1);
    const size2 = syslog(.size_buffer, null);
    try utest.expectSuccess(size2);

    try testing.expect(size1 > 0);
    try testing.expectEqual(size1, size2);
}

test "READ_ALL with zero length returns zero" {
    var buf: [0]u8 = undefined;
    const n = syslog(.read_all, &buf);
    try utest.expectSuccess(n);
    try testing.expectEqual(0, n);
}

test "READ_ALL rejects a NULL buffer" {
    const ret = linux.syscall3(.syslog, @backingInt(Action.read_all), 0, 16);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "READ_ALL rejects a negative length" {
    var buf: [16]u8 = undefined;
    const neg: usize = @bitCast(@as(isize, -1));
    const ret = linux.syscall3(.syslog, @backingInt(Action.read_all), @intFromPtr(&buf), neg);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "rejects an invalid action type" {
    const ret = syslog(@fromBackingInt(@intCast(0xDEAD)), null);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

// =============================================================
// Helpers
// =============================================================

/// syslog action types.
const Action = enum(usize) {
    read_all = 3,
    size_buffer = 10,
    _,
};

/// Thin syscall wrapper for syslog.
fn syslog(action: Action, buf: ?[]u8) u64 {
    const len = if (buf) |b| b.len else 0;
    const ptr = if (buf) |b| @intFromPtr(b.ptr) else 0;
    return linux.syscall3(.syslog, @backingInt(action), ptr, @intCast(len));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
