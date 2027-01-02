test "mount proc onto a fresh directory succeeds and exposes proc files" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const dir_path = try t.createDir("mountt1");
    const file_path = try t.path("mountt1/meminfo");

    const mount_ret = linux.mount("proc", dir_path, "proc", 0, 0);
    try utest.expectSuccess(mount_ret);
    defer _ = linux.umount2(dir_path, 0);

    var file = try std.Io.Dir.openFileAbsolute(init.io, file_path, .{});
    file.close(init.io);
}

test "mount on an already-mounted directory stacks and succeeds" {
    const mount_ret = linux.mount("proc", "/proc", "proc", 0, 0);
    try utest.expectSuccess(mount_ret);
}

test "mount with an unknown filesystem type fails with ENODEV" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir_path = try t.createDir("mountt2");
    const mount_ret = linux.mount("none", dir_path, "nosuchfs", 0, 0);
    try utest.expectErrno(.NODEV, mount_ret);
}

test "mount on a non-existent target fails with ENOENT" {
    const mount_ret = linux.mount("proc", "/mountnoexist", "proc", 0, 0);
    try utest.expectErrno(.NOENT, mount_ret);
}

test "mount with MS_REMOUNT succeeds" {
    const mount_ret = linux.mount(null, "/", null, linux.MS.REMOUNT, 0);
    try utest.expectSuccess(mount_ret);
}

test "mount tmpfs with size= limits the capacity" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.createDir("mount");
    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=16m")));
    defer _ = linux.umount2(dir, 0);

    // FS size reported by statfs reflects the requested size.
    var st: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&st)));
    try testing.expectEqual(16 * 1024 * 1024 / 4096, st.f_blocks);

    // Can write up to the requested size limit.
    const fd = linux.open(try t.path("mount/f"), .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    }, 0o644);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));
    try testing.expectEqual(1, linux.pwrite(@intCast(fd), "x", 1, 16 * 1024 * 1024 - 1));
    try utest.expectErrno(.NOSPC, linux.pwrite(@intCast(fd), "x", 1, 16 * 1024 * 1024));
}

test "mount tmpfs accepts size suffixes and rejects malformed options" {
    var t = try Test.init(.root);
    defer t.deinit();
    const dir = try t.createDir("mountt4");

    try utest.expectErrno(
        .INVAL,
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=abc")),
    );
    try utest.expectErrno(
        .INVAL,
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("dne=1")),
    );
    try utest.expectErrno(
        .INVAL,
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=101%")),
    );

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=64k,mode=0700")));
    defer _ = linux.umount2(dir, 0);

    var st: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&st)));
    try testing.expectEqual(16, st.f_blocks);
}

test "mount tmpfs with mode= sets the permission of the root" {
    var t = try Test.init(.root);
    defer t.deinit();
    const dir = try t.createDir("mountt5");

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("mode=0750,uid=1,gid=2")));
    defer _ = linux.umount2(dir, 0);

    const stx = try utest.fs.statx(dir, 0);
    try testing.expectEqual(0o750, stx.mode & 0o7777);
    try testing.expectEqual(1, stx.uid);
    try testing.expectEqual(2, stx.gid);
}

test "mount with MS_RDONLY rejects modifications with EROFS" {
    var t = try Test.init(.root);
    defer t.deinit();

    const subdir_path = try t.path("mountt6/d");
    const file_path = try t.path("mountt6/f");
    const dir = try t.createDir("mountt6");

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, 0));
    defer _ = linux.umount2(dir, 0);
    const fd = linux.open(file_path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    }, 0o644);
    try utest.expectSuccess(fd);
    _ = linux.close(@intCast(fd));

    // Remount as read-only.
    try utest.expectSuccess(linux.mount(null, dir, null, linux.MS.REMOUNT | linux.MS.RDONLY, 0));
    try utest.expectErrno(.ROFS, linux.mkdir(subdir_path, 0o755));
    try utest.expectErrno(.ROFS, linux.open(try t.path("mountt6/g"), .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644));
    try utest.expectErrno(.ROFS, linux.open(file_path, .{ .ACCMODE = .WRONLY }, 0));
    try utest.expectErrno(.ROFS, linux.unlink(file_path));
    try utest.expectErrno(.ROFS, linux.rename(file_path, try t.path("mountt6/h")));
    try utest.expectErrno(.ROFS, linux.chmod(file_path, 0o600));
    try utest.expectErrno(.ROFS, linux.chown(file_path, 1, 1));
    try utest.expectErrno(.ROFS, linux.utimensat(linux.AT.FDCWD, file_path, null, 0));

    // Reading is still possible.
    const rfd = linux.open(file_path, .{ .ACCMODE = .RDONLY }, 0);
    try utest.expectSuccess(rfd);
    _ = linux.close(@intCast(rfd));

    // Remount as read-write.
    try utest.expectSuccess(linux.mount(null, dir, null, linux.MS.REMOUNT, 0));
    try utest.expectSuccess(linux.mkdir(subdir_path, 0o755));
    try utest.expectSuccess(linux.rmdir(subdir_path));
    try utest.expectSuccess(linux.unlink(file_path));
}

// =============================================================
// Helpers
// =============================================================

/// Linux compliant structure.
const Statfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
