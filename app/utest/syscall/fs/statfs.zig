test "statfs on tmpfs reports its capacity and usage" {
    var t = try Test.init(.tmpfs);
    defer t.deinit();

    const empty = try statfs(t.root);
    try testing.expectEqual(0x01021994, empty.f_type);
    try testing.expectEqual(4096, empty.f_bsize);
    try testing.expect(empty.f_blocks > 0);
    try testing.expectEqual(empty.f_blocks, empty.f_bfree);
    try testing.expectEqual(empty.f_bfree, empty.f_bavail);
    try testing.expect(empty.f_namelen > 0);

    // Allocating pages consumes free blocks.
    const fd = linux.open(try t.path("f"), .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    }, 0o644);
    try utest.expectSuccess(fd);
    const file: i32 = @intCast(fd);
    defer _ = linux.close(file);
    const data: [3 * 4096]u8 = @splat(1);
    try testing.expectEqual(data.len, linux.write(file, &data, data.len));

    const used = try statfs(t.root);
    try testing.expectEqual(empty.f_blocks, used.f_blocks);
    try testing.expectEqual(empty.f_bfree - 3, used.f_bfree);

    // Releasing them increases the number of free blocks.
    try utest.expectSuccess(linux.ftruncate(file, 0));
    const freed = try statfs(t.root);
    try testing.expectEqual(empty.f_bfree, freed.f_bfree);
}

test "fstatfs returns the same result as statfs" {
    var t = try Test.init(.tmpfs);
    defer t.deinit();

    const fd = linux.open(t.root, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const by_statfs = try statfs(t.root);
    const by_fstatfs = try fstatfs(@intCast(fd));
    try testing.expectEqual(by_statfs, by_fstatfs);
}

test "statfs on FAT32 reports clusters and tracks allocation" {
    try utest.skipUnlessFat32("/");

    const before = try statfs("/");
    try testing.expectEqual(0x4D44, before.f_type);
    try testing.expect(before.f_bsize > 0);
    try testing.expect(before.f_blocks > 0);
    try testing.expect(before.f_bfree <= before.f_blocks);

    // File with some data consumes at least one cluster.
    const path = "/stfsfile";
    const fd = linux.open(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    }, 0o644);
    try utest.expectSuccess(fd);
    errdefer _ = linux.unlink(path);
    try testing.expectEqual(1, linux.write(@intCast(fd), "x", 1));
    try utest.expectSuccess(linux.fsync(@intCast(fd)));

    const used = try statfs("/");
    try testing.expect(used.f_bfree < before.f_bfree);

    // Clusters are released when the unlinked file is closed.
    try utest.expectSuccess(linux.unlink(path));
    try utest.expectSuccess(linux.close(@intCast(fd)));
    const freed = try statfs("/");
    try testing.expect(freed.f_bfree > used.f_bfree);
}

test "statfs reports the type of pseudo filesystems" {
    try testing.expectEqual(0x9FA0, (try statfs("/proc")).f_type);
    try testing.expectEqual(0x01021994, (try statfs("/dev")).f_type);
    try testing.expectEqual(0x1CD1, (try statfs("/dev/pts")).f_type);
}

test "fstatfs on anonymous files reports their filesystem type" {
    // pipe
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.pipe(&fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    try testing.expectEqual(0x50495045, (try fstatfs(fds[0])).f_type);
    try testing.expectEqual(0x50495045, (try fstatfs(fds[1])).f_type);

    // socket
    const sock = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    try utest.expectSuccess(sock);
    defer _ = linux.close(@intCast(sock));
    try testing.expectEqual(0x534F434B, (try fstatfs(@intCast(sock))).f_type);

    // timerfd
    const tfd = linux.timerfd_create(.MONOTONIC, .{});
    try utest.expectSuccess(tfd);
    defer _ = linux.close(@intCast(tfd));
    try testing.expectEqual(0x09041934, (try fstatfs(@intCast(tfd))).f_type);
}

test "statfs fails with ENOENT for a non-existent path" {
    var buf: Statfs = undefined;
    const ret = linux.syscall2(.statfs, @intFromPtr("/dne"), @intFromPtr(&buf));
    try utest.expectErrno(.NOENT, ret);
}

test "fstatfs fails with EBADF for an invalid fd" {
    var buf: Statfs = undefined;
    const ret = linux.syscall2(.fstatfs, @bitCast(@as(isize, -1)), @intFromPtr(&buf));
    try utest.expectErrno(.BADF, ret);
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

/// Thin wrapper of statfs syscall.
fn statfs(path: [*:0]const u8) !Statfs {
    var buf: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&buf)));
    return buf;
}

/// Thin wrapper of fstatfs syscall.
fn fstatfs(fd: i32) !Statfs {
    var buf: Statfs = undefined;
    try utest.expectSuccess(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&buf)));
    return buf;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
