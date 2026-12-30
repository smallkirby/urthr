// =============================================================
// symlink / symlinkat

test "symlinkat a new name on the FAT32 root fails with EPERM" {
    try utest.skipUnlessFat32(Test.base_dir);

    const ret = linux.symlinkat(
        "target1",
        linux.AT.FDCWD,
        Test.base_dir ++ "symlnk1",
    );
    try utest.expectErrno(.PERM, ret);
}

test "symlink (cwd-relative) also fails with EPERM on the FAT32 root" {
    try utest.skipUnlessFat32(Test.base_dir);

    const ret = linux.symlink("target1", Test.base_dir ++ "symlnk2");
    try utest.expectErrno(.PERM, ret);
}

test "symlinkat over an existing name fails with EEXIST" {
    const init = utest.getInit();
    var t = Test.init();

    const wfile = try t.createFile();
    wfile.close(init.io);
    defer t.deleteFile();

    const ret = linux.symlinkat(
        "target1",
        linux.AT.FDCWD,
        Test.base_dir ++ Test.file_name,
    );
    try utest.expectErrno(.EXIST, ret);
}

test "symlinkat to a non-existent parent directory fails with ENOENT" {
    const ret = linux.symlinkat(
        "target1",
        linux.AT.FDCWD,
        Test.base_dir ++ "nosuchdir/symlnk3",
    );
    try utest.expectErrno(.NOENT, ret);
}

test "symlinkat with an unopened dirfd fails with EBADF" {
    const ret = linux.symlinkat("target1", 999, "symlnk4");
    try utest.expectErrno(.BADF, ret);
}

test "symlinkat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.symlinkat("target1", @intCast(fd), "symlnk5");
    try utest.expectErrno(.NOTDIR, ret);
}

// =============================================================
// readlink / readlinkat

test "readlinkat resolves /proc/self/exe to the running executable" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const ret = linux.readlinkat(
        linux.AT.FDCWD,
        "/proc/self/exe",
        &buf,
        buf.len,
    );
    try utest.expectSuccess(ret);
    const n: usize = @intCast(ret);
    try testing.expectEqualStrings(utest.myname, buf[0..n]);
}

test "readlinkat on a regular file fails with EINVAL" {
    const init = utest.getInit();
    var t = Test.init();

    const wfile = try t.createFile();
    wfile.close(init.io);
    defer t.deleteFile();

    var buf: [64]u8 = undefined;
    const ret = linux.readlinkat(
        linux.AT.FDCWD,
        Test.base_dir ++ Test.file_name,
        &buf,
        buf.len,
    );
    try utest.expectErrno(.INVAL, ret);
}

test "readlink fails with EINVAL on a regular file" {
    const init = utest.getInit();
    var t = Test.init();

    const wfile = try t.createFile();
    wfile.close(init.io);
    defer t.deleteFile();

    var buf: [64]u8 = undefined;
    const ret = linux.readlink(
        Test.base_dir ++ Test.file_name,
        &buf,
        buf.len,
    );
    try utest.expectErrno(.INVAL, ret);
}

test "readlinkat on a non-existent path fails with ENOENT" {
    var buf: [64]u8 = undefined;
    const ret = linux.readlinkat(
        linux.AT.FDCWD,
        Test.base_dir ++ "no-such-symlink",
        &buf,
        buf.len,
    );
    try utest.expectErrno(.NOENT, ret);
}

test "readlinkat with an unopened dirfd fails with EBADF" {
    var buf: [64]u8 = undefined;
    const ret = linux.readlinkat(
        999,
        "symlnk",
        &buf,
        buf.len,
    );
    try utest.expectErrno(.BADF, ret);
}

test "readlinkat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    var buf: [64]u8 = undefined;
    const ret = linux.readlinkat(
        @intCast(fd),
        "symlnk",
        &buf,
        buf.len,
    );
    try utest.expectErrno(.NOTDIR, ret);
}

// =============================================================
// open through a dangling symlink

test "open with O_CREAT creates the target of a dangling symlink" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    try utest.expectSuccess(linux.mkdir(mnt ++ "/d", 0o755));
    try utest.expectSuccess(linux.symlink("t", mnt ++ "/d/l"));

    const fd = try utest.fs.openfd(mnt ++ "/d/l", .{ .ACCMODE = .WRONLY, .CREAT = true });
    defer _ = linux.close(fd);
    try testing.expectEqual(1, linux.write(fd, "x", 1));

    const stx = try utest.fs.statx(mnt ++ "/d/t", linux.AT.SYMLINK_NOFOLLOW);
    try testing.expect(linux.S.ISREG(stx.mode));
    try testing.expectEqual(1, stx.size);
}

test "open with O_CREAT follows a chain of symlinks to a missing file" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    try utest.expectSuccess(linux.symlink(mnt ++ "/t", mnt ++ "/l1"));
    try utest.expectSuccess(linux.symlink("l1", mnt ++ "/l2"));

    const fd = try utest.fs.openfd(mnt ++ "/l2", .{ .ACCMODE = .WRONLY, .CREAT = true });
    _ = linux.close(fd);

    const stx = try utest.fs.statx(mnt ++ "/t", linux.AT.SYMLINK_NOFOLLOW);
    try testing.expect(linux.S.ISREG(stx.mode));
}

test "open with O_CREAT and O_EXCL on a dangling symlink fails with EEXIST" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    try utest.expectSuccess(linux.symlink("t", mnt ++ "/l"));
    try utest.expectErrno(.EXIST, linux.open(
        mnt ++ "/l",
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
        0o644,
    ));
    try utest.expectErrno(.NOENT, linux.access(mnt ++ "/t", linux.F_OK));
}

test "open with O_CREAT fails with ENOENT when the target directory is missing" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    try utest.expectSuccess(linux.symlink("nodir/t", mnt ++ "/l"));
    try utest.expectErrno(.NOENT, linux.open(
        mnt ++ "/l",
        .{ .ACCMODE = .WRONLY, .CREAT = true },
        0o644,
    ));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
const Tmpfs = utest.fs.Tmpfs;
const mnt = Tmpfs.mnt;
