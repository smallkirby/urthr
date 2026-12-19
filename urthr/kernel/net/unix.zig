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
    /// Connection this socket belongs to, or null if not connected.
    conn: ?*Conn = null,
    /// Connected peer, or null after the peer is released.
    peer: ?*Socket = null,
    /// Data sent by the peer and not received yet.
    rx: RingBuffer(u8, null),
    /// Files sent by the peer and not received yet.
    attachments: std.ArrayList(Attachment) = .empty,
    /// Receiving side has been shut down.
    rcv_shutdown: bool = false,
    /// Sending side has been shut down.
    snd_shutdown: bool = false,
    /// Credential of the peer
    ///
    /// This is recorded when the connection was established.
    /// For a listening socket, its own credential.
    peer_cred: PeerCred = .{},

    /// Name this socket is bound to.
    name: fs.SocketFs.Endpoint.Unix = .{},
    /// Socket node. null if this socket does not have a bound name in FS.
    node: ?fs.Path = null,
    /// State of this socket if listening.
    listener: ?*Listener = null,

    /// Convert descriptor to socket pointer.
    fn from(desc: usize) *Socket {
        return @ptrFromInt(desc);
    }

    /// Allocate an unconnected socket.
    fn create() net.Error!*Socket {
        const allocator = urd.mem.bin;
        const sock = try allocator.create(Socket);
        errdefer allocator.destroy(sock);
        sock.* = .{
            .rx = .init(try allocator.alloc(u8, buf_size)),
        };

        return sock;
    }

    /// Free resources and destroy this socket.
    fn destroy(self: *Socket) void {
        const allocator = urd.mem.bin;
        for (self.attachments.items) |item| {
            item.files.deinit(allocator);
        }
        self.attachments.deinit(allocator);
        allocator.free(self.rx.data);
        allocator.destroy(self);
    }

    /// Notify waiters and pollers of a state change.
    ///
    /// Caller must acquire the lock.
    fn notify(self: *Socket) void {
        const conn = self.conn.?;
        rtt.expect(conn.lock.isLocked());
        conn.cv.broadcast();
        conn.ev.wakeAll();
    }

    /// Get the connection of this socket.
    fn connection(self: *Socket) fs.Error!*Conn {
        return self.conn orelse fs.Error.NotConnected;
    }
};

/// Files attached to a range of the received byte stream.
const Attachment = struct {
    /// Position of the first byte the files are attached to.
    start: usize,
    /// Position next to the last byte the files are attached to.
    end: usize,
    /// Attached files.
    files: FileRefs,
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

/// Create an unconnected socket and return its descriptor.
pub fn open() net.Error!usize {
    const sock = try Socket.create();
    return @intFromPtr(sock);
}

/// Create a pair of connected sockets and return their descriptors.
pub fn openPair() net.Error![2]usize {
    const a = try Socket.create();
    errdefer a.destroy();
    const b = try Socket.create();
    errdefer b.destroy();

    try connectPair(a, b);
    const cred = currentCred();
    a.peer_cred = cred;
    b.peer_cred = cred;

    return .{ @intFromPtr(a), @intFromPtr(b) };
}

// =============================================================
// Listener

/// Maximum number of connections waiting to be accepted by one listening socket.
const max_qlen = 128;

/// State of a listening socket.
const Listener = struct {
    /// Server-side sockets of the connections not accepted yet.
    queue: std.ArrayList(*Socket) = .empty,
    /// Maximum length of the accept queue.
    qlen: usize,
    /// The listening socket has been closed.
    closed: bool = false,
    /// Number of references.
    refs: usize = 1,

    /// Lock protecting the fields.
    lock: Mutex = .{},
    /// Signaled to wake pollers.
    ev: Event = .{},
    /// Signaled when the queue changes or the listener is closed.
    cv: CondVar = .{},

    /// Socket node the socket listens on.
    inode: *fs.Inode,
    /// Name of the listening socket.
    name: fs.SocketFs.Endpoint.Unix,
    /// Credential of the listening process.
    cred: PeerCred,

    /// Head of linked list.
    list_head: List.Head = .{},

    /// List type of listeners.
    const List = InlineDoublyLinkedList(Listener, "list_head");

    /// Drop a reference to the listener.
    ///
    /// If it is a last reference, release the listener's resources.
    fn put(self: *Listener) void {
        const last = blk: {
            lock.lock();
            defer lock.unlock();
            self.refs -= 1;
            break :blk self.refs == 0;
        };

        if (last) {
            self.queue.deinit(urd.mem.bin);
            urd.mem.bin.destroy(self);
        }
    }

    /// Stop accepting connections, and reset the connections not accepted yet.
    ///
    /// Safe to call multiple times.
    fn close(self: *Listener) void {
        lock.lock();
        self.lock.lock();
        const closed = self.closed;
        if (!closed) {
            self.closed = true;
            listeners.remove(self);
            self.cv.broadcast();
            self.ev.wakeAll();
        }
        self.lock.unlock();
        lock.unlock();

        if (closed) {
            return;
        }

        // Close all pending connections in the queue.
        while (true) {
            self.lock.lock();
            const pending = self.queue.pop();
            self.lock.unlock();

            const accepted = pending orelse break;
            sockClose(@intFromPtr(accepted));
            sockRelease(@intFromPtr(accepted));
        }
    }
};

/// Listening sockets.
var listeners: Listener.List = .{};

/// Find the listener on the socket node.
fn findListener(inode: *fs.Inode) ?*Listener {
    rtt.expect(lock.isLocked());
    return listeners.findFirst("inode", inode);
}

// =============================================================
// Socket API
// =============================================================

/// Socket backend for Unix domain stream sockets.
pub const socket_backend = fs.SocketFs.Backend{
    .read = sockRead,
    .recvFiles = sockRecvFiles,
    .write = sockWrite,
    .sendFiles = sockSendFiles,
    .poll = sockPoll,
    .close = sockClose,
    .shutdown = sockShutdown,
    .release = sockRelease,
    .connect = sockConnect,
    .bind = sockBind,
    .listen = sockListen,
    .accept = sockAccept,
    .getEndpoint = sockGetEndpoint,
    .getPeerCred = sockGetPeerCred,
};

/// Lock protecting the names of sockets and listeners.
var lock: Mutex = .{};

/// Read bytes from a UNIX socket.
///
/// When files are also received, they're just discarded.
fn sockRead(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    var result = try sockRecvFiles(desc, buf, nonblock);
    if (result.files) |files| {
        files.deinit(urd.mem.bin);
        result.files = null;
    }
    return result;
}

/// Read bytes and the passed files from a UNIX socket.
///
/// A single read stops at the end of data which has attached files.
fn sockRecvFiles(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    const sock = Socket.from(desc);
    const conn = try sock.connection();
    if (buf.len == 0) {
        return .{ .len = 0, .from = .{ .unix = .{} } };
    }

    conn.lock.lock();
    defer conn.lock.unlock();

    while (sock.rx.isEmpty()) {
        if (sock.rcv_shutdown) {
            return .{ .len = 0, .from = .{ .unix = .{} } };
        }
        if (nonblock) {
            return fs.Error.WouldBlock;
        }
        conn.cv.wait(&conn.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    // Read at most the first chunk with attached files.
    const limit = if (sock.attachments.items.len != 0)
        @min(buf.len, sock.attachments.items[0].end - sock.rx.headPos())
    else
        buf.len;
    const n = sock.rx.popSlice(buf[0..limit]);

    // When at least one byte of chunk with attached files is read, takes the files.
    const files = if (sock.attachments.items.len != 0 and sock.attachments.items[0].start < sock.rx.headPos())
        sock.attachments.orderedRemove(0).files
    else
        null;

    sock.notify();
    return .{
        .len = n,
        .from = .{ .unix = .{} },
        .files = files,
    };
}

/// Write bytes to a UNIX socket.
fn sockWrite(desc: usize, buf: []const u8, _: ?fs.SocketFs.Endpoint, nonblock: bool) fs.Error!usize {
    var files: ?FileRefs = null;
    return sockSendFiles(desc, buf, &files, nonblock);
}

/// Write bytes to a UNIX socket, attaching the files to the first chunk written.
///
/// The files are not passed if no byte is written.
fn sockSendFiles(desc: usize, buf: []const u8, files: *?FileRefs, nonblock: bool) fs.Error!usize {
    const sock = Socket.from(desc);
    const conn = try sock.connection();

    conn.lock.lock();
    defer conn.lock.unlock();

    var total: usize = 0;
    while (true) {
        const peer = if (sock.snd_shutdown) null else sock.peer;
        const receiver = peer orelse {
            return if (total != 0) total else fs.Error.BrokenPipe;
        };

        // Allocate in advance since the files cannot be separated from the data.
        if (files.* != null) {
            receiver.attachments.ensureUnusedCapacity(urd.mem.bin, 1) catch {
                return fs.Error.OutOfMemory;
            };
        }

        // Send data stream first.
        const start = receiver.rx.tailPos();
        const written = receiver.rx.pushSlice(buf[total..]);
        total += written;

        if (written != 0) {
            // Attach files to the first chunk written.
            if (files.*) |frefs| {
                receiver.attachments.appendAssumeCapacity(.{
                    .start = start,
                    .end = start + written,
                    .files = frefs,
                });
                files.* = null; // protocol owns the file reference
            }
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

    const listener = blk: {
        lock.lock();
        defer lock.unlock();
        break :blk sock.listener;
    };
    if (listener) |ls| {
        ls.lock.lock();
        defer ls.lock.unlock();
        return .{
            .events = .{ .in = ls.queue.items.len != 0 },
            .wait = &ls.ev,
        };
    }

    const conn = sock.conn orelse return .{
        .events = .{ .out = true, .hup = true },
    };

    conn.lock.lock();
    defer conn.lock.unlock();

    const readable = !sock.rx.isEmpty();
    const writable = if (sock.peer) |p| !p.rx.isFull() else true;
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

    // If this socket is a listener, close and release it.
    if (sock.listener) |listener| {
        listener.close();
        return;
    }

    // Otherwise, shut down this socket and its peer.
    const conn = sock.conn orelse return;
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
    const conn = try sock.connection();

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
    const allocator = urd.mem.bin;

    // Stop listening.
    if (sock.listener) |listener| {
        listener.close();
        listener.put();
    }
    // Release the reference to the socket node.
    if (sock.node) |node| {
        node.put();
    }
    // If this socket is not connected, just destroy the socket.
    const conn = sock.conn orelse {
        sock.destroy();
        return;
    };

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

/// Connect a UNIX socket to the listening socket bound to the path.
fn sockConnect(desc: usize, ep: fs.SocketFs.Endpoint, nonblock: bool) fs.Error!void {
    const name = switch (ep) {
        .unix => |unix| unix,
        else => return fs.Error.InvalidArgument,
    };
    if (name.len == 0) {
        return fs.Error.InvalidArgument;
    }

    const sock = Socket.from(desc);
    if (sock.conn != null) {
        return fs.Error.AlreadyConnected;
    }

    // Find the listener the path is bound to.
    const path = try fs.resolve(name.path(), urd.mem.bin, true);
    defer path.put();
    const inode = path.dentry.getInode();
    if (inode.ftype != .socket) {
        return fs.Error.ConnectionRefused;
    }
    const cred = urd.sched.getCurrent().group.getCredential();
    try inode.checkAccess(cred, .wo);

    const listener = blk: {
        lock.lock();
        defer lock.unlock();

        // Cannot connect from listening socket.
        if (sock.listener != null) {
            return fs.Error.InvalidArgument;
        }
        // Find the listener bound to the inode.
        const ls = findListener(inode) orelse {
            return fs.Error.ConnectionRefused;
        };
        ls.refs += 1;

        break :blk ls;
    };
    defer listener.put();

    // Create the server-side socket for the connection.
    const server = Socket.create() catch return fs.Error.OutOfMemory;
    errdefer server.destroy();
    server.name = listener.name;

    listener.lock.lock();
    defer listener.lock.unlock();

    while (true) {
        if (listener.closed) {
            return fs.Error.ConnectionRefused;
        }
        if (listener.queue.items.len < listener.qlen) {
            break;
        }
        if (nonblock) {
            return fs.Error.WouldBlock;
        }
        listener.cv.wait(&listener.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    try listener.queue.ensureUnusedCapacity(urd.mem.bin, 1);
    connectPair(sock, server) catch return fs.Error.OutOfMemory;
    sock.peer_cred = listener.cred;
    server.peer_cred = currentCred();
    listener.queue.appendAssumeCapacity(server);

    listener.cv.broadcast();
    listener.ev.wakeAll();
}

/// Bind a UNIX socket to a path by creating a socket node.
fn sockBind(desc: usize, ep: fs.SocketFs.Endpoint) fs.Error!void {
    const name = switch (ep) {
        .unix => |unix| unix,
        else => return fs.Error.InvalidArgument,
    };
    // TODO: auto-bind is not supported
    if (name.len == 0) {
        return fs.Error.InvalidArgument;
    }

    const sock = Socket.from(desc);
    lock.lock();
    defer lock.unlock();

    // Already bound to a socket node.
    if (sock.node != null) {
        return fs.Error.InvalidArgument;
    }

    const umask = urd.sched.getCurrent().fs.info.umask;
    const mode = umask.apply(.{});
    const result = fs.createSocketNode(name.path(), mode, urd.mem.bin);
    sock.node = result catch |err| return switch (err) {
        fs.Error.Unsupported => fs.Error.NotPermitted,
        else => err,
    };
    sock.name = name;
}

/// Mark a bound UNIX socket as listening for incoming connections.
fn sockListen(desc: usize, qlen: u32) fs.Error!void {
    const sock = Socket.from(desc);
    const len = std.math.clamp(@as(usize, qlen), 1, max_qlen);

    lock.lock();
    defer lock.unlock();

    // TODO: auto-bind is not supported
    const node = sock.node orelse {
        return fs.Error.InvalidArgument;
    };
    if (sock.conn != null) {
        return fs.Error.InvalidArgument;
    }

    const cred = currentCred();
    sock.peer_cred = cred;

    // If already listening, update the queue length and credential.
    if (sock.listener) |ls| {
        ls.lock.lock();
        defer ls.lock.unlock();
        ls.qlen = len;
        ls.cred = cred;
        return;
    }

    const ls = urd.mem.bin.create(Listener) catch {
        return fs.Error.OutOfMemory;
    };
    ls.* = .{
        .qlen = len,
        .inode = node.dentry.getInode(),
        .name = sock.name,
        .cred = cred,
    };
    listeners.append(ls);
    sock.listener = ls;
}

/// Take a connection from the queue of the listening UNIX socket.
///
/// Returns the descriptor of the server-side socket of the connection.
fn sockAccept(desc: usize, nonblock: bool) fs.Error!usize {
    const sock = Socket.from(desc);

    const listener = blk: {
        lock.lock();
        defer lock.unlock();
        break :blk sock.listener orelse return fs.Error.InvalidArgument;
    };

    listener.lock.lock();
    defer listener.lock.unlock();

    while (listener.queue.items.len == 0) {
        if (listener.closed) {
            return fs.Error.InvalidArgument;
        }
        if (nonblock) {
            return fs.Error.WouldBlock;
        }
        listener.cv.wait(&listener.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    const server = listener.queue.orderedRemove(0);
    listener.cv.broadcast();
    return @intFromPtr(server);
}

/// Get the name of a UNIX socket.
fn sockGetEndpoint(desc: usize, host: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    const sock = Socket.from(desc);
    switch (host) {
        .local => {
            lock.lock();
            defer lock.unlock();
            return .{ .unix = sock.name };
        },
        .remote => {
            const conn = try sock.connection();
            conn.lock.lock();
            defer conn.lock.unlock();

            const peer = sock.peer orelse return .{ .unix = .{} };
            lock.lock();
            defer lock.unlock();
            return .{ .unix = peer.name };
        },
    }
}

/// Get the credential of the peer of a UNIX socket.
fn sockGetPeerCred(desc: usize) PeerCred {
    return Socket.from(desc).peer_cred;
}

// =============================================================
// Helpers
// =============================================================

/// Get the credential of the current process.
fn currentCred() PeerCred {
    const group = urd.sched.getCurrent().group;
    const cred = group.getCredential();
    return .{
        .pid = group.getTgid(),
        .uid = cred.euid,
        .gid = cred.egid,
    };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const rtt = common.rtt;
const InlineDoublyLinkedList = common.typing.InlineDoublyLinkedList;
const RingBuffer = common.ring.RingBuffer;
const urd = @import("urthr");
const fs = urd.fs;
const net = urd.net;
const PeerCred = fs.SocketFs.PeerCred;
const FileRefs = fs.SocketFs.FileRefs;
const Mutex = urd.sync.Mutex;
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
