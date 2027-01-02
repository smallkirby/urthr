test "writes through one hard link are visible through the other" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const a = try t.path("lnka");
    const b = try t.path("lnkb");

    const afd = try fs.createfd(a);
    defer _ = linux.close(afd);
    try utest.expectSuccess(linux.write(afd, "abc", 3));

    try utest.expectSuccess(linux.link(a, b));
    try testing.expectEqual((try fs.statx(a, 0)).ino, (try fs.statx(b, 0)).ino);

    const bfd = try fs.openfd(b, .{ .ACCMODE = .RDWR });
    defer _ = linux.close(bfd);

    try utest.expectSuccess(linux.pwrite(bfd, "def", 3, 3));
    try testing.expectEqual(6, (try fs.statx(a, 0)).size);

    var buf: [8]u8 = undefined;
    const ret = linux.pread(afd, &buf, buf.len, 0);
    try utest.expectSuccess(ret);
    try testing.expectEqualStrings("abcdef", buf[0..ret]);
}

test "a file survives unlinking one of its hard links" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    _ = try t.createDir("lnkdir");
    const a = try t.path("lnka");
    const b = try t.path("lnkdir/lnkb");

    const afd = try fs.createfd(a);
    try utest.expectSuccess(linux.write(afd, "abc", 3));
    _ = linux.close(afd);

    try utest.expectSuccess(linux.linkat(linux.AT.FDCWD, a, linux.AT.FDCWD, b, 0));
    try utest.expectSuccess(linux.unlink(a));
    try utest.expectErrno(.NOENT, linux.open(a, .{}, 0));

    const bfd = try fs.openfd(b, .{});
    defer _ = linux.close(bfd);
    var buf: [8]u8 = undefined;
    const ret = linux.read(bfd, &buf, buf.len);
    try utest.expectSuccess(ret);
    try testing.expectEqualStrings("abc", buf[0..ret]);
}

test "an open hard link keeps its data after all the names are unlinked" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const a = try t.path("lnka");
    const b = try t.path("lnkb");

    const afd = try fs.createfd(a);
    try utest.expectSuccess(linux.write(afd, "abc", 3));
    _ = linux.close(afd);

    try utest.expectSuccess(linux.link(a, b));

    const bfd = try fs.openfd(b, .{});
    defer _ = linux.close(bfd);
    try utest.expectSuccess(linux.unlink(a));
    try utest.expectSuccess(linux.unlink(b));

    var buf: [8]u8 = undefined;
    const ret = linux.read(bfd, &buf, buf.len);
    try utest.expectSuccess(ret);
    try testing.expectEqualStrings("abc", buf[0..ret]);
}

test "link updates the modification time of the parent directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const dir = try t.createDir("lnkdir");
    const a = try t.createFile("lnkdir/a", "");
    const b = try t.path("lnkdir/b");

    const epoch: [2]linux.timespec = @splat(.{ .sec = 0, .nsec = 0 });
    try utest.expectSuccess(linux.utimensat(linux.AT.FDCWD, dir, &epoch, 0));

    try utest.expectSuccess(linux.link(a, b));
    try testing.expect((try fs.statx(dir, 0)).mtime.sec != 0);
}

test "st_nlink counts the hard links of a file" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const a = try t.path("lnka");
    const b = try t.path("lnkb");

    const afd = try fs.createfd(a);
    defer _ = linux.close(afd);
    try testing.expectEqual(1, (try fs.statxfd(afd)).nlink);

    try utest.expectSuccess(linux.link(a, b));
    try testing.expectEqual(2, (try fs.statx(a, 0)).nlink);
    try testing.expectEqual(2, (try fs.statx(b, 0)).nlink);

    try utest.expectSuccess(linux.unlink(b));
    try testing.expectEqual(1, (try fs.statx(a, 0)).nlink);

    try utest.expectSuccess(linux.unlink(a));
    try testing.expectEqual(0, (try fs.statxfd(afd)).nlink);
}

test "st_nlink of a directory counts its subdirectories" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const dir = try t.createDir("lnkdir");

    try testing.expectEqual(2, (try fs.statx(dir, 0)).nlink);

    const sub = try t.createDir("lnkdir/sub");
    try testing.expectEqual(3, (try fs.statx(dir, 0)).nlink);

    try utest.expectSuccess(linux.rmdir(sub));
    try testing.expectEqual(2, (try fs.statx(dir, 0)).nlink);
}

test "link over an existing name fails with EEXIST" {
    var t = try Test.init(.root);
    defer t.deinit();

    const a = try t.createFile("lnka", "");
    const b = try t.createFile("lnkb", "");

    try utest.expectErrno(.EXIST, linux.link(a, b));
}

test "link of a non-existent file fails with ENOENT" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.expectErrno(.NOENT, linux.link(try t.path("lnka"), try t.path("lnkb")));
}

test "link of a directory fails with EPERM" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.createDir("lnkdir");
    try utest.expectErrno(.PERM, linux.link(dir, try t.path("lnkb")));
}

test "link on FAT32 fails with EPERM" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessFat32(t.root);
    const a = try t.createFile("lnka", "");

    try utest.expectErrno(.PERM, linux.link(a, try t.path("lnkb")));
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
