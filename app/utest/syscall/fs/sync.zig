test "fsync on a written regular file succeeds" {
    const fd = try utest.fs.createfd(path);
    defer cleanup(fd);

    try testing.expectEqual(@as(usize, 4), linux.write(fd, "abcd", 4));
    try utest.expectSuccess(linux.fsync(fd));
}

test "fdatasync on a written regular file succeeds" {
    const fd = try utest.fs.createfd(path);
    defer cleanup(fd);

    try testing.expectEqual(@as(usize, 4), linux.write(fd, "abcd", 4));
    try utest.expectSuccess(linux.fdatasync(fd));
}

test "fsync does not change the file content" {
    const fd = try utest.fs.createfd(path);
    defer cleanup(fd);

    try testing.expectEqual(@as(usize, 4), linux.write(fd, "abcd", 4));
    try utest.expectSuccess(linux.fsync(fd));

    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.lseek(fd, 0, linux.SEEK.SET));
    try testing.expectEqual(@as(usize, 4), linux.read(fd, &buf, buf.len));
    try testing.expectEqualStrings("abcd", &buf);
}

test "fsync with an unopened fd fails with EBADF" {
    try utest.expectErrno(.BADF, linux.fsync(999));
    try utest.expectErrno(.BADF, linux.fdatasync(999));
}

test "fsync on a pipe fails with EINVAL" {
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    try utest.expectErrno(.INVAL, linux.fsync(fds[1]));
}

test "syncfs on a regular file succeeds" {
    const fd = try utest.fs.createfd(path);
    defer cleanup(fd);

    try testing.expectEqual(@as(usize, 4), linux.write(fd, "abcd", 4));
    try utest.expectSuccess(linux.syncfs(fd));
}

test "syncfs with an unopened fd fails with EBADF" {
    try utest.expectErrno(.BADF, linux.syncfs(999));
}

test "sync succeeds" {
    const fd = try utest.fs.createfd(path);
    defer cleanup(fd);

    try testing.expectEqual(@as(usize, 4), linux.write(fd, "abcd", 4));
    linux.sync();
}

test "file size does not shrink while the file is being synced" {
    const size = 8 * 1024 * 1024;
    const chunk: [0x1000]u8 = @splat('A');

    for (0..4) |_| {
        const fd = try utest.fs.createfd(path);
        defer cleanup(fd);

        var written: usize = 0;
        while (written < size) : (written += chunk.len) {
            try testing.expectEqual(chunk.len, linux.write(fd, &chunk, chunk.len));
        }

        const ret = linux.fork();
        if (ret == 0) {
            linux.sync();
            linux.exit_group(0);
        }
        try testing.expect(@as(isize, @bitCast(ret)) > 0);

        // Try to check if the file size shrinks while the child is syncing.
        var status: i32 = undefined;
        var shrunk = false;
        while (linux.wait4(@intCast(ret), &status, linux.W.NOHANG, null) == 0) {
            if (linux.lseek(fd, 0, linux.SEEK.END) != size) shrunk = true;
        }
        try testing.expectEqual(0, status);
        try testing.expect(!shrunk);
    }
}

// =============================================================
// Helpers
// =============================================================

const path = "/synct1";

fn cleanup(fd: i32) void {
    _ = linux.close(fd);
    _ = linux.unlink(path);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
