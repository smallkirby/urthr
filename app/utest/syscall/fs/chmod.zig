// =============================================================
// fchmodat

test "syscall: fchmodat" {
    const init = utest.getInit();
    var t = Test.init();

    const file = try t.createFile();
    defer t.deleteFile();
    defer file.close(init.io);

    const ret = linux.fchmodat(linux.AT.FDCWD, Test.base_dir ++ Test.file_name, 0o644);
    try utest.expectSuccess(ret);
}

test "fchmodat on a non-existent file fails with ENOENT" {
    const ret = linux.fchmodat(
        linux.AT.FDCWD,
        Test.base_dir ++ "/no-such-file",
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
    const init = utest.getInit();
    var t = Test.init();

    const file = try t.createFile();
    defer t.deleteFile();
    defer file.close(init.io);

    const dir = try std.Io.Dir.openDirAbsolute(
        init.io,
        Test.base_dir,
        .{},
    );
    defer dir.close(init.io);

    const ret = linux.fchmodat(@intCast(dir.handle), Test.file_name, 0o644);
    try utest.expectSuccess(ret);
}

// =============================================================
// chmod

test "syscall: chmod" {
    const init = utest.getInit();
    var t = Test.init();

    const file = try t.createFile();
    defer t.deleteFile();
    defer file.close(init.io);

    const ret = linux.chmod(Test.base_dir ++ Test.file_name, 0o644);
    try utest.expectSuccess(ret);
}

test "chmod on a non-existent file fails with ENOENT" {
    const ret = linux.chmod(Test.base_dir ++ "/no-such-file", 0o644);
    try utest.expectErrno(.NOENT, ret);
}

test "chmod changes the permission bits" {
    const path = Test.base_dir ++ "chmod1";
    const fd = linux.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true },
        0o666,
    );
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));
    defer _ = linux.unlink(path);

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
