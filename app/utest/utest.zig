//! Urthr Userland Unit Test Framework.
//!
//! All tests are run in the same process.
//! So tests should clean up after themselves, and not depend on other tests.

/// Pointer to the juicy-init instance, bridged from the test runner.
export var utest_init_ptr: ?*std.process.Init = null;

/// Get juicy-init instance.
pub fn getInit() std.process.Init {
    return utest_init_ptr.?.*;
}

/// Check if the network is supported in the current environment.
pub fn skipIfNetUnsupported() !void {
    return if (options.net_supported) {} else error.SkipZigTest;
}

/// Check if the RTC is supported in the current environment.
pub fn skipIfRtcUnsupported() !void {
    return if (options.rtc_supported) {} else error.SkipZigTest;
}

/// Skip the test unless the directory is FAT32.
pub fn skipUnlessFat32(dir: []const u8) !void {
    var buf: [15]u64 = undefined;
    try expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&buf)));
    if (buf[0] != 0x4D44) return error.SkipZigTest;
}

/// Skip the test unless the directory is ext4.
pub fn skipUnlessExt4(dir: []const u8) !void {
    var buf: [15]u64 = undefined;
    try expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&buf)));
    if (buf[0] != 0xEF53) return error.SkipZigTest;
}

/// The path of this binary.
pub const myname = "/bin/utest";

// Modules.
pub const fs = @import("syscall/fs.zig");
pub const mem = @import("syscall/mem.zig");
pub const net = @import("syscall/net.zig");
pub const signal = @import("syscall/signal.zig");
pub const task = @import("syscall/task.zig");
pub const time = @import("syscall/time.zig");

pub const aperf = @import("aperf.zig");

// =============================================================
// Helpers
// =============================================================

/// Expect Linux syscall success.
pub fn expectSuccess(ret: usize) !void {
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
}

/// Expect Linux syscall to fail with the given errno.
pub fn expectErrno(expected: linux.E, ret: usize) !void {
    try testing.expectEqual(expected, linux.errno(ret));
}

/// Sleep for the given milliseconds.
pub fn sleepMs(ms: u64) void {
    const req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

/// Get the current monotonic time in milliseconds.
pub fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = time.clockGetTime(time.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s +
        @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// Set the SIGUSR1 handler and spawn a child that sends the signal to the caller.
///
/// Returns the PID of the spawned child.
pub fn signalParentLater(action: struct {
    handler: ?linux.Sigaction.handler_fn = emptyHandler,
    flags: c_ulong = 0,
}) !linux.pid_t {
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = action.handler },
        .mask = linux.sigemptyset(),
        .flags = action.flags,
    };
    try expectSuccess(linux.sigaction(.USR1, &sa, null));

    const parent = linux.getpid();
    const ret = linux.fork();
    if (ret == 0) {
        sleepMs(50);
        _ = linux.kill(parent, .USR1);
        linux.exit_group(0);
    }

    return @intCast(ret);
}

/// Signal handler that does nothing.
fn emptyHandler(_: linux.SIG) callconv(.c) void {}

pub fn runChild(T: anytype) !void {
    const ret = linux.fork();
    if (ret == 0) {
        T.lambda() catch |e| {
            linux.exit_group(@intFromError(e));
        };
        linux.exit_group(0);

        unreachable;
    }

    const child_pid: linux.pid_t = @intCast(ret);
    try testing.expect(child_pid > 0);

    var status: i32 = undefined;
    const wret = linux.wait4(child_pid, &status, 0, null);
    try testing.expectEqual(@as(usize, @intCast(child_pid)), wret);

    const exit_code = linux.W.EXITSTATUS(@bitCast(status));
    return if (exit_code == 0) {} else @errorFromInt(@as(u16, @intCast(exit_code)));
}

/// Run a child process and expect it to exit with the given status.
pub fn expectRunChild(expected_status: i32, T: anytype) !void {
    try expectWaitChild(
        forkChild(0, null, T),
        expected_status,
    );
}

/// Wait for the child process to exit with the expected status.
pub fn expectWaitChild(child_pid: linux.pid_t, expected_status: i32) !void {
    try testing.expect(child_pid > 0);

    var status: i32 = undefined;
    const wret = linux.wait4(child_pid, &status, 0, null);
    try testing.expectEqual(@as(usize, @intCast(child_pid)), wret);
    try testing.expectEqual(expected_status, status);
}

/// Run a child process and expect it to be terminated by the given signal.
pub fn expectRunChildSignaled(sig: linux.SIG, ctx: usize, T: anytype) !void {
    try expectWaitChildSignaled(
        forkChild(ctx, sig, T),
        sig,
    );
}

/// Wait for the child process to be terminated by the given signal.
pub fn expectWaitChildSignaled(child_pid: linux.pid_t, sig: linux.SIG) !void {
    try testing.expect(child_pid > 0);

    var status: i32 = undefined;
    const wret = linux.wait4(child_pid, &status, 0, null);
    try expectSuccess(wret);
    try testing.expect(linux.W.IFSIGNALED(@bitCast(status)));
    try testing.expectEqual(sig, linux.W.TERMSIG(@bitCast(status)));
}

fn forkChild(ctx: usize, reset_sig: ?linux.SIG, T: anytype) linux.pid_t {
    const ret = linux.fork();
    if (ret == 0) {
        // Reset the signal handler to the default if requested.
        if (reset_sig) |sig| {
            _ = linux.sigaction(sig, &.{
                .handler = .{ .handler = linux.SIG.DFL },
                .mask = linux.sigemptyset(),
                .flags = 0,
            }, null);
        }
        // Run the given function in the child.
        T.lambda(ctx);

        unreachable;
    }
    return @intCast(ret);
}

// =============================================================
// Test References
// =============================================================

test "hello" {
    std.log.info("Hello, Urthr Unit Test Framework!", .{});
}

test "aperf" {
    if (!options.enable_aperf) {
        return error.SkipZigTest;
    }

    const init = getInit();
    const gpa = init.gpa;

    var iter = try aperf.fetch(gpa);
    defer iter.deinit();

    while (iter.next()) |rec| {
        std.log.info("name: {s}, count: {d}, ns: {d}", .{ rec.name, rec.count, rec.ns });
    }
}

comptime {
    _ = @import("syscall/devfs.zig");
    _ = @import("syscall/procfs.zig");
    _ = @import("syscall/fs.zig");
    _ = @import("syscall/mem.zig");
    _ = @import("syscall/net.zig");
    _ = @import("syscall/sched.zig");
    _ = @import("syscall/signal.zig");
    _ = @import("syscall/system.zig");
    _ = @import("syscall/task.zig");
    _ = @import("syscall/time.zig");

    _ = @import("bench/fork.zig");
    _ = @import("bench/io.zig");
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const options = @import("options");
