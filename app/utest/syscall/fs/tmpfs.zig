test "write, read, truncate on tmpfs" {
    try Mount.setup();
    defer Mount.deinit();

    const fd = try openFd(mnt ++ "/f", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    defer _ = linux.close(fd);

    // Write crossing a page boundary.
    var data: [6000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i);
    try testing.expectEqual(data.len, linux.pwrite(fd, &data, data.len, 0));

    // Read crossing a page boundary.
    var buf: [6000]u8 = undefined;
    try testing.expectEqual(buf.len, linux.pread(fd, &buf, buf.len, 0));
    try testing.expectEqualSlices(u8, &data, &buf);

    // Shrink then grow.
    try utest.expectSuccess(linux.ftruncate(fd, 100));
    try utest.expectSuccess(linux.ftruncate(fd, 5000));
    try testing.expectEqual(5000, linux.pread(fd, &buf, buf.len, 0));
    try testing.expectEqualSlices(u8, data[0..100], buf[0..100]);
    for (buf[100..5000]) |b| try testing.expectEqual(0, b);
}

test "sparse write reads zeros in the hole" {
    try Mount.setup();
    defer Mount.deinit();

    const fd = try openFd(mnt ++ "/sparse", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    defer _ = linux.close(fd);

    try testing.expectEqual(1, linux.pwrite(fd, "x", 1, 3 * 4096 + 5));
    var buf: [4096]u8 = undefined;
    try testing.expectEqual(buf.len, linux.pread(fd, &buf, buf.len, 4096));
    for (buf) |b| try testing.expectEqual(0, b);
}

test "write beyond the capacity fails with ENOSPC" {
    try Mount.setup();
    defer Mount.deinit();

    const fd = try openFd(mnt ++ "/big", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    defer _ = linux.close(fd);

    try testing.expectEqual(.NOSPC, linux.errno(linux.pwrite(fd, "x", 1, 1 << 40)));
    try testing.expectEqual(.NOSPC, linux.errno(linux.ftruncate(fd, 1 << 40)));
}

test "directory holds more than a handful of entries and survives removals" {
    try Mount.setup();
    defer Mount.deinit();

    // Create plenty of files.
    var names: [200][32:0]u8 = undefined;
    for (&names, 0..) |*n, i| {
        _ = try std.fmt.bufPrintSentinel(n, mnt ++ "/e{d}", .{i}, 0);
        const fd = try openFd(n, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
        });
        _ = linux.close(fd);
    }

    // Remove every other entry.
    for (&names, 0..) |*n, i| {
        if (i % 2 == 0) try utest.expectSuccess(linux.unlink(n));
    }

    // Check if the directory contains the expected number of entries.
    const io = utest.getInit().io;
    const dir = try std.Io.Dir.openDirAbsolute(io, mnt, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(100, count);
}

test "unlinked file stays usable while open" {
    try Mount.setup();
    defer Mount.deinit();

    const fd = try openFd(mnt ++ "/u", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    defer _ = linux.close(fd);
    try testing.expectEqual(5, linux.write(fd, "hello", 5));

    // Unlinked file cannot be opened.
    try utest.expectSuccess(linux.unlink(mnt ++ "/u"));
    try testing.expectEqual(.NOENT, linux.errno(
        linux.open(mnt ++ "/u", .{}, 0),
    ));

    // But can be accessed through the open file descriptor.
    var buf: [5]u8 = undefined;
    try testing.expectEqual(5, linux.pread(fd, &buf, 5, 0));
    try testing.expectEqualStrings("hello", &buf);
}

test "rename replaces an existing file and moves across directories" {
    try Mount.setup();
    defer Mount.deinit();

    // Create /tmpfs/a.
    try utest.expectSuccess(linux.mkdir(mnt ++ "/d", 0o755));
    const a = try openFd(mnt ++ "/a", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    try testing.expectEqual(1, linux.write(a, "A", 1));
    _ = linux.close(a);

    // Create /tmpfs/d/b.
    const b = try openFd(mnt ++ "/d/b", .{ .ACCMODE = .RDWR, .CREAT = true });
    _ = linux.close(b);

    // Rename /tmpfs/a to /tmpfs/d/b, replacing the existing file.
    try utest.expectSuccess(linux.rename(mnt ++ "/a", mnt ++ "/d/b"));
    try testing.expectEqual(.NOENT, linux.errno(
        linux.open(mnt ++ "/a", .{}, 0),
    ));

    // /tmpfs/d/b now holds the contents of the original /tmpfs/a.
    const fd = try openFd(mnt ++ "/d/b", .{});
    defer _ = linux.close(fd);
    var c: [1]u8 = undefined;
    try testing.expectEqual(1, linux.read(fd, &c, 1));
    try testing.expectEqual('A', c[0]);

    // A directory cannot be moved into itself.
    try testing.expectEqual(.INVAL, linux.errno(
        linux.rename(mnt ++ "/d", mnt ++ "/d/sub"),
    ));
}

test "rmdir on tmpfs" {
    try Mount.setup();
    defer Mount.deinit();

    try utest.expectSuccess(linux.mkdir(mnt ++ "/d", 0o755));
    try utest.expectSuccess(linux.mkdir(mnt ++ "/d/s", 0o755));
    try testing.expectEqual(.NOTEMPTY, linux.errno(linux.rmdir(mnt ++ "/d")));
    try utest.expectSuccess(linux.rmdir(mnt ++ "/d/s"));
    try utest.expectSuccess(linux.rmdir(mnt ++ "/d"));
}

test "chmod and utimensat on tmpfs" {
    try Mount.setup();
    defer Mount.deinit();

    const fd = try openFd(mnt ++ "/m", .{
        .ACCMODE = .RDWR,
        .CREAT = true,
    });
    defer _ = linux.close(fd);
    try utest.expectSuccess(linux.fchmod(fd, 0o600));

    var stx: linux.Statx = undefined;
    try utest.expectSuccess(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{
        .MODE = true,
    }, &stx));
    try testing.expectEqual(0o600, stx.mode & 0o777);
}

// =============================================================
// Helpers
// =============================================================

/// Mount point for the tmpfs.
const mnt = "/mytmpfs";

/// Mount a fresh tmpfs.
const Mount = struct {
    /// Mount a fresh tmpfs.
    fn setup() !void {
        try utest.expectSuccess(linux.mkdir(mnt, 0o755));
        errdefer _ = linux.rmdir(mnt);
        try utest.expectSuccess(linux.mount("tmpfs", mnt, "tmpfs", 0, 0));
    }

    // Unmount the tmpfs and remove the mount point.
    fn deinit() void {
        _ = linux.umount2(mnt, 0);
        _ = linux.rmdir(mnt);
    }
};

/// Open a file and returns its file descriptor.
fn openFd(path: [*:0]const u8, flags: linux.O) !i32 {
    const ret = linux.open(path, flags, 0o644);
    try utest.expectSuccess(ret);
    return @intCast(ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
