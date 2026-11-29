test "a live orphan is reparented to init" {
    var ppid_pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&ppid_pipe, .{})));
    defer _ = linux.close(ppid_pipe[0]);
    var release_pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&release_pipe, .{})));
    defer _ = linux.close(release_pipe[1]);

    const child = linux.fork();
    if (child == 0) {
        const grandchild = linux.fork();
        if (grandchild == 0) {
            // Wait until the parent has exited.
            _ = linux.close(release_pipe[1]);
            var buf: [1]u8 = undefined;
            _ = linux.read(release_pipe[0], &buf, buf.len);

            const ppid: u32 = @intCast(linux.getppid());
            _ = linux.write(ppid_pipe[1], std.mem.asBytes(&ppid), @sizeOf(u32));
            linux.exit_group(0);
        }

        // Exit without waiting for the grandchild.
        linux.exit_group(0);
    }
    _ = linux.close(ppid_pipe[1]);
    _ = linux.close(release_pipe[0]);

    try utest.expectWaitChild(@intCast(child), 0);
    // The grandchild is reparented to init now. //

    // Let the grandchild know it can proceed.
    try testing.expectEqual(1, linux.write(release_pipe[1], "x", 1));

    const init_tgid = 1;
    var ppid: u32 = 0;
    try testing.expectEqual(
        @sizeOf(u32),
        linux.read(ppid_pipe[0], std.mem.asBytes(&ppid), @sizeOf(u32)),
    );
    try testing.expectEqual(init_tgid, ppid);
}

test "zombie orphan does not break the exit of its parent" {
    var exit_pipe: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&exit_pipe, .{})));

    const child = linux.fork();
    if (child == 0) {
        const grandchild = linux.fork();
        if (grandchild == 0) {
            linux.exit_group(0);
        }

        // Wait until the grandchild exits.
        _ = linux.close(exit_pipe[1]);
        var buf: [1]u8 = undefined;
        _ = linux.read(exit_pipe[0], &buf, buf.len);
        sleepMs(50);

        // Exit without waiting for the grandchild.
        linux.exit_group(0);
    }
    _ = linux.close(exit_pipe[0]);
    _ = linux.close(exit_pipe[1]);

    try utest.expectWaitChild(@intCast(child), 0);
}

// =============================================================
// Helpers
// =============================================================

fn sleepMs(ms: u64) void {
    const req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
