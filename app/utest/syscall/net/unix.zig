test "bind creates a socket node with the mode masked by umask" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const orig = umask(0o022);
    defer _ = umask(orig);

    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try bindPath(fd, mnt ++ "/s1");

    const stx = try utest.fs.statx(mnt ++ "/s1", 0);
    try testing.expectEqual(linux.S.IFSOCK, stx.mode & linux.S.IFMT);
    try testing.expectEqual(0o755, stx.mode & 0o777);
}

test "bind to an existing path fails with EADDRINUSE" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd1 = try newSocket(false);
    defer _ = linux.close(fd1);
    const fd2 = try newSocket(false);
    defer _ = linux.close(fd2);

    try bindPath(fd1, mnt ++ "/s1");
    try utest.expectErrno(.ADDRINUSE, bindRaw(fd2, mnt ++ "/s1"));
    try utest.expectErrno(.ADDRINUSE, bindRaw(fd2, "/"));
    try utest.expectErrno(.ADDRINUSE, bindRaw(fd2, mnt));
}

test "bind to a path of an existing regular file fails with EADDRINUSE" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const file = try utest.fs.createfd(mnt ++ "/f1");
    _ = linux.close(file);

    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try utest.expectErrno(.ADDRINUSE, bindRaw(fd, mnt ++ "/f1"));
}

test "bind on an already bound socket fails with EINVAL" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    try bindPath(fd, mnt ++ "/s1");
    try utest.expectErrno(.INVAL, bindRaw(fd, mnt ++ "/s2"));
}

test "bind with an empty path fails with EINVAL since auto-bind is not supported" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    const addr: linux.sockaddr.un = .{ .path = @splat(0) };
    try utest.expectErrno(.INVAL, linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sa_family_t)));
}

test "bind with a missing parent directory fails with ENOENT" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try utest.expectErrno(.NOENT, bindRaw(fd, mnt ++ "/dne/s1"));
}

test "opening a socket node fails with ENXIO" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try bindPath(fd, mnt ++ "/s1");

    try utest.expectErrno(.NXIO, linux.open(mnt ++ "/s1", .{ .ACCMODE = .RDWR }, 0));
}

test "closing a bound socket leaves the node, and unlink makes the path reusable" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd1 = try newSocket(false);
    try bindPath(fd1, mnt ++ "/s1");
    _ = linux.close(fd1);

    const fd2 = try newSocket(false);
    defer _ = linux.close(fd2);
    try utest.expectErrno(.ADDRINUSE, bindRaw(fd2, mnt ++ "/s1"));

    try utest.expectSuccess(linux.unlink(mnt ++ "/s1"));
    try bindPath(fd2, mnt ++ "/s1");
}

test "getsockname of a bound socket reports the path" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try bindPath(fd, mnt ++ "/s1");

    var addr: linux.sockaddr.un = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    try utest.expectSuccess(linux.getsockname(fd, @ptrCast(&addr), &len));

    const path = mnt ++ "/s1";
    try testing.expectEqual(linux.AF.UNIX, addr.family);
    try testing.expectEqual(@sizeOf(linux.sa_family_t) + path.len + 1, len);
    try testing.expectEqualStrings(path, std.mem.sliceTo(&addr.path, 0));
}

test "getsockname of an unbound socket reports only the family" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    var addr: linux.sockaddr.un = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    try utest.expectSuccess(linux.getsockname(fd, @ptrCast(&addr), &len));
    try testing.expectEqual(linux.AF.UNIX, addr.family);
    try testing.expectEqual(@sizeOf(linux.sa_family_t), len);
}

test "an unconnected socket fails read, send and getpeername with ENOTCONN" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    var buf: [4]u8 = undefined;
    try utest.expectErrno(.NOTCONN, linux.read(fd, &buf, buf.len));
    try utest.expectErrno(
        .NOTCONN,
        linux.sendto(fd, "x", 1, linux.MSG.NOSIGNAL, null, 0),
    );

    var addr: linux.sockaddr.un = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    try utest.expectErrno(.NOTCONN, linux.getpeername(fd, @ptrCast(&addr), &len));
}

test "poll of an unconnected socket reports POLLOUT and POLLHUP" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    var pfd = [_]linux.pollfd{.{
        .fd = fd,
        .events = linux.POLL.IN | linux.POLL.OUT,
        .revents = 0,
    }};
    try testing.expectEqual(1, linux.poll(&pfd, 1, 0));
    try testing.expectEqual(linux.POLL.OUT | linux.POLL.HUP, pfd[0].revents);
}

test "socket with a type other than SOCK_STREAM fails with ESOCKTNOSUPPORT" {
    try utest.expectErrno(.SOCKTNOSUPPORT, linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM, 0));
}

test "connect, accept and exchange data" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);
    const cli = try newSocket(false);
    defer _ = linux.close(cli);

    try utest.expectSuccess(connectRaw(cli, mnt ++ "/s1"));
    const conn = try accept(srv);
    defer _ = linux.close(conn);

    try expectSend(cli, "ping");
    try expectRecv(conn, "ping");
    try expectSend(conn, "pong");
    try expectRecv(cli, "pong");
}

test "connect to a bound socket that is not listening fails with ECONNREFUSED" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newSocket(false);
    defer _ = linux.close(srv);
    try bindPath(srv, mnt ++ "/s1");

    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectErrno(.CONNREFUSED, connectRaw(cli, mnt ++ "/s1"));
}

test "connect to a regular file fails with ECONNREFUSED" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const file = try utest.fs.createfd(mnt ++ "/f1");
    _ = linux.close(file);

    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectErrno(.CONNREFUSED, connectRaw(cli, mnt ++ "/f1"));
}

test "connect to a missing path fails with ENOENT" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectErrno(.NOENT, connectRaw(cli, mnt ++ "/s1"));
}

test "connect after the listener is closed fails with ECONNREFUSED" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    _ = linux.close(srv);

    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectErrno(.CONNREFUSED, connectRaw(cli, mnt ++ "/s1"));
}

test "unlink keeps the established connection but refuses new ones" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);
    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectSuccess(connectRaw(cli, mnt ++ "/s1"));

    try utest.expectSuccess(linux.unlink(mnt ++ "/s1"));

    const conn = try accept(srv);
    defer _ = linux.close(conn);
    try expectSend(cli, "x");
    try expectRecv(conn, "x");

    const cli2 = try newSocket(false);
    defer _ = linux.close(cli2);
    try utest.expectErrno(.NOENT, connectRaw(cli2, mnt ++ "/s1"));
}

test "listen on an unbound socket fails with EINVAL" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try utest.expectErrno(.INVAL, linux.listen(fd, 1));
}

test "accept on a socket that is not listening fails with EINVAL" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);
    try utest.expectErrno(.INVAL, linux.accept(fd, null, null));
}

test "non-blocking accept without a pending connection fails with EAGAIN" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, true);
    defer _ = linux.close(srv);

    try utest.expectErrno(.AGAIN, linux.accept(srv, null, null));
}

test "connect on a connected socket fails with EISCONN" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);
    const cli = try newSocket(false);
    defer _ = linux.close(cli);

    try utest.expectSuccess(connectRaw(cli, mnt ++ "/s1"));
    try utest.expectErrno(.ISCONN, connectRaw(cli, mnt ++ "/s1"));
}

test "connect on a listening socket fails with EINVAL" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);
    try utest.expectErrno(.INVAL, connectRaw(srv, mnt ++ "/s1"));
}

test "getsockname and getpeername report the names of both ends" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const path = mnt ++ "/s1";
    const srv = try newListener(path, 4, false);
    defer _ = linux.close(srv);
    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectSuccess(connectRaw(cli, path));
    const conn = try accept(srv);
    defer _ = linux.close(conn);

    try expectName(linux.getsockname, cli, null);
    try expectName(linux.getpeername, cli, path);
    try expectName(linux.getsockname, conn, path);
    try expectName(linux.getpeername, conn, null);
}

test "poll of a listening socket reports POLLIN only if a connection is pending" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);

    var pfd = [_]linux.pollfd{.{
        .fd = srv,
        .events = linux.POLL.IN | linux.POLL.OUT,
        .revents = 0,
    }};
    try testing.expectEqual(0, linux.poll(&pfd, 1, 0));

    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectSuccess(connectRaw(cli, mnt ++ "/s1"));
    try testing.expectEqual(1, linux.poll(&pfd, 1, 0));
    try testing.expectEqual(linux.POLL.IN, pfd[0].revents);

    const conn = try accept(srv);
    _ = linux.close(conn);
    try testing.expectEqual(0, linux.poll(&pfd, 1, 0));
}

test "non-blocking connect to a full backlog fails with EAGAIN until a connection is accepted" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 1, false);
    defer _ = linux.close(srv);

    var clients: [4]i32 = undefined;
    var connected: usize = 0;
    defer for (clients[0..connected]) |fd| {
        _ = linux.close(fd);
    };

    // Fill the backlog.
    var refused: ?i32 = null;
    defer if (refused) |fd| {
        _ = linux.close(fd);
    };
    for (&clients) |*slot| {
        const fd = try newSocket(true);
        const ret = connectRaw(fd, mnt ++ "/s1");
        if (linux.errno(ret) == .AGAIN) {
            refused = fd;
            break;
        }
        try utest.expectSuccess(ret);
        slot.* = fd;
        connected += 1;
    }
    try testing.expect(connected >= 1);
    const full = refused orelse return error.TestUnexpectedResult;

    // Accepting a connection makes room for another connection.
    const conn = try accept(srv);
    defer _ = linux.close(conn);
    try utest.expectSuccess(connectRaw(full, mnt ++ "/s1"));
}

test "closing a listener resets the connections not accepted yet" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    const cli = try newSocket(false);
    defer _ = linux.close(cli);
    try utest.expectSuccess(connectRaw(cli, mnt ++ "/s1"));

    _ = linux.close(srv);

    var buf: [4]u8 = undefined;
    try testing.expectEqual(0, linux.read(cli, &buf, buf.len));
    try utest.expectErrno(
        .PIPE,
        linux.sendto(cli, "x", 1, linux.MSG.NOSIGNAL, null, 0),
    );
}

test "blocking accept is woken up by a connect" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);

    const pid = linux.fork();
    if (pid == 0) {
        utest.sleepMs(100);
        const cli = newSocket(false) catch {
            linux.exit_group(1);
        };
        if (linux.errno(connectRaw(cli, mnt ++ "/s1")) != .SUCCESS) {
            linux.exit_group(1);
        }
        linux.exit_group(0);
    }

    const conn = try accept(srv);
    _ = linux.close(conn);
    try utest.expectWaitChild(@intCast(pid), 0);
}

test "blocking connect to a full backlog is woken up by an accept" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 1, false);
    defer _ = linux.close(srv);

    // Fill the backlog.
    var clients: [4]i32 = undefined;
    var connected: usize = 0;
    defer for (clients[0..connected]) |fd| {
        _ = linux.close(fd);
    };
    while (connected < clients.len) {
        const fd = try newSocket(true);
        const ret = connectRaw(fd, mnt ++ "/s1");
        if (linux.errno(ret) == .AGAIN) {
            _ = linux.close(fd);
            break;
        }
        try utest.expectSuccess(ret);
        clients[connected] = fd;
        connected += 1;
    }
    try testing.expect(connected < clients.len);

    const pid = linux.fork();
    if (pid == 0) {
        const cli = newSocket(false) catch {
            linux.exit_group(1);
        };
        if (linux.errno(connectRaw(cli, mnt ++ "/s1")) != .SUCCESS) {
            linux.exit_group(1);
        }
        linux.exit_group(0);
    }

    utest.sleepMs(100);
    const conn = try accept(srv);
    _ = linux.close(conn);
    try utest.expectWaitChild(@intCast(pid), 0);
}

test "SO_PEERCRED of a socketpair reports the creating process" {
    var fds: [2]i32 = undefined;
    try utest.expectSuccess(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds));
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };

    const expected = getMyCred();
    for (fds) |fd| try testing.expectEqual(
        expected,
        try getPeerCred(fd),
    );
}

test "SO_PEERCRED reports the listener to the client and the client to the server" {
    try Tmpfs.setup();
    defer Tmpfs.deinit();

    const srv = try newListener(mnt ++ "/s1", 4, false);
    defer _ = linux.close(srv);

    // Allow unprivileged child to connect.
    try utest.expectSuccess(linux.chmod(mnt ++ "/s1", 0o777));
    const listener_cred = getMyCred();

    // Connect from unprivileged child.
    const pid = linux.fork();
    try utest.expectSuccess(pid);
    if (pid == 0) {
        _ = linux.setgid(1001);
        _ = linux.setuid(1000);

        const cli = newSocket(false) catch {
            linux.exit(1);
        };
        if (linux.errno(connectRaw(cli, mnt ++ "/s1")) != .SUCCESS) {
            linux.exit(2);
        }
        const cred = getPeerCred(cli) catch {
            linux.exit(3);
        };
        if (!std.meta.eql(cred, listener_cred)) {
            linux.exit(4);
        }
        linux.exit(0);
    }

    // Credential is still available after the client exits.
    try utest.expectWaitChild(@intCast(pid), 0);

    const conn = try accept(srv);
    defer _ = linux.close(conn);
    try testing.expectEqual(Ucred{
        .pid = @intCast(pid),
        .uid = 1000,
        .gid = 1001,
    }, try getPeerCred(conn));
}

test "SO_PEERCRED of an unconnected socket reports no peer" {
    const fd = try newSocket(false);
    defer _ = linux.close(fd);

    const none = std.math.maxInt(u32);
    try testing.expectEqual(Ucred{
        .pid = 0,
        .uid = none,
        .gid = none,
    }, try getPeerCred(fd));
}

// =============================================================
// Helpers
// =============================================================

const Ucred = extern struct {
    pid: i32,
    uid: u32,
    gid: u32,
};

/// Create an unconnected UNIX stream socket.
fn newSocket(nonblocking: bool) !i32 {
    const flags: u32 = if (nonblocking) linux.SOCK.NONBLOCK else 0;
    const ret = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | flags, 0);
    try utest.expectSuccess(ret);
    return @intCast(ret);
}

/// Bind the socket to the path, and return the raw result.
fn bindRaw(fd: i32, comptime path: []const u8) usize {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sa_family_t) + path.len + 1);
}

/// Bind the socket to the path, and expect it to succeed.
fn bindPath(fd: i32, comptime path: []const u8) !void {
    try utest.expectSuccess(bindRaw(fd, path));
}

/// Create a UNIX stream socket listening on the path.
fn newListener(comptime path: []const u8, backlog: u32, nonblocking: bool) !i32 {
    const fd = try newSocket(nonblocking);
    errdefer _ = linux.close(fd);
    try bindPath(fd, path);
    try utest.expectSuccess(linux.listen(fd, backlog));
    return fd;
}

/// Connect the socket to the path, and return the raw result.
fn connectRaw(fd: i32, comptime path: []const u8) usize {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sa_family_t) + path.len + 1);
}

/// Accept a connection.
fn accept(fd: i32) !i32 {
    const ret = linux.accept(fd, null, null);
    try utest.expectSuccess(ret);
    return @intCast(ret);
}

/// Send the data.
fn expectSend(fd: i32, data: []const u8) !void {
    try testing.expectEqual(data.len, linux.sendto(fd, data.ptr, data.len, linux.MSG.NOSIGNAL, null, 0));
}

/// Receive the same data.
fn expectRecv(fd: i32, expected: []const u8) !void {
    var buf: [16]u8 = undefined;
    try testing.expectEqual(expected.len, linux.read(fd, &buf, expected.len));
    try testing.expectEqualStrings(expected, buf[0..expected.len]);
}

/// Expect that the getter reports the path, or only the family if the path is null.
fn expectName(getter: anytype, fd: i32, path: ?[]const u8) !void {
    var addr: linux.sockaddr.un = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    try utest.expectSuccess(getter(fd, @ptrCast(&addr), &len));
    try testing.expectEqual(linux.AF.UNIX, addr.family);

    if (path) |p| {
        try testing.expectEqual(@sizeOf(linux.sa_family_t) + p.len + 1, len);
        try testing.expectEqualStrings(p, std.mem.sliceTo(&addr.path, 0));
    } else {
        try testing.expectEqual(@sizeOf(linux.sa_family_t), len);
    }
}

/// Get the current process's credentials.
fn getMyCred() Ucred {
    return .{
        .pid = linux.getpid(),
        .uid = linux.geteuid(),
        .gid = linux.getegid(),
    };
}

/// Get a peer's credentials.
fn getPeerCred(fd: i32) !Ucred {
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    try utest.expectSuccess(linux.getsockopt(
        fd,
        linux.SOL.SOCKET,
        linux.SO.PEERCRED,
        std.mem.asBytes(&cred),
        &len,
    ));
    try testing.expectEqual(@sizeOf(Ucred), len);
    return cred;
}

/// Thin wrapper for umask syscall.
fn umask(mask: usize) usize {
    return linux.syscall1(.umask, mask);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Tmpfs = utest.fs.Tmpfs;
const mnt = Tmpfs.mnt;
