test "sendmsg gathers the buffers into the stream" {
    const fds = try socketpair();
    defer closeAll(&fds);

    var iov = [_]std.posix.iovec_const{
        .{ .base = "foo", .len = 3 },
        .{ .base = "bar", .len = 3 },
    };
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    try testing.expectEqual(6, linux.sendmsg(fds[0], &msg, 0));

    var buf: [16]u8 = undefined;
    const got = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("foobar", got.data);
    try testing.expectEqual(0, got.num_fds);
    try testing.expectEqual(0, got.clen);
}

test "SCM_RIGHTS passes a descriptor referring to the same open file" {
    const fds = try socketpair();
    defer closeAll(&fds);
    const pipes = try pipe2();
    defer _ = linux.close(pipes[0]);

    try expectSendFds(fds[0], "x", &.{pipes[1]});
    _ = linux.close(pipes[1]);

    var buf: [8]u8 = undefined;
    const got = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("x", got.data);
    try testing.expectEqual(1, got.num_fds);
    try testing.expectEqual(0, got.flags & linux.MSG.CTRUNC);
    try testing.expectEqual(0, linux.fcntl(got.fds[0], linux.F.GETFD, 0));

    try testing.expectEqual(2, linux.write(got.fds[0], "ok", 2));
    _ = linux.close(got.fds[0]);
    try testing.expectEqual(2, linux.read(pipes[0], &buf, buf.len));
    try testing.expectEqualStrings("ok", buf[0..2]);
    try expectEof(pipes[0]);
}

test "MSG_CMSG_CLOEXEC sets FD_CLOEXEC on the received descriptors" {
    const fds = try socketpair();
    defer closeAll(&fds);

    try expectSendFds(fds[0], "x", &.{fds[0]});

    var buf: [8]u8 = undefined;
    const got = try recv(fds[1], &buf, linux.MSG.CMSG_CLOEXEC);
    try testing.expectEqual(1, got.num_fds);
    defer _ = linux.close(got.fds[0]);
    try testing.expectEqual(linux.FD_CLOEXEC, linux.fcntl(got.fds[0], linux.F.GETFD, 0));
}

test "a receive stops at the end of the data carrying descriptors" {
    const fds = try socketpair();
    defer closeAll(&fds);

    try testing.expectEqual(2, linux.write(fds[0], "ab", 2));
    try expectSendFds(fds[0], "cd", &.{fds[0]});
    try testing.expectEqual(2, linux.write(fds[0], "ef", 2));

    var buf: [16]u8 = undefined;
    const first = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("abcd", first.data);
    try testing.expectEqual(1, first.num_fds);
    _ = linux.close(first.fds[0]);

    const second = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("ef", second.data);
    try testing.expectEqual(0, second.num_fds);
}

test "descriptors are received with the first byte of their data" {
    const fds = try socketpair();
    defer closeAll(&fds);

    try expectSendFds(fds[0], "abcd", &.{fds[0]});

    var buf: [2]u8 = undefined;
    const first = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("ab", first.data);
    try testing.expectEqual(1, first.num_fds);
    _ = linux.close(first.fds[0]);

    const second = try recv(fds[1], &buf, 0);
    try testing.expectEqualStrings("cd", second.data);
    try testing.expectEqual(0, second.num_fds);
}

test "descriptors which do not fit in the control buffer are closed with MSG_CTRUNC" {
    const fds = try socketpair();
    defer closeAll(&fds);
    const pipes = try pipe2();
    defer _ = linux.close(pipes[0]);

    try expectSendFds(fds[0], "x", &.{ pipes[1], pipes[1], pipes[1] });
    _ = linux.close(pipes[1]);

    // Room for one descriptor.
    var buf: [8]u8 = undefined;
    var control: [cmsglen(1)]u8 align(8) = undefined;
    const got = try recvInto(fds[1], &buf, &control, 0);
    try testing.expect(got.flags & linux.MSG.CTRUNC != 0);
    try testing.expectEqual(1, got.num_fds);

    // Remaining two fds were closed on receipt.
    _ = linux.close(got.fds[0]);
    try expectEof(pipes[0]);
}

test "read discards the passed descriptors" {
    const fds = try socketpair();
    defer closeAll(&fds);
    const pipes = try pipe2();
    defer _ = linux.close(pipes[0]);

    try expectSendFds(fds[0], "x", &.{pipes[1]});
    _ = linux.close(pipes[1]);

    var buf: [8]u8 = undefined;
    try testing.expectEqual(1, linux.read(fds[1], &buf, buf.len));
    try expectEof(pipes[0]);
}

test "closing a socket releases the descriptors not received yet" {
    const fds = try socketpair();
    const pipes = try pipe2();
    defer _ = linux.close(pipes[0]);

    try expectSendFds(fds[0], "x", &.{pipes[1]});
    _ = linux.close(pipes[1]);
    closeAll(&fds);

    try expectEof(pipes[0]);
}

test "forked process receives a descriptor opened after fork" {
    const fds = try socketpair();
    defer closeAll(&fds);

    const pid = linux.fork();
    if (pid == 0) {
        var buf: [8]u8 = undefined;
        const got = recv(fds[1], &buf, 0) catch {
            linux.exit_group(1);
        };
        if (got.num_fds != 1) {
            linux.exit_group(2);
        }
        if (linux.write(got.fds[0], "hi", 2) != 2) {
            linux.exit_group(3);
        }
        linux.exit_group(0);
    }

    const pipes = try pipe2();
    defer _ = linux.close(pipes[0]);
    try expectSendFds(fds[0], "x", &.{pipes[1]});

    _ = linux.close(pipes[1]);
    try utest.expectWaitChild(@intCast(pid), 0);

    var buf: [8]u8 = undefined;
    try testing.expectEqual(2, linux.read(pipes[0], &buf, buf.len));
    try testing.expectEqualStrings("hi", buf[0..2]);
}

test "sendmsg with a closed descriptor in SCM_RIGHTS fails with EBADF" {
    const fds = try socketpair();
    defer closeAll(&fds);
    try utest.expectErrno(.BADF, sendFdsRaw(fds[0], "x", &.{1000}));
}

test "recvmsg with MSG_DONTWAIT on an empty socket fails with EAGAIN" {
    const fds = try socketpair();
    defer closeAll(&fds);
    var buf: [8]u8 = undefined;
    try utest.expectErrno(.AGAIN, recvmsgRaw(fds[1], &buf, &.{}, linux.MSG.DONTWAIT));
}

// =============================================================
// Helpers
// =============================================================

const max_fds = 4;

/// CMSG_LEN of an SCM_RIGHTS message.
fn cmsglen(num_fds: usize) usize {
    return @sizeOf(linux.cmsghdr) + num_fds * @sizeOf(i32);
}

/// Create a pair of connected UNIX domain stream sockets.
fn socketpair() ![2]i32 {
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds));
    return fds;
}

/// Create a pair of non-blocking pipe file descriptors.
fn pipe2() ![2]i32 {
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.pipe2(&fds, .{ .NONBLOCK = true }));
    return fds;
}

/// Close all file descriptors.
fn closeAll(fds: []const i32) void {
    for (fds) |fd| _ = linux.close(fd);
}

/// Expect that no writer of the pipe remains.
fn expectEof(fd: i32) !void {
    var buf: [8]u8 = undefined;
    try testing.expectEqual(0, linux.read(fd, &buf, buf.len));
}

/// sendmsg with SCM_RIGTS to send the file descriptors on the socket.
fn sendFdsRaw(sock: i32, data: []const u8, fds: []const i32) usize {
    var cmsg: [cmsglen(max_fds)]u8 align(8) = @splat(0);
    const chdr: *linux.cmsghdr = @ptrCast(&cmsg);
    chdr.* = .{
        .len = cmsglen(fds.len),
        .level = linux.SOL.SOCKET,
        .type = linux.SCM.RIGHTS,
    };
    @memcpy(cmsg[@sizeOf(linux.cmsghdr)..cmsglen(fds.len)], std.mem.sliceAsBytes(fds));

    var iov = [_]std.posix.iovec_const{.{
        .base = data.ptr,
        .len = data.len,
    }};
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &cmsg,
        .controllen = std.mem.alignForward(usize, cmsglen(fds.len), 8),
        .flags = 0,
    };
    return linux.sendmsg(sock, &msg, 0);
}

/// sendmsg with SCM_RIGHTS to send the file descriptors on the socket, expecting it succeeds.
fn expectSendFds(sock: i32, data: []const u8, fds: []const i32) !void {
    try testing.expectEqual(data.len, sendFdsRaw(sock, data, fds));
}

const Received = struct {
    data: []const u8,
    fds: [max_fds]i32,
    num_fds: usize,
    clen: usize,
    flags: u32,
};

/// Thin wrapper for recvmsg.
fn recvmsgRaw(sock: i32, buf: []u8, control: []u8, flags: u32) usize {
    var iov = [_]std.posix.iovec{.{
        .base = buf.ptr,
        .len = buf.len,
    }};
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = control.ptr,
        .controllen = control.len,
        .flags = 0,
    };
    return linux.recvmsg(sock, &msg, flags);
}

/// recvmsg and return the received data and file descriptors.
fn recvInto(sock: i32, buf: []u8, control: []align(8) u8, flags: u32) !Received {
    var iov = [_]std.posix.iovec{.{
        .base = buf.ptr,
        .len = buf.len,
    }};
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = control.ptr,
        .controllen = control.len,
        .flags = 0,
    };
    const ret = linux.recvmsg(sock, &msg, flags);
    try utest.expectSuccess(ret);

    var got: Received = .{
        .data = buf[0..ret],
        .fds = undefined,
        .num_fds = 0,
        .clen = msg.controllen,
        .flags = msg.flags,
    };
    if (msg.controllen >= @sizeOf(linux.cmsghdr)) {
        const hdr: *const linux.cmsghdr = @ptrCast(control.ptr);
        try testing.expectEqual(linux.SOL.SOCKET, hdr.level);
        try testing.expectEqual(linux.SCM.RIGHTS, hdr.type);
        got.num_fds = (hdr.len - @sizeOf(linux.cmsghdr)) / @sizeOf(i32);
        @memcpy(std.mem.sliceAsBytes(got.fds[0..got.num_fds]), control[@sizeOf(linux.cmsghdr)..hdr.len]);
    }
    return got;
}

/// Thin wrapper for `recvInto()`.
fn recv(sock: i32, buf: []u8, flags: u32) !Received {
    var control: [cmsglen(max_fds)]u8 align(8) = undefined;
    return recvInto(sock, buf, &control, flags);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
