test "SIGSTOP stops the child and SIGCONT resumes it" {
    const ret = linux.fork();
    if (ret == 0) {
        while (true) utest.sleepMs(10);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);
    defer kill(child);

    try utest.expectSuccess(linux.kill(child, .STOP));
    try expectChildStatus(child, linux.W.UNTRACED, stoppedStatus(.STOP));

    // The stop is reported only once.
    var status: i32 = undefined;
    try testing.expectEqual(0, linux.wait4(child, &status, linux.W.UNTRACED | linux.W.NOHANG, null));

    try utest.expectSuccess(linux.kill(child, .CONT));
    try expectChildStatus(child, linux.W.CONTINUED, continued_status);
}

test "a stop is not reported without WUNTRACED" {
    const ret = linux.fork();
    if (ret == 0) {
        while (true) utest.sleepMs(10);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);
    defer kill(child);

    try utest.expectSuccess(linux.kill(child, .TSTP));
    utest.sleepMs(50);
    var status: i32 = undefined;
    try testing.expectEqual(0, linux.wait4(child, &status, linux.W.NOHANG, null));
}

test "SIGKILL terminates a stopped child" {
    const ret = linux.fork();
    if (ret == 0) {
        while (true) utest.sleepMs(10);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    try utest.expectSuccess(linux.kill(child, .STOP));
    try expectChildStatus(child, linux.W.UNTRACED, stoppedStatus(.STOP));
    try utest.expectSuccess(linux.kill(child, .KILL));
    try utest.expectWaitChildSignaled(child, .KILL);
}

test "a stopped child does not run until continued" {
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.pipe2(&fds, .{ .NONBLOCK = true }));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const ret = linux.fork();
    if (ret == 0) {
        const req: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        const slept = linux.errno(linux.nanosleep(&req, null));
        _ = linux.write(fds[1], "x", 1);
        linux.exit_group(@intCast(@backingInt(slept)));
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    try utest.expectSuccess(linux.kill(child, .STOP));
    try expectChildStatus(child, linux.W.UNTRACED, stoppedStatus(.STOP));

    // Child is still stopped, so it has not written to the pipe.
    utest.sleepMs(200);
    var buf: [1]u8 = undefined;
    try utest.expectErrno(.AGAIN, linux.read(fds[0], &buf, buf.len));

    // The interrupted sleep completes without an error.
    try utest.expectSuccess(linux.kill(child, .CONT));
    try utest.expectWaitChild(child, 0);
    try testing.expectEqual(1, linux.read(fds[0], &buf, buf.len));
}

test "stop and continue do not end rt_sigsuspend" {
    const ret = linux.fork();
    if (ret == 0) {
        const mask: u64 = 0;
        _ = linux.syscall2(.rt_sigsuspend, @intFromPtr(&mask), @sizeOf(u64));
        linux.exit_group(0);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);
    defer kill(child);

    utest.sleepMs(100);
    try utest.expectSuccess(linux.kill(child, .STOP));
    try expectChildStatus(child, linux.W.UNTRACED, stoppedStatus(.STOP));
    try utest.expectSuccess(linux.kill(child, .CONT));
    utest.sleepMs(100);

    var status: i32 = undefined;
    try testing.expectEqual(0, linux.wait4(child, &status, linux.W.NOHANG, null));
}

// =============================================================
// Helpers
// =============================================================

/// Wait status of a continued child.
const continued_status: u32 = 0xFFFF;

/// Wait status of a child stopped by the signal.
fn stoppedStatus(sig: linux.SIG) u32 {
    return (@backingInt(sig) << 8) | 0x7F;
}

/// Kill the child and reap it.
fn kill(child: linux.pid_t) void {
    _ = linux.kill(child, .KILL);
    var status: i32 = undefined;
    _ = linux.wait4(child, &status, 0, null);
}

/// Expect the child to exit with the given wait status.
fn expectChildStatus(child: linux.pid_t, options: u32, expected: u32) !void {
    var status: i32 = undefined;
    const ret = linux.wait4(child, &status, options, null);
    try testing.expectEqual(@as(usize, @intCast(child)), ret);
    try testing.expectEqual(expected, @as(u32, @intCast(status)));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
