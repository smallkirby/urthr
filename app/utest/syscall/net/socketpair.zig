test "syscall: socketpair creates a connected bidirectional pair" {
    const sv = try newPair(0);
    defer closePair(sv);

    try expectSend(sv[0], "ping");
    try expectRecv(sv[1], "ping");
    try expectSend(sv[1], "pong");
    try expectRecv(sv[0], "pong");
}

test "with a domain other than AF_UNIX fails with EOPNOTSUPP" {
    var sv: [2]i32 = undefined;
    try testing.expectEqual(.OPNOTSUPP, linux.errno(
        linux.socketpair(linux.AF.INET, linux.SOCK.STREAM, 0, &sv),
    ));
}

test "closing one end makes the peer read EOF and send fail with EPIPE" {
    const sv = try newPair(0);
    defer _ = linux.close(sv[0]);

    try expectSend(sv[1], "last");
    _ = linux.close(sv[1]);

    try expectRecv(sv[0], "last");
    var buf: [4]u8 = undefined;
    try testing.expectEqual(0, linux.read(sv[0], &buf, buf.len));
    try testing.expectEqual(.PIPE, linux.errno(
        linux.sendto(sv[0], "x", 1, linux.MSG.NOSIGNAL, null, 0),
    ));
}

test "SHUT_WR delivers EOF to the peer while the socket can still receive" {
    const sv = try newPair(0);
    defer closePair(sv);

    try expectSend(sv[0], "request");
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(sv[0], linux.SHUT.WR),
    ));

    try expectRecv(sv[1], "request");
    var buf: [8]u8 = undefined;
    try testing.expectEqual(0, linux.read(sv[1], &buf, buf.len));

    try expectSend(sv[1], "response");
    try expectRecv(sv[0], "response");

    try testing.expectEqual(.PIPE, linux.errno(
        linux.sendto(sv[0], "x", 1, linux.MSG.NOSIGNAL, null, 0),
    ));
}

test "poll reports readability and writability" {
    const sv = try newPair(0);
    defer _ = linux.close(sv[0]);

    var pfd = [_]linux.pollfd{.{
        .fd = sv[0],
        .events = linux.POLL.IN | linux.POLL.OUT,
        .revents = 0,
    }};
    try testing.expectEqual(1, linux.poll(&pfd, 1, 0));
    try testing.expectEqual(linux.POLL.OUT, pfd[0].revents);

    try expectSend(sv[1], "x");
    try testing.expectEqual(1, linux.poll(&pfd, 1, 0));
    try testing.expectEqual(linux.POLL.IN | linux.POLL.OUT, pfd[0].revents);

    _ = linux.close(sv[1]);
    try testing.expectEqual(1, linux.poll(&pfd, 1, 0));
    try testing.expect(pfd[0].revents & linux.POLL.IN != 0);
    try testing.expect(pfd[0].revents & linux.POLL.HUP != 0);
}

test "with SOCK_NONBLOCK, reading an empty socket fails with EAGAIN" {
    const sv = try newPair(linux.SOCK.NONBLOCK);
    defer closePair(sv);

    var buf: [4]u8 = undefined;
    try testing.expectEqual(.AGAIN, linux.errno(
        linux.read(sv[0], &buf, buf.len),
    ));
}

test "with SOCK_CLOEXEC, both ends have FD_CLOEXEC" {
    const sv = try newPair(linux.SOCK.CLOEXEC);
    defer closePair(sv);

    for (sv) |fd| {
        try testing.expectEqual(
            linux.FD_CLOEXEC,
            linux.fcntl(fd, linux.F.GETFD, 0),
        );
    }
}

test "getsockname reports AF_UNIX" {
    const sv = try newPair(0);
    defer closePair(sv);

    var addr: linux.sockaddr.storage = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.storage);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.getsockname(sv[0], @ptrCast(&addr), &len),
    ));
    try testing.expectEqual(linux.AF.UNIX, addr.family);
}

test "blocked read is woken up by a write" {
    const sv = try newPair(0);
    defer closePair(sv);

    const pid = linux.fork();
    if (pid == 0) {
        var buf: [4]u8 = undefined;
        const ret = linux.read(sv[0], &buf, buf.len);
        linux.exit_group(if (ret == 1 and buf[0] == 'z') 0 else 1);
    }

    utest.sleepMs(100);
    try expectSend(sv[1], "z");
    try utest.expectWaitChild(@intCast(pid), 0);
}

test "blocking write completes after the peer reads" {
    const sv = try newPair(0);
    defer closePair(sv);

    const total = 256 * 1024;
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.close(sv[1]);
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (true) {
            const ret = linux.read(sv[0], &buf, buf.len);
            if (linux.errno(ret) != .SUCCESS) {
                linux.exit_group(1);
            }
            if (ret == 0) {
                break;
            }
            for (buf[0..ret], got..) |b, i| {
                if (b != @as(u8, @truncate(i))) linux.exit_group(2);
            }
            got += ret;
        }
        linux.exit_group(if (got == total) 0 else 3);
    }

    const data = try std.heap.page_allocator.alloc(u8, total);
    defer std.heap.page_allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i);

    // Blocks and waked by the peer read.
    try testing.expectEqual(total, linux.write(sv[1], data.ptr, data.len));
    // Terminate peer's reception.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(sv[1], linux.SHUT.WR),
    ));
    try utest.expectWaitChild(@intCast(pid), 0);
}

// =============================================================
// Helpers
// =============================================================

/// Create a connected Unix domain stream socket pair.
fn newPair(flags: u32) ![2]i32 {
    var sv: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | flags, 0, &sv),
    ));
    return sv;
}

/// Close both ends of a socket pair.
fn closePair(sv: [2]i32) void {
    _ = linux.close(sv[0]);
    _ = linux.close(sv[1]);
}

/// Write data to the given fd.
fn expectSend(fd: i32, data: []const u8) !void {
    try testing.expectEqual(data.len, linux.write(fd, data.ptr, data.len));
}

/// Read data from the given fd and expect it to match the expected bytes.
fn expectRecv(fd: i32, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    const ret = linux.read(fd, &buf, buf.len);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqualStrings(expected, buf[0..ret]);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
