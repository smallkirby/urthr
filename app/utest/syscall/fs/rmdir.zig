const dir_name = "dir1";
const file_name = "file1";
const nested_name = "sub1";
const noexist_name = "does-not-exist";

test "rmdir removes an empty directory" {
    const init = utest.getInit();

    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ dir_name, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.rmdir(Test.base_dir ++ dir_name);
    try utest.expectSuccess(ret);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openDir(init.io, dir_name, .{}),
    );
}

test "rmdir fails with ENOTEMPTY when the directory has entries" {
    const mkparent = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ dir_name, 0o755);
    try utest.expectSuccess(mkparent);

    const parent_fd = linux.open(Test.base_dir ++ dir_name, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(parent_fd);
    defer _ = linux.close(@intCast(parent_fd));

    const mkret = linux.mkdirat(@intCast(parent_fd), nested_name, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.rmdir(Test.base_dir ++ dir_name);
    try utest.expectErrno(.NOTEMPTY, ret);

    // cleanup
    const subret = linux.unlinkat(@intCast(parent_fd), nested_name, linux.AT.REMOVEDIR);
    try utest.expectSuccess(subret);
    const cleanup = linux.rmdir(Test.base_dir ++ dir_name);
    try utest.expectSuccess(cleanup);
}

test "rmdir fails with ENOTDIR when the target is not a directory" {
    const init = utest.getInit();
    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    const file = try dir.createFile(init.io, file_name, .{});
    file.close(init.io);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ file_name, 0);

    const ret = linux.rmdir(Test.base_dir ++ file_name);
    try utest.expectErrno(.NOTDIR, ret);
}

test "rmdir a non-existent path fails with ENOENT" {
    const ret = linux.rmdir(Test.base_dir ++ noexist_name);
    try utest.expectErrno(.NOENT, ret);
}

test "rmdir fails with EINVAL when the last component is dot" {
    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ dir_name, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.rmdir(Test.base_dir ++ dir_name ++ "/.");
    try utest.expectErrno(.INVAL, ret);

    const cleanup = linux.rmdir(Test.base_dir ++ dir_name);
    try utest.expectSuccess(cleanup);
}

test "rmdir fails with EBUSY when removing the filesystem root" {
    const ret = linux.rmdir("/"); // horrifying... XD
    try utest.expectErrno(.BUSY, ret);
}

test "cwd inside a removed directory tree keeps working" {
    const parent = Test.base_dir ++ "pdir1";
    const child = parent ++ "/cdir1";
    const tmp = Test.base_dir ++ "tmp1";

    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, parent, 0o755));
    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, child, 0o755));
    try utest.expectSuccess(linux.chdir(child));
    defer _ = linux.chdir(Test.base_dir);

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
    const dir = Test.base_dir ++ "rmdir2";
    const before = try getFreeInodes();

    // Cache negative dentry and then remove.
    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, dir, 0o755));
    try utest.expectErrno(.NOENT, linux.access(dir ++ "/" ++ noexist_name, linux.F_OK));
    try utest.expectSuccess(linux.rmdir(dir));

    try testing.expectEqual(before, try getFreeInodes());
}

test "lookup in a removed directory does not keep its inode" {
    const dir = Test.base_dir ++ "rmdir3";
    const before = try getFreeInodes();

    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, dir, 0o755));
    try utest.expectSuccess(linux.chdir(dir));
    defer _ = linux.chdir(Test.base_dir);
    try utest.expectSuccess(linux.rmdir(dir));
    try utest.expectErrno(.NOENT, linux.access(noexist_name, linux.F_OK));
    try utest.expectSuccess(linux.chdir(Test.base_dir));

    try testing.expectEqual(before, try getFreeInodes());
}

test "unlinkat with AT_REMOVEDIR removes an empty directory relative to a directory fd" {
    const init = utest.getInit();
    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);

    const mkret = linux.mkdirat(@intCast(dir.handle), dir_name, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.unlinkat(@intCast(dir.handle), dir_name, linux.AT.REMOVEDIR);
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
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(Test.base_dir), @intFromPtr(&buf)));
    return buf[6]; // f_ffree
}

test "rmdir updates the times of the parent directory" {
    const dir = Test.base_dir ++ "tmsdir";
    const sub = dir ++ "/sub";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);
    try utest.expectSuccess(linux.mkdir(sub, 0o755));
    defer _ = linux.rmdir(sub);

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
