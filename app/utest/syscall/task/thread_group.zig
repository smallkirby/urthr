const S = struct {
    var leader_exited = std.atomic.Value(u32).init(0);

    const blocking_exit_code = 111;

    // Spin until the condition is met.
    fn waitUntil(flag: *std.atomic.Value(u32)) void {
        var spins: usize = 0;
        while (flag.load(.acquire) == 0) : (spins += 1) {
            if (spins > 100_000) return;
            _ = linux.sched_yield();
        }
    }

    /// Waits until the leader signals it is exiting to exit last.
    fn workerExitsLast(status: usize) callconv(.c) u8 {
        waitUntil(&leader_exited);
        // Give the leader some opportunity to fully leave the group.
        for (0..100) |_| _ = linux.sched_yield();
        linux.exit(@intCast(status));
        unreachable;
    }

    /// Exits immediately, without waiting for anything.
    fn workerExitsImmediately(status: usize) callconv(.c) u8 {
        linux.exit(@intCast(status));
        unreachable;
    }

    var dummy_futex = std.atomic.Value(u32).init(0);

    /// Waits on a futex that nobody wakes.
    fn workerWaitsFutex(_: usize) callconv(.c) u8 {
        _ = linux.futex_4arg(&dummy_futex.raw, .{
            .cmd = .WAIT,
            .private = false,
        }, 0, null);
        return 0;
    }

    /// Sleeps for far longer than the utest.
    fn workerSleeps(_: usize) callconv(.c) u8 {
        utest.sleepMs(1000 * std.time.ms_per_s);
        return 0;
    }

    /// Waits for a timer that never expires.
    fn workerPolls(_: usize) callconv(.c) u8 {
        const timer: i32 = @intCast(linux.timerfd_create(.MONOTONIC, .{}));
        var fds = [_]linux.pollfd{.{
            .fd = timer,
            .events = linux.POLL.IN,
            .revents = 0,
        }};
        _ = linux.ppoll(&fds, fds.len, null, null);
        return 0;
    }

    /// Suspends until a signal that never arrives.
    fn workerSuspends(_: usize) callconv(.c) u8 {
        var set: u64 = 0;
        _ = utest.signal.sigSuspend(&set, utest.signal.mask_size);
        return 0;
    }

    /// Blocks on a pipe read before exiting.
    fn workerBlocksThenExits(fd: usize) callconv(.c) u8 {
        var buf: [1]u8 = undefined;
        _ = linux.read(@intCast(fd), &buf, 1);
        linux.exit(blocking_exit_code);
        unreachable;
    }
};

test "last thread (non-leader)'s exit status is reported" {
    S.leader_exited.store(0, .release);

    const non_leader_exit_code: usize = 77;
    try utest.expectRunChild(non_leader_exit_code << 8, struct {
        pub fn lambda(_: usize) noreturn {
            _ = utest.task.spawnThread(
                S.workerExitsLast,
                non_leader_exit_code,
            ) catch linux.exit_group(2);

            // Exit as the leader first, while the worker thread is still alive.
            S.leader_exited.store(1, .release);
            linux.exit(1);
        }
    });
}

test "last thread (leader)'s exit status is reported" {
    const leader_exit_code: usize = 88;
    try utest.expectRunChild(leader_exit_code << 8, struct {
        pub fn lambda(_: usize) noreturn {
            _ = utest.task.spawnThread(
                S.workerExitsImmediately,
                1,
            ) catch linux.exit_group(2);

            // Give the worker some opportunity to exit and leave the group.
            for (0..100) |_| _ = linux.sched_yield();

            linux.exit(leader_exit_code);
        }
    });
}

test "thread group is not waitable until every member has exited" {
    var to_parent: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&to_parent, .{})));
    defer _ = linux.close(to_parent[0]);
    defer _ = linux.close(to_parent[1]);

    var to_worker: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&to_worker, .{})));
    defer _ = linux.close(to_worker[0]);
    defer _ = linux.close(to_worker[1]);

    var ret = linux.fork();
    if (ret == 0) {
        // Child process: group leader
        _ = utest.task.spawnThread(S.workerBlocksThenExits, @intCast(to_worker[0])) catch linux.exit_group(2);

        // Tell the parent the leader is about to exit, then exit first.
        const byte = [_]u8{1};
        _ = linux.write(to_parent[1], &byte, 1);
        linux.exit(99);
    }

    const child_pid: linux.pid_t = @intCast(ret);
    try testing.expect(child_pid > 0);

    // Wait until the leader has exited.
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.read(to_parent[0], &buf, 1));

    // The group is not waitable yet since the worker thread is still alive.
    var status: i32 = undefined;
    const WNOHANG = 1;
    ret = linux.wait4(child_pid, &status, WNOHANG, null);
    try testing.expectEqual(@as(usize, 0), ret);

    // Let the worker exit.
    const go = [_]u8{1};
    _ = linux.write(to_worker[1], &go, 1);

    ret = linux.wait4(child_pid, &status, 0, null);
    try testing.expectEqual(@as(usize, @intCast(child_pid)), ret);
    try testing.expectEqual(@as(i32, S.blocking_exit_code << 8), status);
}

test "exit_group terminates threads blocked in futex wait and nanosleep" {
    const exit_code: usize = 99;
    try utest.expectRunChild(exit_code << 8, struct {
        pub fn lambda(_: usize) noreturn {
            _ = utest.task.spawnThread(S.workerWaitsFutex, 0) catch linux.exit_group(2);
            _ = utest.task.spawnThread(S.workerSleeps, 0) catch linux.exit_group(2);

            // Give the workers some time to block.
            utest.sleepMs(50);
            linux.exit_group(exit_code);
        }
    });
}

test "exit_group terminates a thread blocked in pipe read" {
    const exit_code: usize = 55;

    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    const ret = linux.fork();
    if (ret == 0) {
        _ = utest.task.spawnThread(S.workerBlocksThenExits, @intCast(fds[0])) catch linux.exit_group(2);

        // Give the worker some time to block.
        utest.sleepMs(50);
        linux.exit_group(exit_code);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    try utest.expectWaitChild(child, exit_code << 8);
}

test "exit_group terminates threads blocked in ppoll and sigsuspend" {
    const exit_code: usize = 56;
    try utest.expectRunChild(exit_code << 8, struct {
        pub fn lambda(_: usize) noreturn {
            _ = utest.task.spawnThread(S.workerPolls, 0) catch linux.exit_group(2);
            _ = utest.task.spawnThread(S.workerSuspends, 0) catch linux.exit_group(3);

            // Give the workers some time to block.
            utest.sleepMs(50);
            linux.exit_group(exit_code);
        }
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
