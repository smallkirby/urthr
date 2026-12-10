test "/proc/meminfo can be read in chunks and re-read after rewinding" {
    const fd = linux.open("/proc/meminfo", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));

    for (0..2) |_| {
        // Read by 5-byte chunks.
        var buf: [256]u8 = undefined;
        var len: usize = 0;
        while (true) {
            const n = linux.read(@intCast(fd), buf[len..].ptr, @min(5, buf.len - len));
            try testing.expectEqual(.SUCCESS, linux.errno(n));
            if (n == 0) break;
            len += n;
        }

        // Check the content.
        try testing.expectEqualStrings("MemTotal:", buf[0..@min(len, "MemTotal:".len)]);
        try testing.expect(std.mem.find(u8, buf[0..len], "\nMemFree:") != null);
        try testing.expectEqualStrings(" kB\n", buf[len -| " kB\n".len..len]);

        // Seek back to the beginning.
        try testing.expectEqual(0, linux.lseek(@intCast(fd), 0, linux.SEEK.SET));
    }
}

test "/proc/self is a link to the directory of the calling process" {
    var expected_buf: [16]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "{d}", .{linux.getpid()});

    var buf: [16]u8 = undefined;
    const n = linux.readlink("/proc/self", &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(n));
    try testing.expectEqualStrings(expected, buf[0..n]);
}

test "/proc lists the directory of the calling process" {
    var expected_buf: [16]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "{d}", .{linux.getpid()});

    const fd = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));

    var buf: [64]u8 align(@alignOf(linux.dirent64)) = undefined;
    var found: usize = 0;
    while (true) {
        const len = linux.getdents64(@intCast(fd), &buf, buf.len);
        try testing.expectEqual(.SUCCESS, linux.errno(len));
        if (len == 0) break;

        var off: usize = 0;
        while (off < len) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
            if (std.mem.eql(u8, name, expected)) found += 1;
            off += ent.reclen;
        }
    }
    try testing.expectEqual(1, found);
}

test "/proc/<pid> exists only while the process is alive" {
    var gate: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&gate, .{})));
    defer _ = linux.close(gate[0]);
    defer _ = linux.close(gate[1]);

    const ret = linux.fork();
    if (ret == 0) {
        var byte: [1]u8 = undefined;
        _ = linux.read(gate[0], &byte, 1);
        linux.exit_group(0);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    var path_buf: [32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{child}, 0);
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    // PID directory exists while the child is alive.
    const alive = linux.readlink(path, &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(alive));
    try testing.expectEqualStrings(utest.myname, buf[0..alive]);

    // Terminate the child.
    _ = linux.write(gate[1], "x", 1);
    try utest.expectWaitChild(child, 0);

    // PID directory no longer exists after the child has terminated.
    const dead = linux.readlink(path, &buf, buf.len);
    try testing.expectEqual(.NOENT, linux.errno(dead));
}

test "/proc/self/fd/<fd> is a link to the open file" {
    const fd = linux.open("/proc/meminfo", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));

    var path_buf: [32]u8 = undefined;
    const path = try fdpath(fd, &path_buf);

    // The link points to the opened file.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const opened = linux.readlink(path, &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(opened));
    try testing.expectEqualStrings("/proc/meminfo", buf[0..opened]);

    // The link no longer exists after the descriptor is closed.
    try testing.expectEqual(.SUCCESS, linux.errno(linux.close(@intCast(fd))));
    const closed = linux.readlink(path, &buf, buf.len);
    try testing.expectEqual(.NOENT, linux.errno(closed));
}

test "/proc/self/fd lists the open descriptors" {
    const fd = linux.fcntl(0, linux.F.DUPFD, 32);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    var opened = true;
    defer if (opened) {
        _ = linux.close(@intCast(fd));
    };

    var expected_buf: [16]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "{d}", .{fd});

    // Listed while the descriptor is open.
    try testing.expectEqual(1, try countFdEntry(expected));

    // Not listed after the descriptor is closed.
    try testing.expectEqual(.SUCCESS, linux.errno(linux.close(@intCast(fd))));
    opened = false;
    try testing.expectEqual(0, try countFdEntry(expected));
}

// =============================================================
// Helpers
// =============================================================

/// Construct a path /proc/self/fd/<fd>.
fn fdpath(fd: usize, buf: []u8) ![*:0]const u8 {
    return try std.fmt.bufPrintSentinel(buf, "/proc/self/fd/{d}", .{fd}, 0);
}

/// Count the entries named `name` in /proc/self/fd.
fn countFdEntry(name: []const u8) !usize {
    const io = utest.getInit().io;
    const dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{
        .iterate = true,
    });
    defer dir.close(io);

    var found: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) found += 1;
    }
    return found;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const utest = @import("utest");
