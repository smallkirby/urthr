test "mkdirat creates a new directory that can be opened" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const path = try t.path("a");

    const ret = linux.mkdirat(linux.AT.FDCWD, path, 0o755);
    try utest.expectSuccess(ret);

    var dir = try std.Io.Dir.openDirAbsolute(init.io, path, .{});
    dir.close(init.io);
}

test "mkdirat on an existing directory fails with EEXIST" {
    var t = try Test.init(.root);
    defer t.deinit();
    const path = try t.path("a");

    const ret1 = linux.mkdirat(linux.AT.FDCWD, path, 0o755);
    try utest.expectSuccess(ret1);

    const ret2 = linux.mkdirat(linux.AT.FDCWD, path, 0o755);
    try utest.expectErrno(.EXIST, ret2);
}

test "mkdirat after a failed lookup of the same name succeeds" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const path = try t.path("a");

    try utest.expectErrno(.NOENT, linux.open(path, .{}, 0));
    try utest.expectErrno(.NOENT, linux.open(path, .{}, 0));
    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, path, 0o755));

    var dir = try std.Io.Dir.openDirAbsolute(init.io, path, .{});
    dir.close(init.io);
}

test "mkdirat with an unopened dirfd fails with EBADF" {
    const ret = linux.mkdirat(999, "somedir1", 0o755);
    try utest.expectErrno(.BADF, ret);
}

test "mkdirat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.mkdirat(@intCast(fd), "somedir1", 0o755);
    try utest.expectErrno(.NOTDIR, ret);
}

test "mkdirat resolves relative to a directory fd" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const dirfd = try t.rootfd();

    const ret = linux.mkdirat(dirfd, "mkdir3", 0o755);
    try utest.expectSuccess(ret);

    var created = try std.Io.Dir.openDirAbsolute(
        init.io,
        try t.path("mkdir3"),
        .{},
    );
    created.close(init.io);
}

test "mkdir creates a new directory" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const path = try t.path("mkdirt4");

    const ret = linux.mkdir(path, 0o755);
    try utest.expectSuccess(ret);

    var dir = try std.Io.Dir.openDirAbsolute(init.io, path, .{});
    dir.close(init.io);
}

test "mkdirat resolves the intermediate components of a relative path" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();
    const dirfd = try t.rootfd();

    try utest.expectSuccess(linux.mkdirat(dirfd, "mkdir1", 0o755));
    try utest.expectSuccess(linux.mkdirat(dirfd, "mkdir1/sub", 0o755));

    var created = try std.Io.Dir.openDirAbsolute(
        init.io,
        try t.path("mkdir1/sub"),
        .{},
    );
    created.close(init.io);
}

test "mkdirat on a relative path whose parent is missing fails with ENOENT" {
    var t = try Test.init(.root);
    defer t.deinit();
    const dirfd = try t.rootfd();

    const rc = linux.mkdirat(dirfd, "mkdir1/leaf", 0o755);
    try utest.expectErrno(.NOENT, rc);
}

test "openat O_CREAT with a relative path creates the file under its subdirectory" {
    var t = try Test.init(.root);
    defer t.deinit();
    const dirfd = try t.rootfd();

    try utest.expectSuccess(linux.mkdirat(dirfd, "mkdir1", 0o755));
    try utest.expectSuccess(linux.mkdirat(dirfd, "mkdir1/sub", 0o755));

    const fd = linux.openat(
        dirfd,
        "mkdir1/sub/subsub",
        .{ .ACCMODE = .WRONLY, .CREAT = true },
        0o644,
    );
    try utest.expectSuccess(fd);
    _ = linux.close(@intCast(fd));

    const reopened = linux.openat(dirfd, "mkdir1/sub/subsub", .{}, 0);
    try utest.expectSuccess(reopened);
    _ = linux.close(@intCast(reopened));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
