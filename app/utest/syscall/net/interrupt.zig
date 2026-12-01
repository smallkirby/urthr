test "accept fails with EINTR when signaled" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try net.listenOn(41300, 0);
            const sender = try utest.signalParentLater(.{});

            try testing.expectEqual(.INTR, linux.errno(
                linux.accept(server, null, null),
            ));
            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "accept is restarted with SA_RESTART" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try net.listenOn(41301, 0);
            const sender = try utest.signalParentLater(.{ .flags = linux.SA.RESTART });

            const peer = linux.fork();
            if (peer == 0) {
                // Wait until parent starts accepting and be interrupted.
                utest.sleepMs(300);

                _ = net.connectTo(41301) catch linux.exit_group(1);
                linux.exit_group(0);
            }

            // Interrupted and restarted automatically.
            _ = try net.acceptOn(server);

            try utest.expectWaitChild(sender, 0);
            try utest.expectWaitChild(@intCast(peer), 0);
        }
    });
}

test "process blocked in accept can be terminated by SIGTERM" {
    try utest.skipIfNetUnsupported();

    const ret = linux.fork();
    if (ret == 0) {
        const server = net.listenOn(41302, 0) catch linux.exit_group(1);
        _ = linux.accept(server, null, null);
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    utest.sleepMs(50); // give the time for child to start accepting.
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.kill(child, .TERM),
    ));
    try utest.expectWaitChildSignaled(child, .TERM);
}

test "recvfrom on a TCP socket fails with EINTR when signaled" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try net.listenOn(41303, 0);
            const client = try net.connectTo(41303);
            _ = try net.acceptOn(server);
            const sender = try utest.signalParentLater(.{});

            var buf: [1]u8 = undefined;
            const ret = linux.recvfrom(client, &buf, buf.len, 0, null, null);
            try testing.expectEqual(.INTR, linux.errno(ret));
            try utest.expectWaitChild(sender, 0);
        }
    });
}

test "sendto on a full TCP window reports the progress or fails with EINTR when signaled" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try net.listenOn(41304, 0);
            const client = try net.connectTo(41304);
            _ = try net.acceptOn(server);

            // The peer never reads and the window gets full.
            const first = try utest.signalParentLater(.{});
            const partial = linux.sendto(client, &large, large.len, 0, null, 0);
            try testing.expectEqual(.SUCCESS, linux.errno(partial));
            try testing.expect(0 < partial and partial < large.len);
            try utest.expectWaitChild(first, 0);

            // Nothing can be sent anymore.
            const second = try utest.signalParentLater(.{});
            const ret = linux.sendto(client, &large, large.len, 0, null, 0);
            try testing.expectEqual(.INTR, linux.errno(ret));
            try utest.expectWaitChild(second, 0);
        }
    });
}

test "connect can be called again after being interrupted" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try listenWithFullQueue(41305);

            // connect to a socket that whose accept queue is full.
            // The request is dropped.
            const client = try net.newSocket(linux.SOCK.STREAM);
            const sender = try utest.signalParentLater(.{});
            try testing.expectEqual(.INTR, linux.errno(
                connect(client, 41305),
            ));
            try utest.expectWaitChild(sender, 0);

            // Make room in the accept queue.
            _ = try net.acceptOn(server);

            // connect succeeds this time.
            try testing.expectEqual(.SUCCESS, linux.errno(
                connect(client, 41305),
            ));
            const conn = try net.acceptOn(server);
            try testing.expectEqual(4, linux.sendto(client, "ping", 4, 0, null, 0));
            var buf: [16]u8 = undefined;
            const got = linux.recvfrom(conn, &buf, buf.len, 0, null, null);
            try testing.expectEqualStrings("ping", buf[0..got]);
        }
    });
}

test "connect is restarted with SA_RESTART" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const server = try listenWithFullQueue(41306);

            const client = try net.newSocket(linux.SOCK.STREAM);
            const sender = try utest.signalParentLater(.{ .flags = linux.SA.RESTART });

            const acceptor = linux.fork();
            if (acceptor == 0) {
                // Give time for parent to start connect.
                utest.sleepMs(150);

                _ = net.acceptOn(server) catch linux.exit_group(1);
                linux.exit_group(0);
            }

            // Interrupted but restarted automatically.
            try testing.expectEqual(.SUCCESS, linux.errno(
                connect(client, 41306),
            ));
            try utest.expectWaitChild(sender, 0);
            try utest.expectWaitChild(@intCast(acceptor), 0);
        }
    });
}

test "recvfrom on UDP socket fails with EINTR when signaled" {
    try utest.skipIfNetUnsupported();

    try utest.runChild(struct {
        pub fn lambda() !void {
            const sock = try net.newSocket(linux.SOCK.DGRAM);
            const addr = loopbackAddr(41307);
            try testing.expectEqual(.SUCCESS, linux.errno(
                linux.bind(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)),
            ));
            const sender = try utest.signalParentLater(.{});

            var buf: [1]u8 = undefined;
            const ret = linux.recvfrom(sock, &buf, buf.len, 0, null, null);
            try testing.expectEqual(.INTR, linux.errno(ret));
            try utest.expectWaitChild(sender, 0);
        }
    });
}

// =============================================================
// Helpers
// =============================================================

/// Data larger than the TCP receive window.
const large: [128 * 1024]u8 = @splat(0);

/// Get socket address for the loopback interface.
fn loopbackAddr(port: u16) linux.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = net.loopback_addr,
    };
}

/// Connect to the loopback interface on the given port.
fn connect(fd: i32, port: u16) usize {
    const addr = loopbackAddr(port);
    return linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
}

/// Create a listening socket whose accept queue is full.
fn listenWithFullQueue(port: u16) !i32 {
    const server = try net.listenOn(port, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.listen(server, 1),
    ));
    _ = try net.connectTo(port);

    return server;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const net = utest.net;
