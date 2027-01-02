const dir_name = "dir1";
const file_name = "file1";
const nested_name = "sub1";
const noexist_name = "does-not-exist";

test "rmdir removes an empty directory" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const dir_path = try t.createDir(dir_name);

    const ret = linux.rmdir(dir_path);
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openDir(init.io, dir_name, .{}),
    );
}

test "rmdir fails with ENOTEMPTY when the directory has entries" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir_path = try t.createDir(dir_name);
    _ = try t.createDir(dir_name ++ "/" ++ nested_name);

    const ret = linux.rmdir(dir_path);
    try utest.expectErrno(.NOTEMPTY, ret);
}

test "rmdir fails with ENOTDIR when the target is not a directory" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    const file = try dir.createFile(init.io, file_name, .{});
    file.close(init.io);

    const ret = linux.rmdir(try t.path(file_name));
    try utest.expectErrno(.NOTDIR, ret);
}

test "rmdir a non-existent path fails with ENOENT" {
    const ret = linux.rmdir("/" ++ noexist_name);
    try utest.expectErrno(.NOENT, ret);
}

test "rmdir fails with EINVAL when the last component is dot" {
    var t = try Test.init(.root);
    defer t.deinit();

    _ = try t.createDir(dir_name);

    const ret = linux.rmdir(try t.path(dir_name ++ "/."));
    try utest.expectErrno(.INVAL, ret);
}

test "rmdir fails with EBUSY when removing the filesystem root" {
    const ret = linux.rmdir("/"); // horrifying... XD
    try utest.expectErrno(.BUSY, ret);
}

test "cwd inside a removed directory tree keeps working" {
    var t = try Test.init(.root);
    defer t.deinit();

    const parent = try t.createDir("pdir1");
    const child = try t.createDir("pdir1/cdir1");
    const tmp = try t.path("tmp1");

    try utest.expectSuccess(linux.chdir(child));
    defer _ = linux.chdir(t.root);

    // Remove the child and parent while CWD is inside the child.
    try utest.expectSuccess(linux.rmdir(child));
    try utest.expectSuccess(linux.rmdir(parent));

    // Churn directory entries so that a freed ancestor is likely be reused.
    for (0..4) |_| {
        try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, tmp, 0o755));
        try utest.expectSuccess(linux.rmdir(tmp));
    }

    // Behavior of ".." and getcwd() here is unspecified.
    const rc = linux.chdir("..");
    try testing.expect(linux.errno(rc) == .SUCCESS or linux.errno(rc) == .NOENT);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = linux.getcwd(&buf, buf.len);
}

test "rmdir releases the inode of a directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.path("rmdir2");
    const before = try getFreeInodes();

    // Cache negative dentry and then remove.
    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, dir, 0o755));
    try utest.expectErrno(.NOENT, linux.access(try t.path("rmdir2/" ++ noexist_name), linux.F_OK));
    try utest.expectSuccess(linux.rmdir(dir));

    try testing.expectEqual(before, try getFreeInodes());
}

test "lookup in a removed directory does not keep its inode" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.path("rmdir3");
    const before = try getFreeInodes();

    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, dir, 0o755));
    try utest.expectSuccess(linux.chdir(dir));
    defer _ = linux.chdir(t.root);
    try utest.expectSuccess(linux.rmdir(dir));
    try utest.expectErrno(.NOENT, linux.access(noexist_name, linux.F_OK));
    try utest.expectSuccess(linux.chdir(t.root));

    try testing.expectEqual(before, try getFreeInodes());
}

test "unlinkat with AT_REMOVEDIR removes an empty directory relative to a directory fd" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };

    const mkret = linux.mkdirat(dir.handle, dir_name, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.unlinkat(dir.handle, dir_name, linux.AT.REMOVEDIR);
    try utest.expectSuccess(ret);

    try testing.expectError(
        error.FileNotFound,
        dir.openDir(init.io, dir_name, .{}),
    );
}

test "unlinkat with AT_REMOVEDIR and an unopened dirfd fails with EBADF" {
    const ret = linux.unlinkat(999, dir_name, linux.AT.REMOVEDIR);
    try utest.expectErrno(.BADF, ret);
}

// =============================================================
// Helpers
// =============================================================

/// Get the number of free inodes of the filesystem under test.
fn getFreeInodes() !u64 {
    var buf: [15]u64 = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&buf)));
    return buf[6]; // f_ffree
}

test "rmdir updates the times of the parent directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.createDir("tmsdir");
    const sub = try t.createDir("tmsdir/sub");

    const before = try fs.resetDirTimes(dir);
    try utest.expectSuccess(linux.rmdir(sub));
    try fs.expectDirTimesUpdated(dir, before);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const fs = utest.fs;
const Test = fs.Test;
