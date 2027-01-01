const S = struct {
    /// Number of times to repeat the race scenario.
    const iterations = 20;
    /// Exit status of a child which failed to set up the scenario.
    const setup_failed = 100;

    /// State of the new image reported to the parent.
    const Report = extern struct {
        /// PID of the new image.
        pid: linux.pid_t,
        /// TID of the new image.
        tid: linux.pid_t,
        /// Whether SIGUSR1 is pending.
        usr1_pending: bool,
    };

    var dummy_futex = std.atomic.Value(u32).init(0);
    var go = std.atomic.Value(u32).init(0);
    var leader_exiting = std.atomic.Value(u32).init(0);

    /// Write end of the report pipe, used by the child.
    var report_fd: i32 = -1;
    /// Read end of the release pipe, used by the child.
    var release_fd: i32 = -1;

    /// Child process which is going to call execve.
    const Child = struct {
        pid: linux.pid_t,
        /// Read end of the report pipe.
        report: i32,
        /// Write end of the release pipe.
        release: i32,

        /// Fork a process running the scenario.
        fn spawn(scenario: *const fn () noreturn) !Child {
            var report: [2]i32 = undefined;
            try utest.expectSuccess(linux.pipe2(&report, .{}));
            var release: [2]i32 = undefined;
            try utest.expectSuccess(linux.pipe2(&release, .{}));

            const ret = linux.fork();
            if (ret == 0) {
                report_fd = report[1];
                release_fd = release[0];
                scenario();
            }

            _ = linux.close(report[1]);
            _ = linux.close(release[0]);
            const pid: linux.pid_t = @intCast(ret);
            try testing.expect(pid > 0);

            return .{ .pid = pid, .report = report[0], .release = release[1] };
        }

        /// Wait until the new image is running and get its state.
        fn readReport(self: Child) !Report {
            var report: Report = undefined;
            const len = linux.read(self.report, std.mem.asBytes(&report), @sizeOf(Report));
            try testing.expectEqual(@sizeOf(Report), len);
            return report;
        }

        /// Let the new image exit.
        fn finish(self: Child) !void {
            defer _ = linux.close(self.report);
            defer _ = linux.close(self.release);

            _ = linux.write(self.release, &[_]u8{0}, 1);
            try utest.expectWaitChild(self.pid, 0);

            var byte: [1]u8 = undefined;
            try testing.expectEqual(0, linux.read(self.report, &byte, 1));
        }
    };

    /// Replace the process image with this binary that runs `utest_exec_helper`.
    fn execImage() noreturn {
        var buf1: [16]u8 = undefined;
        var buf2: [16]u8 = undefined;
        const report = std.fmt.bufPrintSentinel(
            &buf1,
            "{d}",
            .{report_fd},
            0,
        ) catch linux.exit_group(setup_failed);
        const release = std.fmt.bufPrintSentinel(
            &buf2,
            "{d}",
            .{release_fd},
            0,
        ) catch linux.exit_group(setup_failed);

        const argv = [_:null]?[*:0]const u8{ utest.myname, "--exec-helper", report, release };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve(utest.myname, &argv, &envp);

        linux.exit_group(setup_failed); // unreachable
    }

    fn spawnThread(func: *const fn (usize) callconv(.c) u8, arg: usize) void {
        _ = utest.task.spawnThread(func, arg) catch linux.exit_group(setup_failed);
    }

    // Example thread that infinitely increments a counter.
    fn workerIncrements(addr: usize) callconv(.c) u8 {
        const counter: *std.atomic.Value(u32) = @ptrFromInt(addr);
        while (true) {
            _ = counter.fetchAdd(1, .monotonic);
            _ = linux.sched_yield();
        }
    }

    // Example thread that blocks on futex.
    fn workerWaitsFutex(_: usize) callconv(.c) u8 {
        _ = linux.futex_4arg(&dummy_futex.raw, .{
            .cmd = .WAIT,
            .private = false,
        }, 0, null);

        return 0;
    }

    // Example thread that sleeps indefinitely.
    fn workerSleeps(_: usize) callconv(.c) u8 {
        sleepForever();
    }

    // Example thread that replaces the process image with the new image.
    fn workerExecs(_: usize) callconv(.c) u8 {
        execImage();
    }

    // Example thread that waits for the leader to exit before calling execve.
    fn workerExecsAfterLeader(_: usize) callconv(.c) u8 {
        while (leader_exiting.load(.acquire) == 0) {
            _ = linux.sched_yield();
        }
        utest.sleepMs(20); // give the leader some opportunity to clean up
        execImage();
    }

    // Example thread that waits for being allowed to call execve.
    fn workerExecsOnGo(_: usize) callconv(.c) u8 {
        while (go.load(.acquire) == 0) {
            _ = linux.sched_yield();
        }
        execImage();
    }

    fn sleepForever() noreturn {
        while (true) utest.sleepMs(std.time.ms_per_s);
    }
};

/// The new image of the tests.
///
/// Reports its state, then waits until the parent lets it exit entire group.
export fn utest_exec_helper(report_arg: [*:0]const u8, release_arg: [*:0]const u8) noreturn {
    const report_fd = std.fmt.parseInt(i32, std.mem.span(report_arg), 10) catch linux.exit_group(S.setup_failed);
    const release_fd = std.fmt.parseInt(i32, std.mem.span(release_arg), 10) catch linux.exit_group(S.setup_failed);

    // Consume the signal without blocking to see if it is pending.
    const usr1 = utest.signal.sigBit(.USR1);
    const timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const signo = utest.signal.sigTimedWait(&usr1, null, &timeout, utest.signal.mask_size);

    // Write a report to the parent.
    const report: S.Report = .{
        .pid = linux.getpid(),
        .tid = linux.gettid(),
        .usr1_pending = signo == @backingInt(linux.SIG.USR1),
    };
    _ = linux.write(report_fd, std.mem.asBytes(&report), @sizeOf(S.Report));

    // Wait for the parent to allow exit.
    var byte: [1]u8 = undefined;
    _ = linux.read(release_fd, &byte, 1);

    linux.exit_group(0);
}

test "execve terminates all other thread" {
    // Shared with the child to observe the thread after execve.
    const page = try std.posix.mmap(
        null,
        4096,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(page);

    const Scenario = struct {
        var counter: *std.atomic.Value(u32) = undefined;

        fn run() noreturn {
            S.spawnThread(S.workerIncrements, @intFromPtr(counter));
            S.spawnThread(S.workerWaitsFutex, 0);
            S.spawnThread(S.workerSleeps, 0);

            while (counter.load(.acquire) == 0) {
                _ = linux.sched_yield();
            }

            S.execImage();
        }
    };
    Scenario.counter = @ptrCast(page.ptr);
    Scenario.counter.store(0, .release);

    // Counter should stop when execve replaces the process image.
    const child = try S.Child.spawn(Scenario.run);
    _ = try child.readReport();

    const before = Scenario.counter.load(.acquire);
    utest.sleepMs(50);
    const after = Scenario.counter.load(.acquire);

    try child.finish();
    try testing.expectEqual(before, after);
}

test "execve by a non-leader thread takes over the process ID" {
    const child = try S.Child.spawn(struct {
        fn run() noreturn {
            S.spawnThread(S.workerExecs, 0); // non-leader thread calls execve and reports
            S.sleepForever();
        }
    }.run);

    const report = try child.readReport();
    try testing.expectEqual(child.pid, report.pid);
    try testing.expectEqual(child.pid, report.tid);
    try child.finish();
}

test "execve by a non-leader thread after the leader exited" {
    S.leader_exiting.store(0, .release);

    const child = try S.Child.spawn(struct {
        fn run() noreturn {
            S.spawnThread(S.workerExecsAfterLeader, 0);
            S.leader_exiting.store(1, .release);
            linux.exit(1);
        }
    }.run);

    const report = try child.readReport();
    try testing.expectEqual(child.pid, report.pid);
    try testing.expectEqual(child.pid, report.tid);
    try child.finish();
}

test "execve by a non-leader thread keeps a pending signal" {
    const child = try S.Child.spawn(struct {
        fn run() noreturn {
            // Block SIGUSR1.
            const set = utest.signal.sigBit(.USR1);
            _ = utest.signal.sigProcMask(
                utest.signal.SIG_BLOCK,
                &set,
                null,
                utest.signal.mask_size,
            );
            // Send SIGUSR1 to self, that will remain pending.
            _ = linux.kill(linux.getpid(), .USR1);

            S.spawnThread(S.workerExecs, 0);
            S.sleepForever();
        }
    }.run);

    const report = try child.readReport();
    try testing.expect(report.usr1_pending);
    try child.finish();
}

test "concurrent execve from multiple threads runs a single image" {
    for (0..S.iterations) |_| {
        S.go.store(0, .release);

        const child = try S.Child.spawn(struct {
            fn run() noreturn {
                S.spawnThread(S.workerExecsOnGo, 0);
                S.spawnThread(S.workerExecsOnGo, 0);

                S.go.store(1, .release);
                S.execImage();
            }
        }.run);

        const report = try child.readReport();
        try testing.expectEqual(child.pid, report.pid);
        try testing.expectEqual(child.pid, report.tid);
        try child.finish();
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
