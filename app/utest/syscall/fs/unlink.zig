test "unlinking an open file keeps its data accessible until closed" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "hello-unlink";
    const path = try t.createFile("file", content);
    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };

    const rfile = try dir.openFile(
        init.io,
        "file",
        .{},
    );
    defer rfile.close(init.io);

    // Remove the directory entry of one file while another file is still open.
    try std.Io.Dir.deleteFileAbsolute(init.io, path);

    // The already-open fd must still be able to read back the data.
    var buf: [content.len]u8 = undefined;
    var reader = rfile.reader(init.io, &.{});
    try reader.interface.readSliceAll(&buf);
    try testing.expectEqualSlices(u8, content, &buf);

    // Re-opening by name must now fail.
    try testing.expectError(error.FileNotFound, dir.openFile(
        init.io,
        "file",
        .{},
    ));
}

test "unlinkat a non-existent file fails with ENOENT" {
    const ret = linux.unlinkat(
        linux.AT.FDCWD,
        "/no-such-file",
        0,
    );
    try utest.expectErrno(.NOENT, ret);
}

test "unlinkat with an unopened dirfd fails with EBADF" {
    const ret = linux.unlinkat(
        999,
        "somefile",
        0,
    );
    try utest.expectErrno(.BADF, ret);
}

test "unlinkat a directory fails with EISDIR" {
    const ret = linux.unlinkat(
        linux.AT.FDCWD,
        "/bin",
        0,
    );
    try utest.expectErrno(.ISDIR, ret);
}

test "unlinkat with a regular-file fd as dirfd fails with ENOTDIR" {
    const fd = linux.open(utest.myname, .{}, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.unlinkat(@intCast(fd), "somefile", 0);
    try utest.expectErrno(.NOTDIR, ret);
}

test "unlinkat resolves relative to a directory fd" {
    const init = utest.getInit();
    var t = try Test.init(.root);
    defer t.deinit();

    _ = try t.createFile("file", "");
    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    const ret = linux.unlinkat(dir.handle, "file", 0);
    try utest.expectSuccess(ret);

    try testing.expectError(error.FileNotFound, dir.openFile(
        init.io,
        "file",
        .{},
    ));
}

test "unlink updates the times of the parent directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.createDir("tmsdir");
    const file = try t.createFile("tmsdir/file", "");

    const before = try fs.resetDirTimes(dir);
    try utest.expectSuccess(linux.unlink(file));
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
