test "mount proc onto a fresh directory succeeds and exposes proc files" {
    const init = utest.getInit();
    const dir_path = Test.base_dir ++ "mountt1";
    const file_path = Test.base_dir ++ "mountt1/meminfo";

    const mkdir_ret = linux.mkdir(dir_path, 0o755);
    try utest.expectSuccess(mkdir_ret);
    defer _ = linux.rmdir(dir_path);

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
    const dir_path = Test.base_dir ++ "mountt2";

    const mkdir_ret = linux.mkdir(dir_path, 0o755);
    try utest.expectSuccess(mkdir_ret);
    defer _ = linux.rmdir(dir_path);

    const mount_ret = linux.mount("none", dir_path, "nosuchfs", 0, 0);
    try testing.expectEqual(.NODEV, linux.errno(mount_ret));
}

test "mount on a non-existent target fails with ENOENT" {
    const mount_ret = linux.mount("proc", Test.base_dir ++ "mountnoexist", "proc", 0, 0);
    try testing.expectEqual(.NOENT, linux.errno(mount_ret));
}

test "mount with MS_REMOUNT succeeds" {
    const mount_ret = linux.mount(null, "/", null, linux.MS.REMOUNT, 0);
    try utest.expectSuccess(mount_ret);
}

test "mount tmpfs with size= limits the capacity" {
    const dir = Test.base_dir ++ "mount";
    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=16m")));
    defer _ = linux.umount2(dir, 0);

    // FS size reported by statfs reflects the requested size.
    var st: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir), @intFromPtr(&st)));
    try testing.expectEqual(16 * 1024 * 1024 / 4096, st.f_blocks);

    // Can write up to the requested size limit.
    const fd = linux.open(dir ++ "/f", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));
    try testing.expectEqual(1, linux.pwrite(@intCast(fd), "x", 1, 16 * 1024 * 1024 - 1));
    try testing.expectEqual(.NOSPC, linux.errno(linux.pwrite(@intCast(fd), "x", 1, 16 * 1024 * 1024)));
}

test "mount tmpfs accepts size suffixes and rejects malformed options" {
    const dir = Test.base_dir ++ "mountt4";
    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    try testing.expectEqual(.INVAL, linux.errno(
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=abc")),
    ));
    try testing.expectEqual(.INVAL, linux.errno(
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("dne=1")),
    ));
    try testing.expectEqual(.INVAL, linux.errno(
        linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=101%")),
    ));

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("size=64k,mode=0700")));
    defer _ = linux.umount2(dir, 0);

    var st: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(dir), @intFromPtr(&st)));
    try testing.expectEqual(16, st.f_blocks);
}

test "mount tmpfs with mode= sets the permission of the root" {
    const dir = Test.base_dir ++ "mountt5";
    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, @intFromPtr("mode=0750,uid=1,gid=2")));
    defer _ = linux.umount2(dir, 0);

    var stx: linux.Statx = undefined;
    try utest.expectSuccess(linux.statx(linux.AT.FDCWD, dir, 0, .{
        .MODE = true,
        .UID = true,
        .GID = true,
    }, &stx));
    try testing.expectEqual(0o750, stx.mode & 0o7777);
    try testing.expectEqual(1, stx.uid);
    try testing.expectEqual(2, stx.gid);
}

test "mount with MS_RDONLY rejects modifications with EROFS" {
    const dir = Test.base_dir ++ "mountt6";
    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    try utest.expectSuccess(linux.mount("tmpfs", dir, "tmpfs", 0, 0));
    defer _ = linux.umount2(dir, 0);
    const fd = linux.open(dir ++ "/f", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    }, 0o644);
    try utest.expectSuccess(fd);
    _ = linux.close(@intCast(fd));

    // Remount as read-only.
    try utest.expectSuccess(linux.mount(null, dir, null, linux.MS.REMOUNT | linux.MS.RDONLY, 0));
    try testing.expectEqual(.ROFS, linux.errno(linux.mkdir(dir ++ "/d", 0o755)));
    try testing.expectEqual(.ROFS, linux.errno(linux.open(dir ++ "/g", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644)));
    try testing.expectEqual(.ROFS, linux.errno(linux.open(dir ++ "/f", .{ .ACCMODE = .WRONLY }, 0)));
    try testing.expectEqual(.ROFS, linux.errno(linux.unlink(dir ++ "/f")));
    try testing.expectEqual(.ROFS, linux.errno(linux.rename(dir ++ "/f", dir ++ "/h")));
    try testing.expectEqual(.ROFS, linux.errno(linux.chmod(dir ++ "/f", 0o600)));
    try testing.expectEqual(.ROFS, linux.errno(linux.chown(dir ++ "/f", 1, 1)));
    try testing.expectEqual(.ROFS, linux.errno(linux.utimensat(linux.AT.FDCWD, dir ++ "/f", null, 0)));

    // Reading is still possible.
    const rfd = linux.open(dir ++ "/f", .{ .ACCMODE = .RDONLY }, 0);
    try utest.expectSuccess(rfd);
    _ = linux.close(@intCast(rfd));

    // Remount as read-write.
    try utest.expectSuccess(linux.mount(null, dir, null, linux.MS.REMOUNT, 0));
    try utest.expectSuccess(linux.mkdir(dir ++ "/d", 0o755));
    try utest.expectSuccess(linux.rmdir(dir ++ "/d"));
    try utest.expectSuccess(linux.unlink(dir ++ "/f"));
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
