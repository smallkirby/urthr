test "pipe creates a working read/write pair" {
    if (comptime !builtin.cpu.arch.isX86()) return error.SkipZigTest;

    var fds: [2]i32 = undefined;
    const ret = linux.pipe(&fds);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const content = "urthr-pipe";
    const wret = linux.write(fds[1], content, content.len);
    try testing.expectEqual(.SUCCESS, linux.errno(wret));
    try testing.expectEqual(content.len, wret);

    var buf: [content.len]u8 = undefined;
    const rret = linux.read(fds[0], &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(rret));
    try testing.expectEqual(content.len, rret);
    try testing.expectEqualSlices(u8, content, &buf);
}

test "pipe2 creates a working read/write pair" {
    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{});
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const content = "urthr-pipe";
    const wret = linux.write(fds[1], content, content.len);
    try testing.expectEqual(.SUCCESS, linux.errno(wret));
    try testing.expectEqual(content.len, wret);

    var buf: [content.len]u8 = undefined;
    const rret = linux.read(fds[0], &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(rret));
    try testing.expectEqual(content.len, rret);
    try testing.expectEqualSlices(u8, content, &buf);
}

test "reading from the write-end of a pipe fails with EBADF" {
    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{});
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    var buf: [4]u8 = undefined;
    const rret = linux.read(fds[1], &buf, buf.len);
    try testing.expectEqual(.BADF, linux.errno(rret));
}

test "writing to the read-end of a pipe fails with EBADF" {
    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{});
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const content = "x";
    const wret = linux.write(fds[0], content, content.len);
    try testing.expectEqual(.BADF, linux.errno(wret));
}

test "reading from a pipe after the write-end is closed returns EOF" {
    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{});
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);

    try testing.expectEqual(.SUCCESS, linux.errno(linux.close(fds[1])));

    var buf: [4]u8 = undefined;
    const rret = linux.read(fds[0], &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(rret));
    try testing.expectEqual(0, rret);
}

test "writing to a pipe after the read-end is closed fails with EPIPE" {
    // Ignore EPIPE signal.
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.sigaction(.PIPE, &sa, null)));

    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{});
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[1]);

    try testing.expectEqual(.SUCCESS, linux.errno(linux.close(fds[0])));

    const content = "x";
    const wret = linux.write(fds[1], content, content.len);
    try testing.expectEqual(.PIPE, linux.errno(wret));
}

test "pipe2 with O_CLOEXEC sets the close-on-exec flag on both ends" {
    var fds: [2]i32 = undefined;
    const ret = linux.pipe2(&fds, .{ .CLOEXEC = true });
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const FD_CLOEXEC = 1;
    for (fds) |fd| {
        const got = linux.fcntl(fd, linux.F.GETFD, 0);
        try testing.expectEqual(.SUCCESS, linux.errno(got));
        try testing.expectEqual(FD_CLOEXEC, got);
    }
}

test "pipe2 with an invalid flag bit fails with EINVAL" {
    var fds: [2]i32 = undefined;
    const O_CREAT = 0o100;
    const ret = linux.syscall2(.pipe2, @intFromPtr(&fds), O_CREAT);
    try testing.expectEqual(.INVAL, linux.errno(ret));
}

test "a single write wakes all readers blocked on the same pipe" {
    var pfds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pfds, .{})));
    defer _ = linux.close(pfds[0]);
    defer _ = linux.close(pfds[1]);

    const S = struct {
        fn readOne(fd: usize) callconv(.c) u8 {
            var buf: [1]u8 = undefined;
            _ = linux.read(@intCast(fd), &buf, 1);
            linux.exit(0);
        }
    };

    // Spawn a thread that also blocks reading from the same pipe read-end.
    _ = try utest.task.spawnThread(S.readOne, @intCast(pfds[0]));

    // Fork a process that performs a single write of 2 bytes.
    const ret = linux.fork();
    if (ret == 0) {
        const ts: linux.timespec = .{ .sec = 0, .nsec = 50_000_000 };
        _ = utest.time.clockNanoSleep(utest.time.CLOCK_MONOTONIC, 0, &ts, null);
        const data = [_]u8{ 1, 2 };
        _ = linux.write(pfds[1], &data, data.len);
        linux.exit(0);
    }
    const child_pid: linux.pid_t = @intCast(ret);
    try testing.expect(child_pid > 0);

    // Leader also blocks reading from the same pipe.
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.read(pfds[0], &buf, 1));

    // Check if the child process got waken up and exited.
    var status: i32 = undefined;
    _ = linux.wait4(child_pid, &status, 0, null);
}

test "read blocked on an empty pipe fails with EINTR when signaled" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var fds: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
            const sender = try signalParentLater();

            var buf: [1]u8 = undefined;
            const ret = linux.read(fds[0], &buf, buf.len);
            try testing.expectEqual(.INTR, linux.errno(ret));

            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "write blocked on a full pipe fails with EINTR when signaled" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var fds: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
            const sender = try signalParentLater();

            // Fill the pipe until the write blocks.
            const buf: [4096]u8 = @splat(0);
            var ret: usize = 0;
            while (linux.errno(ret) == .SUCCESS) {
                ret = linux.write(fds[1], &buf, buf.len);
            }
            // Write is blocked and interrupted by signal.
            try testing.expectEqual(.INTR, linux.errno(ret));

            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "read is restarted after a handler with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var fds: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));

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
                utest.sleepMs(50);
                _ = linux.write(fds[1], "x", 1);
                linux.exit_group(0);
            }

            // Interrupted by child, but restarted automatically.
            var buf: [1]u8 = undefined;
            try testing.expectEqual(1, linux.read(fds[0], &buf, buf.len));
            try testing.expectEqual('x', buf[0]);
            try testing.expect(handler_called);

            try utest.expectWaitChild(@intCast(sender), 0);
        }
    });
}

test "process blocked in read can be terminated by SIGTERM" {
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const ret = linux.fork();
    if (ret == 0) {
        var buf: [1]u8 = undefined;
        _ = linux.read(fds[0], &buf, buf.len);
        linux.exit_group(1);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    utest.sleepMs(50);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.kill(child, .TERM),
    ));
    try utest.expectWaitChildSignaled(child, .TERM);
}

// =============================================================
// Helpers
// =============================================================

/// Whether signal handler is called.
var handler_called = false;

fn onUsr1(_: linux.SIG) callconv(.c) void {}

fn markSignaled(_: linux.SIG) callconv(.c) void {
    handler_called = true;
}

/// Set the SIGUSR1 handler and spawn a child that sends the signal to the caller.
///
/// Returns the TID of the spawned child.
fn signalParentLater() !linux.pid_t {
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = onUsr1 },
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
const builtin = @import("builtin");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
