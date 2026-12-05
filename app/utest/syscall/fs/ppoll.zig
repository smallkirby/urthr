test "on a regular file reports POLLIN and POLLOUT" {
    const init = utest.getInit();

    const file = try std.Io.Dir.openFileAbsolute(
        init.io,
        utest.myname,
        .{},
    );
    defer file.close(init.io);

    var fds = [_]linux.pollfd{.{
        .fd = @intCast(file.handle),
        .events = linux.POLL.IN | linux.POLL.OUT,
        .revents = 0,
    }};
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = linux.ppoll(&fds, fds.len, &timeout, null);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 1), ret);
    try testing.expect(fds[0].revents & linux.POLL.IN != 0);
    try testing.expect(fds[0].revents & linux.POLL.OUT != 0);
}

test "with an unopened fd reports POLLNVAL" {
    var fds = [_]linux.pollfd{.{
        .fd = 999,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = linux.ppoll(&fds, fds.len, &timeout, null);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 1), ret);
    try testing.expect(fds[0].revents & linux.POLL.NVAL != 0);
}

test "ignores negative fds" {
    var fds = [_]linux.pollfd{
        .{ .fd = -1, .events = linux.POLL.IN, .revents = 0 },
    };
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = linux.ppoll(&fds, fds.len, &timeout, null);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 0), ret);
    try testing.expectEqual(@as(i16, 0), fds[0].revents);
}

test "with too many fds fails with EINVAL" {
    var fds: [9]linux.pollfd = undefined;
    for (&fds) |*pfd| pfd.* = .{
        .fd = -1,
        .events = 0,
        .revents = 0,
    };

    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = linux.ppoll(&fds, fds.len, &timeout, null);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "with zero fds and null pointer acts as a timed sleep" {
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const ret = linux.syscall5(.ppoll, 0, 0, @intFromPtr(&timeout), 0, 8);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 0), ret);
}

// =============================================================
// poll

test "syscall: poll on a regular file reports POLLIN and POLLOUT" {
    if (comptime !builtin.cpu.arch.isX86()) return error.SkipZigTest;

    const init = utest.getInit();

    const file = try std.Io.Dir.openFileAbsolute(
        init.io,
        utest.myname,
        .{},
    );
    defer file.close(init.io);

    var fds = [_]linux.pollfd{.{
        .fd = @intCast(file.handle),
        .events = linux.POLL.IN | linux.POLL.OUT,
        .revents = 0,
    }};
    const ret = linux.poll(&fds, fds.len, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 1), ret);
    try testing.expect(fds[0].revents & linux.POLL.IN != 0);
    try testing.expect(fds[0].revents & linux.POLL.OUT != 0);
}

test "syscall: poll with a negative timeout returns immediately for a ready fd" {
    if (comptime !builtin.cpu.arch.isX86()) return error.SkipZigTest;

    const init = utest.getInit();

    const file = try std.Io.Dir.openFileAbsolute(
        init.io,
        utest.myname,
        .{},
    );
    defer file.close(init.io);

    var fds = [_]linux.pollfd{.{
        .fd = @intCast(file.handle),
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    const ret = linux.poll(&fds, fds.len, -1);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 1), ret);
}

test "syscall: poll with an unopened fd reports POLLNVAL" {
    if (comptime !builtin.cpu.arch.isX86()) return error.SkipZigTest;

    var fds = [_]linux.pollfd{.{ .fd = 999, .events = linux.POLL.IN, .revents = 0 }};
    const ret = linux.poll(&fds, fds.len, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 1), ret);
    try testing.expect(fds[0].revents & linux.POLL.NVAL != 0);
}

test "syscall: poll with zero fds and null pointer acts as a timed sleep" {
    if (comptime !builtin.cpu.arch.isX86()) return error.SkipZigTest;

    const ret = linux.syscall3(.poll, 0, 0, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(@as(usize, 0), ret);
}

test "ppoll on an empty pipe fails with EINTR even with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var pipe: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe, .{})));
            const sender = try utest.signalParentLater(.{
                .flags = linux.SA.RESTART,
            });

            var fds = [_]linux.pollfd{.{
                .fd = pipe[0],
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const ret = linux.ppoll(&fds, fds.len, null, null);
            try testing.expectEqual(.INTR, linux.errno(ret));

            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "ppoll on a disarmed timer fails with EINTR even with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const timer: i32 = @intCast(linux.timerfd_create(.MONOTONIC, .{}));
            const sender = try utest.signalParentLater(.{
                .flags = linux.SA.RESTART,
            });

            var fds = [_]linux.pollfd{.{
                .fd = timer,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const ret = linux.ppoll(&fds, fds.len, null, null);
            try testing.expectEqual(.INTR, linux.errno(ret));

            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "poll on a pipe returns as soon as data is written" {
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe, .{})));
    defer for (pipe) |fd| {
        _ = linux.close(fd);
    };

    const child = linux.fork();
    if (child == 0) {
        utest.sleepMs(100);
        const ret = linux.write(pipe[1], "x", 1);
        linux.exit_group(if (ret == 1) 0 else 1);
    }

    try expectPollReturnsEarly(pipe[0], linux.POLL.IN);
    try utest.expectWaitChild(@intCast(child), 0);
}

test "poll on a full pipe returns as soon as data is read" {
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .NONBLOCK = true })));
    defer for (pipe) |fd| {
        _ = linux.close(fd);
    };

    // Fill the pipe.
    var buf: [4096]u8 = @splat(0);
    while (true) {
        const ret = linux.write(pipe[1], &buf, buf.len);
        if (linux.errno(ret) == .AGAIN) break;
        try testing.expectEqual(.SUCCESS, linux.errno(ret));
    }

    const child = linux.fork();
    if (child == 0) {
        utest.sleepMs(100);
        const ret = linux.read(pipe[0], &buf, buf.len);
        linux.exit_group(if (ret == buf.len) 0 else 1);
    }

    try expectPollReturnsEarly(pipe[1], linux.POLL.OUT);
    try utest.expectWaitChild(@intCast(child), 0);
}

test "poll on a pipe returns as soon as the write-end is closed" {
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe, .{})));
    defer _ = linux.close(pipe[0]);

    const child = linux.fork();
    if (child == 0) {
        utest.sleepMs(100);
        linux.exit_group(0);
    }
    _ = linux.close(pipe[1]);

    try expectPollReturnsEarly(pipe[0], linux.POLL.IN);
    try utest.expectWaitChild(@intCast(child), 0);
}

/// Expect that poll on the fd reports the events before its timeout.
fn expectPollReturnsEarly(fd: i32, events: i16) !void {
    const timeout_ms = 5000;
    const start = utest.nowMs();
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    var timeout: linux.timespec = .{ .sec = timeout_ms / 1000, .nsec = 0 };
    try testing.expectEqual(1, linux.ppoll(&fds, fds.len, &timeout, null));
    try testing.expect(fds[0].revents & events != 0);
    try testing.expect(utest.nowMs() - start < timeout_ms / 2);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
