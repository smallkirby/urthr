//! Unix domain socket.
//!
//! Implements `SocketFs.Backend`.
//!

/// Size in bytes of the receive buffer of each socket.
const buf_size = 64 * 1024;

/// State shared by a connected pair of sockets.
const Conn = struct {
    /// Lock protecting both sockets of the connection.
    lock: Mutex = .{},
    /// Signaled when the state of either socket changes.
    cv: CondVar = .{},
    /// Signaled to wake pollers on either socket.
    ev: Event = .{},
    /// Number of sockets not released yet.
    refs: usize = 2,
};

/// Unix domain socket.
const Socket = struct {
    /// Connection this socket belongs to.
    conn: *Conn = undefined,
    /// Connected peer, or null after the peer is released.
    peer: ?*Socket = null,
    /// Data sent by the peer and not received yet.
    rx: Ring,
    /// Receiving side has been shut down.
    rcv_shutdown: bool = false,
    /// Sending side has been shut down.
    snd_shutdown: bool = false,

    /// Convert descriptor to socket pointer.
    fn from(desc: usize) *Socket {
        return @ptrFromInt(desc);
    }

    /// Allocate an unconnected socket.
    fn create() net.Error!*Socket {
        const allocator = urd.mem.bin;
        const sock = try allocator.create(Socket);
        errdefer allocator.destroy(sock);
        sock.* = .{ .rx = .{
            .data = try allocator.alloc(u8, buf_size),
        } };

        return sock;
    }

    /// Free resources and destroy this socket.
    fn destroy(self: *Socket) void {
        const allocator = urd.mem.bin;
        allocator.free(self.rx.data);
        allocator.destroy(self);
    }

    /// Notify waiters and pollers of a state change.
    ///
    /// Caller must acquire the lock.
    fn notify(self: *Socket) void {
        rtt.expect(self.conn.lock.isLocked());
        self.conn.cv.broadcast();
        self.conn.ev.wakeAll();
    }
};

/// Connect two unconnected sockets to each other.
fn connectPair(a: *Socket, b: *Socket) net.Error!void {
    const conn = try urd.mem.bin.create(Conn);
    conn.* = .{};

    a.conn = conn;
    a.peer = b;
    b.conn = conn;
    b.peer = a;
}

/// Create a pair of connected sockets and return their descriptors.
pub fn openPair() net.Error![2]usize {
    const a = try Socket.create();
    errdefer a.destroy();
    const b = try Socket.create();
    errdefer b.destroy();

    try connectPair(a, b);

    return .{ @intFromPtr(a), @intFromPtr(b) };
}

/// Ring buffer.
const Ring = struct {
    /// Backing storage.
    data: []u8,
    /// Index of the next byte to read.
    head: usize = 0,
    /// Number of bytes buffered.
    len: usize = 0,

    /// Copy bytes from the ring to the buffer.
    fn read(self: *Ring, out: []u8) usize {
        const n = @min(out.len, self.len);
        const first = @min(n, self.data.len - self.head);
        @memcpy(out[0..first], self.data[self.head..][0..first]);
        @memcpy(out[first..n], self.data[0 .. n - first]);
        self.head = (self.head +% n) % self.data.len;
        self.len -= n;
        return n;
    }

    /// Copy bytes into the ring.
    ///
    /// If the ring is full, only a portion of the input may be written.
    /// Returns the number of bytes written.
    fn write(self: *Ring, in: []const u8) usize {
        const n = @min(in.len, self.space());
        const tail = (self.head +% self.len) % self.data.len;
        const first = @min(n, self.data.len - tail);
        @memcpy(self.data[tail..][0..first], in[0..first]);
        @memcpy(self.data[0 .. n - first], in[first..n]);
        self.len += n;
        return n;
    }

    /// Returns the number of bytes available for writing.
    fn space(self: *const Ring) usize {
        return self.data.len - self.len;
    }
};

// =============================================================
// Socket API
// =============================================================

/// Socket backend for Unix domain stream sockets.
pub const socket_backend = fs.SocketFs.Backend{
    .read = sockRead,
    .write = sockWrite,
    .poll = sockPoll,
    .close = sockClose,
    .shutdown = sockShutdown,
    .release = sockRelease,
    .connect = sockConnect,
    .bind = sockBind,
    .listen = sockListen,
    .accept = sockAccept,
    .getEndpoint = sockGetEndpoint,
};

/// Read bytes from a UNIX socket.
fn sockRead(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    const sock = Socket.from(desc);
    const conn = sock.conn;
    if (buf.len == 0) {
        return .{ .len = 0, .from = .unix };
    }

    conn.lock.lock();
    defer conn.lock.unlock();

    while (sock.rx.len == 0) {
        if (sock.rcv_shutdown) {
            return .{ .len = 0, .from = .unix };
        }
        if (nonblock) {
            return fs.Error.WouldBlock;
        }
        conn.cv.wait(&conn.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    const n = sock.rx.read(buf);
    sock.notify();
    return .{ .len = n, .from = .unix };
}

/// Write bytes to a UNIX socket.
fn sockWrite(desc: usize, buf: []const u8, _: ?fs.SocketFs.Endpoint, nonblock: bool) fs.Error!usize {
    const sock = Socket.from(desc);
    const conn = sock.conn;

    conn.lock.lock();
    defer conn.lock.unlock();

    var total: usize = 0;
    while (true) {
        const peer = if (sock.snd_shutdown) null else sock.peer;
        const rx = if (peer) |p| &p.rx else {
            return if (total != 0) total else fs.Error.BrokenPipe;
        };

        const written = rx.write(buf[total..]);
        total += written;

        if (written != 0) {
            sock.notify();
        }
        if (total == buf.len) {
            return total;
        }

        if (nonblock) {
            return if (total != 0) total else fs.Error.WouldBlock;
        }
        conn.cv.wait(&conn.lock, .interruptible) catch {
            return if (total != 0) total else fs.Error.Interrupted;
        };
    }
}

/// Polls a UNIX socket for readability and writability.
fn sockPoll(desc: usize) fs.PollResult {
    const sock = Socket.from(desc);
    const conn = sock.conn;

    conn.lock.lock();
    defer conn.lock.unlock();

    const readable = sock.rx.len != 0;
    const writable = if (sock.peer) |p| p.rx.space() != 0 else true;
    return .{
        .events = .{
            .in = sock.rcv_shutdown or readable,
            .out = sock.snd_shutdown or writable,
            .hup = sock.rcv_shutdown and sock.snd_shutdown,
        },
        .wait = &conn.ev,
    };
}

/// Shut down both directions of the socket and its peer.
fn sockClose(desc: usize) void {
    const sock = Socket.from(desc);
    const conn = sock.conn;

    conn.lock.lock();
    defer conn.lock.unlock();

    sock.rcv_shutdown = true;
    sock.snd_shutdown = true;
    if (sock.peer) |peer| {
        peer.rcv_shutdown = true;
        peer.snd_shutdown = true;
    }
    sock.notify();
}

/// Shut down a direction of a UNIX socket.
fn sockShutdown(desc: usize, how: fs.SocketFs.ShutdownOption) fs.Error!void {
    const sock = Socket.from(desc);
    const conn = sock.conn;

    conn.lock.lock();
    defer conn.lock.unlock();

    if (how != .send) {
        sock.rcv_shutdown = true;
        if (sock.peer) |peer| peer.snd_shutdown = true;
    }
    if (how != .receive) {
        sock.snd_shutdown = true;
        if (sock.peer) |peer| peer.rcv_shutdown = true;
    }
    sock.notify();
}

/// Drop the reference to a UNIX socket held by the file.
fn sockRelease(desc: usize) void {
    const sock = Socket.from(desc);
    const conn = sock.conn;
    const allocator = urd.mem.bin;

    const last = blk: {
        conn.lock.lock();
        defer conn.lock.unlock();
        if (sock.peer) |peer| peer.peer = null;
        conn.refs -= 1;
        break :blk conn.refs == 0;
    };

    sock.destroy();
    if (last) allocator.destroy(conn);
}

/// TODO: connecting to a path is not supported.
fn sockConnect(_: usize, _: fs.SocketFs.Endpoint) fs.Error!void {
    return fs.Error.InvalidArgument;
}

/// TODO: binding to a path is not supported.
fn sockBind(_: usize, _: fs.SocketFs.Endpoint) fs.Error!void {
    return fs.Error.InvalidArgument;
}

/// TODO: listening on a path is not supported.
fn sockListen(_: usize, _: u32) fs.Error!void {
    return fs.Error.InvalidArgument;
}

/// TODO: accepting on a path is not supported.
fn sockAccept(_: usize, _: bool) fs.Error!usize {
    return fs.Error.InvalidArgument;
}

/// TODO: named sockets are not supported.
fn sockGetEndpoint(_: usize, _: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    return .unix;
}

// =============================================================
// Imports
// =============================================================

const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const net = urd.net;
const Mutex = urd.sync.Mutex;
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
