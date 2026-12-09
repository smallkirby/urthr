test "/dev/zero" {
    const init = utest.getInit();

    const dzero = try std.Io.Dir.openFileAbsolute(
        init.io,
        "/dev/zero",
        .{ .mode = .read_write },
    );
    defer dzero.close(init.io);

    var buf: [16]u8 = undefined;
    var reader = dzero.reader(init.io, &.{});
    try reader.interface.readSliceAll(&buf);

    var writer = dzero.writer(init.io, &.{});
    try writer.interface.writeAll(&buf);
}

test "/dev/null" {
    const init = utest.getInit();

    const dnull = try std.Io.Dir.openFileAbsolute(
        init.io,
        "/dev/null",
        .{ .mode = .read_write },
    );
    defer dnull.close(init.io);

    var buf: [16]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var reader = dnull.reader(init.io, &.{});
    if (try reader.interface.streamRemaining(&w) != 0) {
        return error.UnexpectedNullRead;
    }

    var writer = dnull.writer(init.io, &.{});
    try writer.interface.writeAll(&buf);
}

test "/dev/random and /dev/urandom" {
    const init = utest.getInit();

    for ([_][]const u8{ "/dev/random", "/dev/urandom" }) |path| {
        const dev = try std.Io.Dir.openFileAbsolute(
            init.io,
            path,
            .{ .mode = .read_write },
        );
        defer dev.close(init.io);

        var buf1: [32]u8 = undefined;
        var buf2: [32]u8 = undefined;
        var reader = dev.reader(init.io, &.{});
        try reader.interface.readSliceAll(&buf1);
        try reader.interface.readSliceAll(&buf2);
        try std.testing.expect(!std.mem.eql(u8, &buf1, &buf2));

        var writer = dev.writer(init.io, &.{});
        try writer.interface.writeAll(&buf1);
    }
}

test "/dev/tty fails with ENXIO without a controlling terminal" {
    const ret = linux.fork();
    if (ret == 0) {
        // Create a new session with no controlling terminal.
        if (linux.errno(linux.setsid()) != .SUCCESS) {
            linux.exit_group(1);
        }
        // Check if opening /dev/tty fails with ENXIO.
        const fd = linux.open("/dev/tty", .{}, 0);
        linux.exit_group(if (linux.errno(fd) == .NXIO) 0 else 2);
    }
    const child: linux.pid_t = @intCast(ret);
    try std.testing.expect(child > 0);
    try utest.expectWaitChild(child, 0);
}

test "process blocked in /dev/console read is terminated by SIGTERM" {
    const ret = linux.fork();
    if (ret == 0) {
        const fd = linux.open("/dev/console", .{}, 0);
        if (linux.errno(fd) != .SUCCESS) linux.exit_group(1);

        var buf: [1]u8 = undefined;
        _ = linux.read(@intCast(fd), &buf, buf.len);
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try std.testing.expect(child > 0);

    utest.sleepMs(50);
    try std.testing.expectEqual(.SUCCESS, linux.errno(
        linux.kill(child, .TERM),
    ));
    try utest.expectWaitChildSignaled(child, .TERM);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
