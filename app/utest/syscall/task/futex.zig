const S = struct {
    var word = std.atomic.Value(u32).init(0);

    /// Wakes the waiter after giving it some time.
    fn wakerThread(_: usize) callconv(.c) u8 {
        for (0..1000) |_| _ = linux.sched_yield();

        word.store(1, .release);
        _ = linux.futex_3arg(&word.raw, .{
            .cmd = .WAKE,
            .private = false,
        }, 1);

        return 0;
    }
};

const MultiWait = struct {
    var word = std.atomic.Value(u32).init(0);
    var woken_count = std.atomic.Value(u32).init(0);

    /// Blocks on a futex word and increments the counter.
    fn waiterThread(_: usize) callconv(.c) u8 {
        const ret = linux.futex_4arg(&word.raw, .{
            .cmd = .WAIT,
            .private = false,
        }, 0, null);
        if (linux.errno(ret) == .SUCCESS) {
            _ = woken_count.fetchAdd(1, .acq_rel);
        }

        return 0;
    }

    /// Spawns two waiters.
    fn spawnTwoWaiters() !void {
        word.store(0, .release);
        woken_count.store(0, .release);

        _ = try utest.task.spawnThread(waiterThread, 0);
        _ = try utest.task.spawnThread(waiterThread, 0);

        for (0..1000) |_| _ = linux.sched_yield();
    }

    /// Spins until the counter reaches the target value.
    fn waitForWoken(target: u32) void {
        var spins: usize = 0;
        while (woken_count.load(.acquire) < target) : (spins += 1) {
            if (spins > 100_000) return;
            _ = linux.sched_yield();
        }
    }
};

fn emptyAction(_: linux.SIG) callconv(.c) void {}

test "FUTEX_WAIT blocks until woken by FUTEX_WAKE" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            S.word.store(0, .release);

            _ = try utest.task.spawnThread(S.wakerThread, 0);

            // Sleep on the futex until woken up by the waker thread.
            const ret = linux.futex_4arg(&S.word.raw, .{
                .cmd = .WAIT,
                .private = false,
            }, 0, null);
            try utest.expectSuccess(ret);
            try testing.expectEqual(1, S.word.load(.acquire));
        }
    });
}

test "FUTEX_WAIT succeeds instead of time-out when woken before the deadline" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            S.word.store(0, .release);

            _ = try utest.task.spawnThread(S.wakerThread, 0);

            const ts: linux.timespec = .{ .sec = 5, .nsec = 0 };
            const ret = linux.futex_4arg(&S.word.raw, .{
                .cmd = .WAIT,
                .private = false,
            }, 0, &ts);
            try utest.expectSuccess(ret);
            try testing.expectEqual(1, S.word.load(.acquire));
        }
    });
}

test "FUTEX_WAKE with upper limit of threads" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            try MultiWait.spawnTwoWaiters();

            const ret = linux.futex_3arg(&MultiWait.word.raw, .{
                .cmd = .WAKE,
                .private = false,
            }, 1);
            try testing.expectEqual(@as(usize, 1), ret);

            MultiWait.waitForWoken(1);
            try testing.expectEqual(1, MultiWait.woken_count.load(.acquire));
        }
    });
}

test "FUTEX_WAKE wakes every waiter with upper limit" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            try MultiWait.spawnTwoWaiters();

            const ret = linux.futex_3arg(&MultiWait.word.raw, .{
                .cmd = .WAKE,
                .private = false,
            }, 2);
            try testing.expectEqual(@as(usize, 2), ret);

            MultiWait.waitForWoken(2);
            try testing.expectEqual(2, MultiWait.woken_count.load(.acquire));
        }
    });
}

const NeverWoken = struct {
    var word = std.atomic.Value(u32).init(0);

    /// Blocks forever.
    fn blockForever(_: usize) callconv(.c) u8 {
        _ = linux.futex_4arg(&word.raw, .{
            .cmd = .WAIT,
            .private = false,
        }, 0, null);

        word.store(0xDEAD, .release);
        return 0;
    }
};

test "Never woken thread" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            NeverWoken.word.store(0, .release);
            _ = try utest.task.spawnThread(NeverWoken.blockForever, 0);

            for (0..1000) |_| _ = linux.sched_yield();

            try testing.expectEqual(0, NeverWoken.word.load(.acquire));
        }
    });
}

test "FUTEX_WAIT returns EAGAIN immediately if the value already differs" {
    var word = std.atomic.Value(u32).init(1);

    const ret = linux.futex_4arg(&word.raw, .{
        .cmd = .WAIT,
        .private = false,
    }, 0, null);
    try utest.expectErrno(.AGAIN, ret);
}

test "FUTEX_WAIT times out when nobody wakes it" {
    var word = std.atomic.Value(u32).init(0);
    const ts: linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };

    const ret = linux.futex_4arg(&word.raw, .{
        .cmd = .WAIT,
        .private = false,
    }, 0, &ts);
    try utest.expectErrno(.TIMEDOUT, ret);
}

test "FUTEX_WAKE on an address with no waiters wakes nobody" {
    var word = std.atomic.Value(u32).init(0);

    const ret = linux.futex_3arg(&word.raw, .{
        .cmd = .WAKE,
        .private = false,
    }, 1);
    try testing.expectEqual(@as(usize, 0), ret);
}

test "FUTEX_WAIT fails with EINTR when signaled" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const sa: linux.Sigaction = .{
                .handler = .{ .handler = emptyAction },
                .mask = linux.sigemptyset(),
                .flags = 0,
            };
            try utest.expectSuccess(linux.sigaction(.USR1, &sa, null));

            const parent = linux.getpid();
            const ret = linux.fork();
            if (ret == 0) {
                utest.sleepMs(50); // give time for parent to wait on the futex
                _ = linux.kill(parent, .USR1);
                linux.exit_group(0);
            }

            var word = std.atomic.Value(u32).init(0);
            const ts: linux.timespec = .{ .sec = 5, .nsec = 0 };
            const wret = linux.futex_4arg(&word.raw, .{
                .cmd = .WAIT,
                .private = false,
            }, 0, &ts);
            try utest.expectErrno(.INTR, wret);

            try utest.expectWaitChild(@intCast(ret), 0);
        }
    });
}

test "FUTEX_WAIT without timeout is restarted after a handler with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const sa: linux.Sigaction = .{
                .handler = .{ .handler = emptyAction },
                .mask = linux.sigemptyset(),
                .flags = linux.SA.RESTART,
            };
            try utest.expectSuccess(linux.sigaction(.USR1, &sa, null));

            Restart.tid = linux.gettid();
            _ = try utest.task.spawnThread(Restart.signalAndWake, 0);

            // Interrupted by child, but automatically restarted.
            const ret = linux.futex_4arg(&Restart.word.raw, .{
                .cmd = .WAIT,
                .private = false,
            }, 0, null);
            try utest.expectSuccess(ret);
            try testing.expectEqual(1, Restart.word.load(.acquire));
        }
    });
}

const Restart = struct {
    var word = std.atomic.Value(u32).init(0);
    var tid: linux.pid_t = 0;

    /// Signals the waiter, and then wakes it up.
    fn signalAndWake(_: usize) callconv(.c) u8 {
        utest.sleepMs(50); // give time for waiter to wait on the futex
        _ = linux.tgkill(linux.getpid(), tid, .USR1);
        utest.sleepMs(50); // give time for waiter to handle the signal

        word.store(1, .release);
        _ = linux.futex_3arg(&word.raw, .{
            .cmd = .WAKE,
            .private = false,
        }, 1);

        return 0;
    }
};

const Requeue = struct {
    var source = std.atomic.Value(u32).init(0);
    var target = std.atomic.Value(u32).init(0);
    var woken_count = std.atomic.Value(u32).init(0);
    var timed_out = std.atomic.Value(bool).init(false);

    fn waiterThread(_: usize) callconv(.c) u8 {
        const ret = linux.futex_4arg(&source.raw, .{ .cmd = .WAIT, .private = false }, 0, null);
        if (linux.errno(ret) == .SUCCESS) {
            _ = woken_count.fetchAdd(1, .acq_rel);
        }
        return 0;
    }

    fn timedWaiterThread(_: usize) callconv(.c) u8 {
        const ts: linux.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
        const ret = linux.futex_4arg(&source.raw, .{ .cmd = .WAIT, .private = false }, 0, &ts);
        if (linux.errno(ret) == .TIMEDOUT) {
            timed_out.store(true, .release);
        }
        return 0;
    }

    fn requeue(val: u32, val2: u32) usize {
        return linux.futex(&source.raw, .{ .cmd = .REQUEUE, .private = false }, val, .{ .val2 = val2 }, &target.raw, 0);
    }

    fn cmpRequeue(val: u32, val2: u32, expected: u32) usize {
        return linux.futex(&source.raw, .{ .cmd = .CMP_REQUEUE, .private = false }, val, .{ .val2 = val2 }, &target.raw, expected);
    }

    fn wake(word: *std.atomic.Value(u32)) usize {
        return linux.futex_3arg(&word.raw, .{ .cmd = .WAKE, .private = false }, 10);
    }
};

test "FUTEX_REQUEUE wakes some waiters and moves others to another futex" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            for (0..4) |_| _ = try utest.task.spawnThread(Requeue.waiterThread, 0);
            utest.sleepMs(50);

            // Wake one, move two, and leave one.
            try testing.expectEqual(@as(usize, 3), Requeue.requeue(1, 2));
            try testing.expectEqual(@as(usize, 1), Requeue.wake(&Requeue.source));
            try testing.expectEqual(@as(usize, 2), Requeue.wake(&Requeue.target));

            utest.sleepMs(50);
            try testing.expectEqual(4, Requeue.woken_count.load(.acquire));
        }
    });
}

test "FUTEX_REQUEUE keeps the deadline of a moved waiter" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            _ = try utest.task.spawnThread(Requeue.timedWaiterThread, 0);
            utest.sleepMs(50);

            try testing.expectEqual(@as(usize, 1), Requeue.requeue(0, 1));

            utest.sleepMs(400);
            try testing.expect(Requeue.timed_out.load(.acquire));
            try testing.expectEqual(@as(usize, 0), Requeue.wake(&Requeue.target));
        }
    });
}

test "FUTEX_REQUEUE rejects negative counts" {
    const negative: u32 = @bitCast(@as(i32, -1));
    try utest.expectErrno(.INVAL, Requeue.requeue(negative, 0));
    try utest.expectErrno(.INVAL, Requeue.requeue(0, negative));
}

test "FUTEX_CMP_REQUEUE moves waiters if the value matches" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            _ = try utest.task.spawnThread(Requeue.waiterThread, 0);
            utest.sleepMs(50);

            try testing.expectEqual(@as(usize, 1), Requeue.cmpRequeue(0, 1, 0));
            try testing.expectEqual(@as(usize, 1), Requeue.wake(&Requeue.target));
        }
    });
}

test "FUTEX_CMP_REQUEUE fails with EAGAIN if the futex value differs" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            try utest.expectErrno(.AGAIN, Requeue.cmpRequeue(1, 1, 1));

            _ = try utest.task.spawnThread(Requeue.waiterThread, 0);
            utest.sleepMs(50);

            try utest.expectErrno(.AGAIN, Requeue.cmpRequeue(1, 1, 1));
            try testing.expectEqual(@as(usize, 0), Requeue.wake(&Requeue.target));
            try testing.expectEqual(@as(usize, 1), Requeue.cmpRequeue(0, 1, 0));
            try testing.expectEqual(@as(usize, 1), Requeue.wake(&Requeue.target));
        }
    });
}

const Cow = struct {
    /// Page shared with the parent as COW after fork.
    var page: extern struct {
        word: std.atomic.Value(u32),
        other: std.atomic.Value(u32),
        _pad: [page_size - 8]u8,
    } align(page_size) = .{
        .word = .init(0),
        .other = .init(0),
        ._pad = @splat(0),
    };

    const page_size = 4096;

    fn waiterThread(_: usize) callconv(.c) u8 {
        _ = linux.futex_4arg(&page.word.raw, .{ .cmd = .WAIT, .private = false }, 0, null);
        return 0;
    }

    fn breakCow() void {
        page.other.store(1, .release);
    }
};

test "FUTEX_WAKE finds a waiter after its page is copied on write" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            _ = try utest.task.spawnThread(Cow.waiterThread, 0);
            utest.sleepMs(50);

            Cow.breakCow();

            const ret = linux.futex_3arg(&Cow.page.word.raw, .{ .cmd = .WAKE, .private = false }, 1);
            try testing.expectEqual(@as(usize, 1), ret);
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
