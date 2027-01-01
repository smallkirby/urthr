test "writes through one hard link are visible through the other" {
    try utest.skipUnlessExt4(Test.base_dir);
    const a = Test.base_dir ++ "lnka";
    const b = Test.base_dir ++ "lnkb";

    const afd = try fs.createfd(a);
    defer _ = linux.close(afd);
    defer _ = linux.unlink(a);
    try utest.expectSuccess(linux.write(afd, "abc", 3));

    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);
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
    try utest.skipUnlessExt4(Test.base_dir);
    const dir = Test.base_dir ++ "lnkdir";
    const a = Test.base_dir ++ "lnka";
    const b = dir ++ "/lnkb";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    const afd = try fs.createfd(a);
    defer _ = linux.unlink(a);
    try utest.expectSuccess(linux.write(afd, "abc", 3));
    _ = linux.close(afd);

    try utest.expectSuccess(linux.linkat(linux.AT.FDCWD, a, linux.AT.FDCWD, b, 0));
    defer _ = linux.unlink(b);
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
    try utest.skipUnlessExt4(Test.base_dir);
    const a = Test.base_dir ++ "lnka";
    const b = Test.base_dir ++ "lnkb";

    const afd = try fs.createfd(a);
    defer _ = linux.unlink(a);
    try utest.expectSuccess(linux.write(afd, "abc", 3));
    _ = linux.close(afd);

    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);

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
    try utest.skipUnlessExt4(Test.base_dir);
    const dir = Test.base_dir ++ "lnkdir";
    const a = dir ++ "/a";
    const b = dir ++ "/b";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);
    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);

    const epoch: [2]linux.timespec = @splat(.{ .sec = 0, .nsec = 0 });
    try utest.expectSuccess(linux.utimensat(linux.AT.FDCWD, dir, &epoch, 0));

    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);
    try testing.expect((try fs.statx(dir, 0)).mtime.sec != 0);
}

test "st_nlink counts the hard links of a file" {
    try utest.skipUnlessExt4(Test.base_dir);
    const a = Test.base_dir ++ "lnka";
    const b = Test.base_dir ++ "lnkb";

    const afd = try fs.createfd(a);
    defer _ = linux.close(afd);
    defer _ = linux.unlink(a);
    try testing.expectEqual(1, (try fs.statxfd(afd)).nlink);

    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);
    try testing.expectEqual(2, (try fs.statx(a, 0)).nlink);
    try testing.expectEqual(2, (try fs.statx(b, 0)).nlink);

    try utest.expectSuccess(linux.unlink(b));
    try testing.expectEqual(1, (try fs.statx(a, 0)).nlink);

    try utest.expectSuccess(linux.unlink(a));
    try testing.expectEqual(0, (try fs.statxfd(afd)).nlink);
}

test "st_nlink of a directory counts its subdirectories" {
    try utest.skipUnlessExt4(Test.base_dir);
    const dir = Test.base_dir ++ "lnkdir";
    const sub = dir ++ "/sub";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);
    try testing.expectEqual(2, (try fs.statx(dir, 0)).nlink);

    try utest.expectSuccess(linux.mkdir(sub, 0o755));
    defer _ = linux.rmdir(sub);
    try testing.expectEqual(3, (try fs.statx(dir, 0)).nlink);

    try utest.expectSuccess(linux.rmdir(sub));
    try testing.expectEqual(2, (try fs.statx(dir, 0)).nlink);
}

test "link over an existing name fails with EEXIST" {
    const a = Test.base_dir ++ "lnka";
    const b = Test.base_dir ++ "lnkb";

    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);
    _ = linux.close(try fs.createfd(b));
    defer _ = linux.unlink(b);

    try utest.expectErrno(.EXIST, linux.link(a, b));
}

test "link of a non-existent file fails with ENOENT" {
    try utest.expectErrno(.NOENT, linux.link(Test.base_dir ++ "lnknone", Test.base_dir ++ "lnkb"));
}

test "link of a directory fails with EPERM" {
    const dir = Test.base_dir ++ "lnkdir";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);

    try utest.expectErrno(.PERM, linux.link(dir, Test.base_dir ++ "lnkb"));
}

test "link on the FAT32 root fails with EPERM" {
    try utest.skipUnlessFat32(Test.base_dir);
    const a = Test.base_dir ++ "lnka";

    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);

    try utest.expectErrno(.PERM, linux.link(a, Test.base_dir ++ "lnkb"));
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
