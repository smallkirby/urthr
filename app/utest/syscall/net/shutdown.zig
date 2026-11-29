test "SHUT_WR delivers EOF to the peer while the socket can still receive" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41201);
    defer c.deinit();

    const request = "request";
    try testing.expectEqual(
        request.len,
        linux.sendto(c.client, request, request.len, 0, null, 0),
    );
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.client, linux.SHUT.WR),
    ));

    // The server reads the request, and then EOF.
    var buf: [16]u8 = undefined;
    const got = linux.recvfrom(c.conn, &buf, buf.len, 0, null, null);
    try testing.expectEqualStrings(request, buf[0..got]);
    try testing.expectEqual(
        0,
        linux.recvfrom(c.conn, &buf, buf.len, 0, null, null),
    );

    // The client can still receive the response.
    const response = "response";
    try testing.expectEqual(
        response.len,
        linux.sendto(c.conn, response, response.len, 0, null, 0),
    );
    const got2 = linux.recvfrom(c.client, &buf, buf.len, 0, null, null);
    try testing.expectEqualStrings(response, buf[0..got2]);

    // The server closes its side, and the client reads EOF.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.conn, linux.SHUT.WR),
    ));
    try testing.expectEqual(
        0,
        linux.recvfrom(c.client, &buf, buf.len, 0, null, null),
    );
}

test "send after SHUT_WR fails with EPIPE" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41202);
    defer c.deinit();

    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.client, linux.SHUT.WR),
    ));
    try testing.expectEqual(.PIPE, linux.errno(
        linux.sendto(c.client, "x", 1, 0, null, 0),
    ));
}

test "SHUT_RD makes receive return EOF after the buffered data" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41203);
    defer c.deinit();

    try testing.expectEqual(
        1,
        linux.sendto(c.client, "x", 1, 0, null, 0),
    );
    utest.sleepMs(50); // Wait for the data to arrive.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.conn, linux.SHUT.RD),
    ));

    // The write side is still alive.
    var buf: [4]u8 = undefined;
    try testing.expectEqual(
        1,
        linux.sendto(c.conn, "y", 1, 0, null, 0),
    );
    const got = linux.recvfrom(c.client, &buf, buf.len, 0, null, null);
    try testing.expectEqualStrings("y", buf[0..got]);

    // The data received before the shutdown is still readable, and then EOF.
    const got2 = linux.recvfrom(c.conn, &buf, buf.len, 0, null, null);
    try testing.expectEqualStrings("x", buf[0..got2]);
    try testing.expectEqual(0, linux.recvfrom(c.conn, &buf, buf.len, 0, null, null));
}

test "blocked receive is woken up by EOF after SHUT_WR on the peer" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41204);
    defer c.deinit();

    const pid = linux.fork();
    if (pid == 0) {
        var buf: [4]u8 = undefined;
        const ret = linux.recvfrom(c.conn, &buf, buf.len, 0, null, null);
        linux.exit_group(if (ret == 0) 0 else 1);
    }

    utest.sleepMs(100);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.client, linux.SHUT.WR),
    ));
    try utest.expectWaitChild(@intCast(pid), 0);
}

test "shutdown fails with ENOTCONN on a not-connected socket" {
    try utest.skipIfNetUnsupported();

    const fd = try net.newSocket(linux.SOCK.STREAM);
    defer _ = linux.close(fd);
    try testing.expectEqual(.NOTCONN, linux.errno(
        linux.shutdown(fd, linux.SHUT.WR),
    ));
}

test "shutdown fails with EINVAL for an invalid how" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41205);
    defer c.deinit();

    try testing.expectEqual(.INVAL, linux.errno(
        linux.shutdown(c.client, 3),
    ));
}

test "send fails with EPIPE and receive returns EOF" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41206);
    defer c.deinit();

    // The client shuts down first.
    var buf: [4]u8 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.client, linux.SHUT.WR),
    ));
    try testing.expectEqual(0, linux.recvfrom(c.conn, &buf, buf.len, 0, null, null));
    // The server also shuts down its write side.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.conn, linux.SHUT.WR),
    ));
    utest.sleepMs(100); // Wait for the last ACK

    try testing.expectEqual(.PIPE, linux.errno(
        linux.sendto(c.conn, "x", 1, 0, null, 0),
    ));
    try testing.expectEqual(
        0,
        linux.recvfrom(c.conn, &buf, buf.len, 0, null, null),
    );

    // The socket is reported writable.
    var fds = [_]linux.pollfd{.{
        .fd = c.conn,
        .events = linux.POLL.OUT,
        .revents = 0,
    }};
    var timeout: linux.timespec = .{ .sec = 0, .nsec = 0 };
    try testing.expectEqual(
        1,
        linux.ppoll(&fds, fds.len, &timeout, null),
    );
    try testing.expect(fds[0].revents & linux.POLL.OUT != 0);
}

test "blocked send is woken up by SHUT_WR" {
    try utest.skipIfNetUnsupported();

    const c = try Connection.init(41208);
    defer c.deinit();

    const pid = linux.fork();
    if (pid == 0) {
        // Send more than the window and be blocked, that's interrupted by the shutdown of the write side.
        const ret = linux.sendto(c.client, &S.big, S.big.len, 0, null, 0);
        // Send to closed write side.
        const again = linux.sendto(c.client, &S.big, 1, 0, null, 0);

        const ok =
            linux.errno(ret) == .SUCCESS and
            ret > 0 and
            ret < S.big.len and
            linux.errno(again) == .PIPE;
        linux.exit_group(if (ok) 0 else 1);
    }

    utest.sleepMs(300);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.shutdown(c.client, linux.SHUT.WR),
    ));
    try utest.expectWaitChild(@intCast(pid), 0);
}

// =============================================================
// Helpers
// =============================================================

const S = struct {
    var big: [256 * 1024]u8 = @splat('x');
};

/// A TCP connection on the loopback address.
const Connection = struct {
    /// Listening socket.
    listener: i32,
    /// Client side of the connection.
    client: i32,
    /// Server side of the connection, which is accepted from the listening socket.
    conn: i32,

    pub fn init(port: u16) !Connection {
        const listener = try net.listenOn(port, 0);
        errdefer _ = linux.close(listener);
        const client = try net.connectTo(port);
        errdefer _ = linux.close(client);
        const conn = try net.acceptOn(listener);
        errdefer _ = linux.close(conn);

        return .{
            .listener = listener,
            .client = client,
            .conn = conn,
        };
    }

    pub fn deinit(self: Connection) void {
        _ = linux.close(self.conn);
        _ = linux.close(self.client);
        _ = linux.close(self.listener);
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const net = utest.net;
