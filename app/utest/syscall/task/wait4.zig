test "fails with ECHILD when the caller has no children" {
    var status: i32 = undefined;
    const ret = linux.wait4(
        linux.getpid(),
        &status,
        0,
        null,
    );
    try testing.expectEqual(.CHILD, linux.errno(ret));
}

test "with WNOHANG fails with ECHILD when the caller has no children" {
    const WNOHANG: u32 = 1;
    var status: i32 = undefined;
    const ret = linux.wait4(
        linux.getpid(),
        &status,
        WNOHANG,
        null,
    );
    try testing.expectEqual(.CHILD, linux.errno(ret));
}

test "waiting on a non-leader thread's own tid fails with ECHILD" {
    var pipe_parent: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe_parent, .{})));
    defer _ = linux.close(pipe_parent[0]);
    defer _ = linux.close(pipe_parent[1]);

    var pipe_leader: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe_leader, .{})));
    defer _ = linux.close(pipe_leader[0]);
    defer _ = linux.close(pipe_leader[1]);

    var pipe_worker: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&pipe_worker, .{})));
    defer _ = linux.close(pipe_worker[0]);
    defer _ = linux.close(pipe_worker[1]);

    const S = struct {
        fn worker(fds: usize) callconv(.c) u8 {
            // Write own TID to the pipe.
            const pfds: *[2]i32 = @ptrFromInt(fds);
            const tid: i32 = @intCast(linux.gettid());
            _ = linux.write(pfds[1], std.mem.asBytes(&tid), @sizeOf(i32));

            // Block until the parent tells the worker to exit.
            var buf: [1]u8 = undefined;
            _ = linux.read(pfds[0], &buf, 1);
            linux.exit(0);
            unreachable;
        }
    };

    var ret: usize = undefined;
    ret = linux.fork();
    if (ret == 0) {
        // Child process: thread leader
        var fds = [2]i32{ pipe_worker[0], pipe_parent[1] };

        // Spawn a new thread in the same group.
        _ = utest.task.spawnThread(S.worker, @intFromPtr(&fds)) catch linux.exit_group(3);

        // Block until the parent tells the leader to exit.
        var buf: [1]u8 = undefined;
        _ = linux.read(pipe_leader[0], &buf, 1);
        linux.exit(0);
        unreachable;
    }

    const child_pid: linux.pid_t = @intCast(ret);
    try testing.expect(child_pid > 0);

    // Check if the worker's TID is different from the leader's PID.
    var worker_tid: i32 = undefined;
    try testing.expectEqual(
        @as(usize, @sizeOf(i32)),
        linux.read(pipe_parent[0], std.mem.asBytes(&worker_tid), @sizeOf(i32)),
    );
    try testing.expect(worker_tid > 0);
    try testing.expect(worker_tid != child_pid);

    // Cannot wait on non-leader thread.
    var status: i32 = undefined;
    ret = linux.wait4(worker_tid, &status, 0, null);
    try testing.expectEqual(.CHILD, linux.errno(ret));

    // Wait on the leader's PID succeeds.
    const go = [_]u8{1};
    _ = linux.write(pipe_leader[1], &go, 1);
    _ = linux.write(pipe_worker[1], &go, 1);
    ret = linux.wait4(child_pid, &status, 0, null);
    try testing.expectEqual(@as(usize, @intCast(child_pid)), ret);
}

test "a child forked by one thread can be wait-ed by another thread in the same group" {
    const S = struct {
        fn waiter(fds: usize) callconv(.c) u8 {
            const pfds: *[2]i32 = @ptrFromInt(fds);

            // Read the grandchild's PID from the pipe.
            var gc_pid: i32 = undefined;
            _ = linux.read(pfds[0], std.mem.asBytes(&gc_pid), @sizeOf(i32));

            // The grandchild is not forked by this thread though belongs to the same process.
            var status: i32 = undefined;
            const ret = linux.wait4(gc_pid, &status, 0, null);
            const ok = [_]u8{if (ret == @as(usize, @intCast(gc_pid))) 1 else 0};
            _ = linux.write(pfds[1], &ok, 1);
            linux.exit(0);
        }
    };

    var to_parent: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&to_parent, .{})));
    defer _ = linux.close(to_parent[0]);
    defer _ = linux.close(to_parent[1]);

    var gc_gate: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&gc_gate, .{})));
    defer _ = linux.close(gc_gate[0]);
    defer _ = linux.close(gc_gate[1]);

    var gc_pid_chan: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&gc_pid_chan, .{})));
    defer _ = linux.close(gc_pid_chan[0]);
    defer _ = linux.close(gc_pid_chan[1]);

    var result_chan: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&result_chan, .{})));
    defer _ = linux.close(result_chan[0]);
    defer _ = linux.close(result_chan[1]);

    const ret = linux.fork();
    if (ret == 0) {
        // Spawn a thread that will wait on the grandchild's PID.
        var wfds = [2]i32{ gc_pid_chan[0], result_chan[1] };
        _ = utest.task.spawnThread(S.waiter, @intFromPtr(&wfds)) catch linux.exit_group(2);

        // Fork a grandchild that blocks until told to exit.
        const gcret = linux.fork();
        if (gcret == 0) {
            var gbuf: [1]u8 = undefined;
            _ = linux.read(gc_gate[0], &gbuf, 1);
            linux.exit(42);
        }

        // Tell the waiter the grandchild's PID.
        const gc_pid: i32 = @intCast(gcret);
        _ = linux.write(gc_pid_chan[1], std.mem.asBytes(&gc_pid), @sizeOf(i32));

        // Let the grandchild exit.
        const go = [_]u8{1};
        _ = linux.write(gc_gate[1], &go, 1);

        var result: [1]u8 = undefined;
        _ = linux.read(result_chan[0], &result, 1);
        _ = linux.write(to_parent[1], &result, 1);
        linux.exit(0);
    }

    const child_pid: linux.pid_t = @intCast(ret);
    try testing.expect(child_pid > 0);

    // Wait for the child to report the wait result.
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), linux.read(to_parent[0], &buf, 1));
    try testing.expectEqual(@as(u8, 1), buf[0]);

    try utest.expectWaitChild(child_pid, 0);
}

test "a thread is woken by the exit of its child while another thread is waiting for another child" {
    try utest.runChild(struct {
        const Waiter = struct {
            // Child PID.
            child: linux.pid_t,
            /// Written to once the child is reaped.
            done: i32,

            fn run(arg: usize) callconv(.c) u8 {
                const self: *const Waiter = @ptrFromInt(arg);
                var status: i32 = undefined;
                _ = linux.wait4(self.child, &status, 0, null);
                _ = linux.write(self.done, "x", 1);
                linux.exit(0);
            }
        };

        pub fn lambda() !void {
            var gate1: [2]i32 = undefined;
            var gate2: [2]i32 = undefined;
            var done1: [2]i32 = undefined;
            var done2: [2]i32 = undefined;
            for ([_]*[2]i32{ &gate1, &gate2, &done1, &done2 }) |pipe| {
                try testing.expectEqual(.SUCCESS, linux.errno(
                    linux.pipe2(pipe, .{}),
                ));
            }

            const waiter1: Waiter = .{ .child = forkBlocked(gate1), .done = done1[1] };
            const waiter2: Waiter = .{ .child = forkBlocked(gate2), .done = done2[1] };
            // Terminate the first children even on failure.
            defer _ = linux.write(gate1[1], "x", 1);

            // The first thread starts waiting before the second one.
            _ = try utest.task.spawnThread(Waiter.run, @intFromPtr(&waiter1));
            utest.sleepMs(50);
            _ = try utest.task.spawnThread(Waiter.run, @intFromPtr(&waiter2));
            utest.sleepMs(50);

            // Terminate the second children.
            _ = linux.write(gate2[1], "x", 1);
            // Check if the second parent has woken.
            var fds = [_]linux.pollfd{.{ .fd = done2[0], .events = linux.POLL.IN, .revents = 0 }};
            try testing.expectEqual(1, linux.poll(&fds, fds.len, 1000));
        }
    });
}

test "wait4 fails with EINTR when signaled" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var gate: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(
                linux.pipe2(&gate, .{}),
            ));

            const child = forkBlocked(gate);
            const sender = try utest.signalParentLater(.{});

            var status: i32 = undefined;
            try testing.expectEqual(.INTR, linux.errno(
                linux.wait4(child, &status, 0, null),
            ));

            _ = linux.write(gate[1], "x", 1);
            try utest.expectWaitChild(child, 0);
            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "wait4 is restarted with SA_RESTART" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            var gate: [2]i32 = undefined;
            try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&gate, .{})));

            const child = forkBlocked(gate);
            const sender = try utest.signalParentLater(.{ .flags = linux.SA.RESTART });

            const releaser = linux.fork();
            if (releaser == 0) {
                // Wait until the parent starts waiting and is interrupted.
                utest.sleepMs(150);
                // Terminate `child`.
                _ = linux.write(gate[1], "x", 1);

                linux.exit_group(0);
            }

            // Interrupted but restarted automatically.
            try utest.expectWaitChild(child, 0);

            try utest.expectWaitChild(sender, 0);
            try utest.expectWaitChild(@intCast(releaser), 0);
        }
    });
}

test "process blocked in wait4 can be terminated by SIGTERM" {
    var gate: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&gate, .{})));
    defer _ = linux.close(gate[0]);
    defer _ = linux.close(gate[1]);

    const ret = linux.fork();
    if (ret == 0) {
        const grandchild = forkBlocked(gate);
        var status: i32 = undefined;

        // This wait4 blocks and terminated by parent..
        _ = linux.wait4(grandchild, &status, 0, null);
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    utest.sleepMs(50); // give the time for child to start waiting.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.kill(child, .TERM),
    ));
    try utest.expectWaitChildSignaled(child, .TERM);

    // Terminate grandchild.
    _ = linux.write(gate[1], "x", 1);
}

// =============================================================
// Helpers
// =============================================================

/// Fork a child that exits once a byte is written to the pipe.
fn forkBlocked(gate: [2]i32) linux.pid_t {
    const ret = linux.fork();
    if (ret == 0) {
        var buf: [1]u8 = undefined;
        _ = linux.read(gate[0], &buf, 1);
        linux.exit_group(0);
    }
    return @intCast(ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
