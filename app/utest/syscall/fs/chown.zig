test "syscall: fchown" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    const ret = linux.fchown(@intCast(file.handle), 42, 43);
    try utest.expectSuccess(ret);

    const stat = try utest.fs.statxfd(file.handle);
    try testing.expectEqual(42, stat.uid);
    try testing.expectEqual(43, stat.gid);
}

test "fchown with owner or group set to -1 leaves that ID unchanged" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    try utest.expectSuccess(linux.fchown(@intCast(file.handle), 42, 43));
    try utest.expectSuccess(linux.fchown(@intCast(file.handle), @bitCast(@as(i32, -1)), @bitCast(@as(i32, -1))));

    const stat = try utest.fs.statxfd(file.handle);
    try testing.expectEqual(42, stat.uid);
    try testing.expectEqual(43, stat.gid);
}

test "fchown with an unopened fd fails with EBADF" {
    const ret = linux.fchown(999, 0, 0);
    try utest.expectErrno(.BADF, ret);
}

// =============================================================
// fchownat

test "syscall: fchownat" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    const ret = linux.fchownat(linux.AT.FDCWD, path, 42, 43, 0);
    try utest.expectSuccess(ret);

    const stat = try utest.fs.statxfd(file.handle);
    try testing.expectEqual(42, stat.uid);
    try testing.expectEqual(43, stat.gid);
}

test "fchownat on a non-existent file fails with ENOENT" {
    const ret = linux.fchownat(
        linux.AT.FDCWD,
        "/no-such-file",
        0,
        0,
        0,
    );
    try utest.expectErrno(.NOENT, ret);
}

test "fchownat with an unopened dirfd fails with EBADF" {
    const ret = linux.fchownat(999, "somefile", 0, 0, 0);
    try utest.expectErrno(.BADF, ret);
}

test "fchownat with a negative dirfd that is not AT_FDCWD fails with EBADF" {
    const ret = linux.fchownat(-2, "somefile", 0, 0, 0);
    try utest.expectErrno(.BADF, ret);
}

test "fchownat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.fchownat(@intCast(fd), "somefile", 0, 0, 0);
    try utest.expectErrno(.NOTDIR, ret);
}

test "fchownat resolves relative to a directory fd" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    const dirfd = try t.rootfd();
    const ret = linux.fchownat(dirfd, "file", 42, 43, 0);
    try utest.expectSuccess(ret);
}

// =============================================================
// chown / lchown

test "syscall: chown" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    const ret = linux.chown(path, 42, 43);
    try utest.expectSuccess(ret);

    const stat = try utest.fs.statxfd(file.handle);
    try testing.expectEqual(42, stat.uid);
    try testing.expectEqual(43, stat.gid);
}

test "chown on a non-existent file fails with ENOENT" {
    const ret = linux.chown("/no-such-file", 0, 0);
    try utest.expectErrno(.NOENT, ret);
}

test "syscall: lchown" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.createFile("file", "");
    const file = try std.Io.Dir.openFileAbsolute(init.io, path, .{
        .mode = .read_write,
    });
    defer file.close(init.io);

    const ret = linux.lchown(path, 42, 43);
    try utest.expectSuccess(ret);

    const stat = try utest.fs.statxfd(file.handle);
    try testing.expectEqual(42, stat.uid);
    try testing.expectEqual(43, stat.gid);
}

test "lchown on a non-existent file fails with ENOENT" {
    const ret = linux.lchown("/no-such-file", 0, 0);
    try utest.expectErrno(.NOENT, ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
