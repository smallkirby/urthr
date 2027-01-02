test "syscall: write" {
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const fd = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDWR,
    }, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const content = "urthr";
    const ret = linux.write(@intCast(fd), content, content.len);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, content.len), ret);
}

test "with an unopened fd fails with EBADF" {
    const content = "urthr";
    const ret = linux.write(999, content, content.len);
    try utest.expectErrno(.BADF, ret);
}

test "with a negative fd fails with EBADF" {
    const content = "urthr";
    const ret = linux.write(-1, content, content.len);
    try utest.expectErrno(.BADF, ret);
}

test "writing to a directory fd fails with EBADF" {
    const fd = linux.openat(linux.AT.FDCWD, "/", .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const content = "x";
    const ret = linux.write(@intCast(fd), content, content.len);
    try utest.expectErrno(.BADF, ret);
}

test "writing to a read-only-opened file fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const fd = linux.openat(linux.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
    }, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const content = "x";
    const ret = linux.write(@intCast(fd), content, content.len);
    try utest.expectErrno(.BADF, ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
