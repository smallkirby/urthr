// =============================================================
// sendfile

test "sendfile copies the whole file and advances both offsets" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.sendfile(out_fd, in_fd, null, content.len);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, content.len), ret);

    // File offset must be advanced.
    const in_pos = linux.lseek(in_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, content.len), in_pos);

    // Destination content is expected.
    var buf: [content.len]u8 = undefined;
    const wfd = try t.open(dst_name, .{});
    defer _ = linux.close(wfd);
    const n = linux.read(wfd, &buf, buf.len);
    try utest.expectSuccess(n);
    try testing.expectEqualSlices(u8, content, buf[0..n]);
}

test "sendfile does not move file offset when offset pointer is given" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    var off: i64 = 4;
    const ret = linux.sendfile(out_fd, in_fd, &off, 4);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, 4), ret);
    try testing.expectEqual(@as(i64, 8), off);

    // Source file offset does not move.
    const in_pos = linux.lseek(in_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, 0), in_pos);

    // Destination content is expected.
    var buf: [4]u8 = undefined;
    const wfd = try t.open(dst_name, .{});
    defer _ = linux.close(wfd);
    const n = linux.read(wfd, &buf, buf.len);
    try utest.expectSuccess(n);
    try testing.expectEqualSlices(u8, "4567", buf[0..n]);
}

test "with an unopened in_fd fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.sendfile(out_fd, 999, null, 4);
    try utest.expectErrno(.BADF, ret);
}

test "with a out_fd opened in read-only mode fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try fs.openfd(src, .{});
    defer _ = linux.close(out_fd);

    const ret = linux.sendfile(out_fd, in_fd, null, 4);
    try utest.expectErrno(.BADF, ret);
}

test "sendfile with a pipe as in_fd fails with EINVAL" {
    var t = try Test.init(.root);
    defer t.deinit();

    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.pipe2(&fds, .{}));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    try testing.expectEqual(4, linux.write(fds[1], "data", 4));

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.sendfile(out_fd, fds[0], null, 4);
    try utest.expectErrno(.INVAL, ret);
}

test "sendfile with a socket as in_fd fails with EINVAL" {
    var t = try Test.init(.root);
    defer t.deinit();

    const in_fd = try utest.net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(in_fd);

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.sendfile(out_fd, in_fd, null, 4);
    try utest.expectErrno(.INVAL, ret);
}

// =============================================================
// copy_file_range

test "copy_file_range copies the whole file and advances both offsets" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.copy_file_range(in_fd, null, out_fd, null, content.len, 0);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, content.len), ret);

    // Both file offsets must be advanced.
    const in_pos = linux.lseek(in_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, content.len), in_pos);
    const out_pos = linux.lseek(out_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, content.len), out_pos);

    // Destination content is expected.
    var buf: [content.len]u8 = undefined;
    const wfd = try t.open(dst_name, .{});
    defer _ = linux.close(wfd);
    const n = linux.read(wfd, &buf, buf.len);
    try utest.expectSuccess(n);
    try testing.expectEqualSlices(u8, content, buf[0..n]);
}

test "copy_file_range does not move file offsets when offset pointers are given" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    var off_in: i64 = 4;
    var off_out: i64 = 0;
    const ret = linux.copy_file_range(in_fd, &off_in, out_fd, &off_out, 4, 0);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, 4), ret);
    try testing.expectEqual(@as(i64, 8), off_in);
    try testing.expectEqual(@as(i64, 4), off_out);

    // Neither file's own offset moves.
    const in_pos = linux.lseek(in_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, 0), in_pos);
    const out_pos = linux.lseek(out_fd, 0, linux.SEEK.CUR);
    try testing.expectEqual(@as(usize, 0), out_pos);

    // Destination content is expected.
    var buf: [4]u8 = undefined;
    const wfd = try t.open(dst_name, .{});
    defer _ = linux.close(wfd);
    const n = linux.read(wfd, &buf, buf.len);
    try utest.expectSuccess(n);
    try testing.expectEqualSlices(u8, "4567", buf[0..n]);
}

test "copy_file_range with an unopened in_fd fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.copy_file_range(999, null, out_fd, null, 4, 0);
    try utest.expectErrno(.BADF, ret);
}

test "copy_file_range with read-only out_fd fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{});
    defer _ = linux.close(in_fd);

    const out_fd = try fs.openfd(src, .{});
    defer _ = linux.close(out_fd);

    const ret = linux.copy_file_range(in_fd, null, out_fd, null, 4, 0);
    try utest.expectErrno(.BADF, ret);
}

test "copy_file_range fails with EISDIR when fd_in is a directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const in_fd = try t.rootfd();
    const out_fd = try t.open(dst_name, dst_flags);
    defer _ = linux.close(out_fd);

    const ret = linux.copy_file_range(in_fd, null, out_fd, null, 4, 0);
    try utest.expectErrno(.ISDIR, ret);
}

test "copy_file_range fails with EINVAL when source and destination ranges overlap" {
    var t = try Test.init(.root);
    defer t.deinit();

    const content = "0123456789";
    const src = try t.createFile(src_name, content);

    const in_fd = try fs.openfd(src, .{ .ACCMODE = .RDWR });
    defer _ = linux.close(in_fd);
    const out_fd = try fs.openfd(src, .{ .ACCMODE = .RDWR });
    defer _ = linux.close(out_fd);

    var off_in: i64 = 0;
    var off_out: i64 = 4;
    const ret = linux.copy_file_range(in_fd, &off_in, out_fd, &off_out, 6, 0);
    try utest.expectErrno(.INVAL, ret);
}

// =============================================================
// Helpers
// =============================================================

const src_name = "sfsrc.txt";
const dst_name = "sfdst.txt";

const dst_flags: linux.O = .{
    .ACCMODE = .WRONLY,
    .CREAT = true,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const fs = utest.fs;
const Test = fs.Test;
