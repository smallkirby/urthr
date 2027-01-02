// =============================================================
// fchmodat

test "syscall: fchmodat" {
    var t = try Test.init(.root);
    defer t.deinit();
    const path = try t.createFile("file", "");

    const ret = linux.fchmodat(linux.AT.FDCWD, path, 0o644);
    try utest.expectSuccess(ret);
}

test "fchmodat on a non-existent file fails with ENOENT" {
    const ret = linux.fchmodat(
        linux.AT.FDCWD,
        "/no-such-file",
        0o644,
    );
    try utest.expectErrno(.NOENT, ret);
}

test "fchmodat with an unopened dirfd fails with EBADF" {
    const ret = linux.fchmodat(999, "somefile", 0o644);
    try utest.expectErrno(.BADF, ret);
}

test "fchmodat with a negative dirfd that is not AT_FDCWD fails with EBADF" {
    const ret = linux.fchmodat(-2, "somefile", 0o644);
    try utest.expectErrno(.BADF, ret);
}

test "fchmodat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.fchmodat(@intCast(fd), "somefile", 0o644);
    try utest.expectErrno(.NOTDIR, ret);
}

test "fchmodat resolves relative to a directory fd" {
    var t = try Test.init(.root);
    defer t.deinit();
    _ = try t.createFile("file", "");

    const dirfd = try t.rootfd();
    const ret = linux.fchmodat(dirfd, "file", 0o644);
    try utest.expectSuccess(ret);
}

// =============================================================
// chmod

test "syscall: chmod" {
    var t = try Test.init(.root);
    defer t.deinit();
    const path = try t.createFile("file", "");

    const ret = linux.chmod(path, 0o644);
    try utest.expectSuccess(ret);
}

test "chmod on a non-existent file fails with ENOENT" {
    const ret = linux.chmod("/no-such-file", 0o644);
    try utest.expectErrno(.NOENT, ret);
}

test "chmod changes the permission bits" {
    var t = try Test.init(.root);
    defer t.deinit();
    const path = try t.path("file");

    const fd = linux.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
    }, 0o666);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    try utest.expectSuccess(linux.chmod(path, 0o600));

    var statxbuf: linux.Statx align(8) = undefined;
    try utest.expectSuccess(linux.statx(
        linux.AT.FDCWD,
        path,
        0,
        linux.STATX.BASIC_STATS,
        &statxbuf,
    ));
    try testing.expectEqual(@as(u16, 0o600), statxbuf.mode & 0o777);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
