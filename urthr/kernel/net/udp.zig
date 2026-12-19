//! UDP: User Datagram Protocol implementation.

pub const vtable = net.ip.Protocol.Vtable{
    .input = inputImpl,
};

/// Handle an incoming UDP packet.
fn inputImpl(
    iphdr: net.ip.HeaderReader,
    iface: *const net.ip.Interface,
    data: []const u8,
) net.Error!void {
    if (data.len < @sizeOf(Header)) {
        log.warn("Too small UDP packet: {d}", .{data.len});
        return net.Error.InvalidPacket;
    }

    var pseudo_data = std.mem.zeroInit(PseudoHeader, .{});
    const pseudo = net.util.WireWriter(PseudoHeader).new(&pseudo_data);
    const hdr = net.util.WireReader(Header).new(data);

    // Validate data.
    if (data.len < hdr.read(.length)) {
        log.warn("UDP packet length mismatch: header {d}, actual {d}", .{ hdr.read(.length), data.len });
        return net.Error.InvalidPacket;
    }

    // If the checksum field is non-zero, validate the checksum.
    if (hdr.read(.checksum) != 0) {
        pseudo.write(.src, iphdr.read(.src_addr));
        pseudo.write(.dst, iphdr.read(.dest_addr));
        pseudo.write(.protocol, .udp);
        pseudo.write(.length, hdr.read(.length));

        const pseudo_sum = net.util.calcChecksum(std.mem.asBytes(&pseudo_data));
        if (net.util.calcChecksumFrom(data, ~pseudo_sum) != 0) {
            log.warn("Invalid UDP checksum", .{});
            return net.Error.InvalidPacket;
        }
    }

    // Debug print the packet.
    print(data, trace);

    // Find the socket matching the destination endpoint.
    const local = Endpoint{
        .ip = iphdr.read(.dest_addr),
        .port = hdr.read(.dst),
    };
    const remote = Endpoint{
        .ip = iphdr.read(.src_addr),
        .port = hdr.read(.src),
    };
    const sock = sock_table.select(local) orelse {
        trace("No socket found for local endpoint {f}:{d}, remote endpoint {f}:{d}", .{ local.ip, local.port, remote.ip, remote.port });
        if (!net.icmp.canReplyError(iface, remote.ip, local.ip)) {
            return;
        }
        return try net.icmp.output(iface.unicast, remote.ip, .{ .unreach = {} });
    };

    // Push the payloda to the socket's pending data list.
    const payload = data[@sizeOf(Header)..hdr.read(.length)];
    try sock.push(remote, payload);
}

/// Send a UDP packet to the remote endpoint.
fn output(src: Endpoint, dest: Endpoint, data: []const u8) net.Error!void {
    var nbuf = try net.NetBuffer.init(
        @sizeOf(Header) + data.len,
        urd.mem.bin,
    );
    errdefer nbuf.deinit();

    // Construct UDP header.
    const len: u16 = @intCast(@sizeOf(Header) + data.len);
    const hdrp = try nbuf.append(@sizeOf(Header));
    const hdr = net.util.WireWriter(Header).new(hdrp);
    hdr.write(.src, src.port);
    hdr.write(.dst, dest.port);
    hdr.write(.length, len);
    hdr.write(.checksum, 0);

    // Copy payload data.
    const payload = try nbuf.append(data.len);
    @memcpy(payload, data);

    // Construct pseudo header for checksum calculation.
    var pseudo_data = std.mem.zeroInit(PseudoHeader, .{});
    const pseudo = net.util.WireWriter(PseudoHeader).new(&pseudo_data);
    pseudo.write(.src, src.ip);
    pseudo.write(.dst, dest.ip);
    pseudo.write(.zero, 0);
    pseudo.write(.protocol, .udp);
    pseudo.write(.length, len);

    // Calculate checksum.
    const pseudo_sum = net.util.calcChecksum(std.mem.asBytes(&pseudo_data));
    const sum = net.util.calcChecksumFrom(nbuf.data(), ~pseudo_sum);
    hdr.write(.checksum, if (sum == 0) 0xFFFF else sum);

    // Send the packet via IP layer.
    try net.ip.output(src.ip, dest.ip, .udp, &nbuf);
}

// =============================================================
// Socket API
// =============================================================

/// Open a UDP socket and return its descriptor.
///
/// The socket is not bound to any local endpoint at this point.
pub fn open() net.Error!usize {
    const sock = try sock_table.allocate();
    return sock_table.indexOf(sock);
}

/// Close the socket associated with the given descriptor.
pub fn close(desc: usize) void {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);
    sock_table.release(sock);
}

/// Bind the socket to the local endpoint.
pub fn bind(desc: usize, local: Endpoint) net.Error!void {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);

    // Assign an ephemeral port if the local endpoint's port is unset.
    var ep = local;
    if (ep.port == 0) {
        ep.port = selectDynamicPort();
    }

    // Check if the local endpoint is already used by another socket.
    if (sock_table.select(ep)) |_| {
        return net.Error.Duplicated;
    }

    sock.ep = ep;
}

/// Connect the socket to a remote endpoint.
pub fn connect(desc: usize, remote: Endpoint) net.Error!void {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);

    try selectLocalEndpoint(&sock.ep, remote);
    sock.remote = remote;
}

pub const RecvResult = struct {
    /// Data received from the socket.
    ///
    /// Points to the buffer passed to `recvfrom()`.
    data: []const u8,
    /// Remote endpoint of the received packet.
    remote: Endpoint,
};

/// Receive a UDP data from the socket.
/// If the out buffer length is smaller than the received packet, the packet is truncated and lost.
pub fn recvfrom(desc: usize, buf: []u8, nonblock: bool) net.Error!RecvResult {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);

    const pending: *const PendingEntry = while (true) {
        const ie = sock.lock.lockDisableIrq();
        defer sock.lock.unlockRestoreIrq(ie);

        // Check if there is pending data.
        if (sock.pending_data.popFirst()) |node| {
            break @fieldParentPtr("_node", node);
        }

        // TODO: should return an error if the socket is closed while waiting

        if (nonblock) {
            return net.Error.WouldBlock;
        }

        // Wait for incoming data.
        sock.cv.wait(&sock.lock, .interruptible) catch {
            return net.Error.Interrupted;
        };
    };

    const len = @min(buf.len, pending.data.len);
    @memcpy(buf[0..len], pending.data[0..len]);
    sock.free(pending);

    return .{
        .data = buf[0..len],
        .remote = pending.remote,
    };
}

/// Send a UDP packet to the remote endpoint via the socket.
///
/// If the socket is not bound to a local endpoint, appropriate interface is selected.
pub fn sendto(desc: usize, data: []const u8, remote: Endpoint) net.Error!void {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);

    try selectLocalEndpoint(&sock.ep, remote);
    try output(sock.ep, remote, data);
}

/// Select a local endpoint to reach the given remote endpoint,
///
/// If a local port is not specified, implicitly binding an ephemeral port.
fn selectLocalEndpoint(local: *Endpoint, remote: Endpoint) net.Error!void {
    // Select a local port.
    if (local.port == 0) {
        local.port = selectDynamicPort();
    }
    // Select a local IP.
    if (local.ip.eql(.any)) {
        const iface = net.ip.ifaceLookup(remote.ip) orelse {
            log.err("No interface found for remote IP: {f}", .{remote.ip});
            return net.Error.Unavailable;
        };
        local.ip = iface.unicast;
    }
}

/// Range of dynamic UDP ports that can be used for automatic local port assignment.
const dynamic_port = Range{
    .start = 49152,
    .end = 65535,
};

/// Select an available dynamic port for automatic local port assignment.
fn selectDynamicPort() Port {
    for (dynamic_port.start..dynamic_port.end) |port| {
        _ = sock_table.select(.{ .ip = .any, .port = @intCast(port) }) orelse {
            return @intCast(port);
        };
    } else @panic("UDP dynamic port exhaustion");
}

// =============================================================
// Socket FS backend implementation

/// Socket backend.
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

/// Receives a UDP packet along with the sender's endpoint.
fn sockRead(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    const result = recvfrom(
        desc,
        buf,
        nonblock,
    ) catch |err| return switch (err) {
        net.Error.WouldBlock => fs.Error.WouldBlock,
        net.Error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.Unsupported,
    };
    return .{
        .len = result.data.len,
        .from = .{ .inet = .{
            .addr = result.remote.ip,
            .port = result.remote.port,
        } },
    };
}

/// Sends a UDP packet to `dest`, or to the connected remote endpoint if `dest` is null.
fn sockWrite(desc: usize, buf: []const u8, dest: ?fs.SocketFs.Endpoint, _: bool) fs.Error!usize {
    const sock = sock_table.get(desc);
    rtt.expectEqual(.open, sock.state);

    const remote: Endpoint = if (dest) |d| switch (d) {
        .inet => |inet| .{ .ip = inet.addr, .port = inet.port },
        else => return fs.Error.InvalidArgument,
    } else sock.remote;
    sendto(desc, buf, remote) catch return fs.Error.Unsupported;

    return buf.len;
}

/// Polls a UDP socket for readability and writability.
fn sockPoll(desc: usize) fs.PollResult {
    const sock = sock_table.get(desc);
    const ie = sock.lock.lockDisableIrq();
    defer sock.lock.unlockRestoreIrq(ie);

    return .{
        .events = .{
            .in = sock.pending_data.first != null,
            // Sending a UDP datagram never blocks on socket state.
            .out = true,
        },
        .wait = &sock.ev,
    };
}

/// Close a UDP socket.
fn sockClose(desc: usize) void {
    close(desc);
}

/// Shutting down a direction of UDP socket is not supported.
fn sockShutdown(_: usize, _: fs.SocketFs.ShutdownOption) fs.Error!void {
    return fs.Error.Unsupported;
}

/// UDP sockets are released by close.
fn sockRelease(_: usize) void {}

/// Connect a UDP socket to the given remote endpoint.
fn sockConnect(desc: usize, ep: fs.SocketFs.Endpoint, _: bool) fs.Error!void {
    const inet = switch (ep) {
        .inet => |inet| inet,
        else => return fs.Error.InvalidArgument,
    };
    connect(desc, .{
        .ip = inet.addr,
        .port = inet.port,
    }) catch return fs.Error.Unsupported;
}

/// Bind a UDP socket to the given local endpoint.
fn sockBind(desc: usize, ep: fs.SocketFs.Endpoint) fs.Error!void {
    const inet = switch (ep) {
        .inet => |inet| inet,
        else => return fs.Error.InvalidArgument,
    };
    bind(desc, .{
        .ip = inet.addr,
        .port = inet.port,
    }) catch |err| return switch (err) {
        net.Error.Duplicated => fs.Error.AlreadyExists,
        else => fs.Error.InvalidArgument,
    };
}

/// UDP sockets cannot listen.
fn sockListen(_: usize, _: u32) fs.Error!void {
    return fs.Error.Unsupported;
}

/// UDP sockets cannot accept connections.
fn sockAccept(_: usize, _: bool) fs.Error!usize {
    return fs.Error.Unsupported;
}

/// Get the endpoint information of the UDP socket.
fn sockGetEndpoint(desc: usize, host: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    const sock = sock_table.get(desc);
    const ie = sock.lock.lockDisableIrq();
    defer sock.lock.unlockRestoreIrq(ie);

    const ep = switch (host) {
        .local => sock.ep,
        .remote => sock.remote,
    };
    if (host == .remote and ep.eql(.empty)) {
        return fs.Error.NotConnected;
    }

    return .{ .inet = .{ .addr = ep.ip, .port = ep.port } };
}

// =============================================================
// Internals

/// Socket table instance.
var sock_table: SocketTable = .{};

const Endpoint = struct {
    /// IP address.
    ip: IpAddr,
    /// UDP port.
    port: Port,

    const empty = Endpoint{ .ip = .any, .port = 0 };

    pub fn eql(self: Endpoint, other: Endpoint) bool {
        return self.ip.eql(other.ip) and self.port == other.port;
    }
};

/// Packet data waiting for being received by the socket.
const PendingEntry = struct {
    /// Sender endpoint of the packet.
    remote: Endpoint,
    /// Payload of the packet.
    ///
    /// The data is copied from the RX buffer and owned by the socket.
    /// Receivers should free the buffer after consuming the data.
    data: []const u8,

    /// List head for linkling pending entries.
    _node: std.DoublyLinkedList.Node = .{},
};

const Socket = struct {
    /// State of socket.
    state: State,
    /// Local endpoint of the socket.
    ep: Endpoint,
    /// Default remote endpoint.
    remote: Endpoint = .empty,
    /// List of pending packets.
    pending_data: std.DoublyLinkedList,
    /// Wait queue to wake the receiver thread.
    cv: CondVar = .{},
    /// Event signaled to wake pollers when socket state has changed.
    ev: Event = .{},
    /// Lock to protect the socket state and pending data.
    lock: SpinLock = .{},

    const State = enum {
        ///
        free,
        /// Socket is open.
        open,
        ///
        closing,
    };

    /// Push the given UDP packet data to the socket's pending data list.
    ///
    /// Given `data` is copied and can be freed by the caller.
    fn push(self: *Socket, remote: Endpoint, data: []const u8) Allocator.Error!void {
        const allocator = urd.mem.bin;
        const entry = try allocator.create(PendingEntry);
        errdefer allocator.destroy(entry);

        // Copy packet data.
        const buf = try allocator.dupe(u8, data);
        errdefer allocator.free(buf);

        // Push the entry to the pending data list.
        {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);
            entry.* = .{
                .remote = remote,
                .data = buf,
            };
            self.pending_data.append(&entry._node);
        }

        // Wake a receiver thread.
        self.cv.signal();
        self.ev.wakeAll();
    }

    /// Free given pending entry data.
    fn free(_: *Socket, entry: *const PendingEntry) void {
        const allocator = urd.mem.bin;
        allocator.free(entry.data);
        allocator.destroy(entry);
    }
};

const SocketTable = struct {
    const Self = @This();

    /// Socket table.
    sockets: [max_sockets]Socket = @splat(.{
        .state = .free,
        .ep = .empty,
        .pending_data = .{},
    }),

    /// Lock to protect a socket table.
    lock: SpinLock = .{},

    /// Maximum number of sockets to be open at the same time.
    const max_sockets = 10;

    /// Find a free socket and open it.
    fn allocate(self: *Self) net.Error!*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        for (&self.sockets) |*s| {
            if (s.state == .free) {
                s.* = Socket{
                    .state = .open,
                    .ep = .empty,
                    .pending_data = .{},
                };
                return s;
            }
        } else return net.Error.OutOfMemory;
    }

    /// Release to close the given socket.
    fn release(self: *Self, sock: *Socket) void {
        _ = self.indexOf(sock);

        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        // Free pending data.
        const allocator = urd.mem.bin;
        var iter = sock.pending_data.first;
        while (iter) |node| : (iter = node.next) {
            const pending: *const PendingEntry = @fieldParentPtr("_node", node);
            allocator.free(pending.data);
        }

        // Wake pollers before the entry is reset.
        sock.ev.wakeAll();

        // Invalidate the socket entry.
        sock.* = .{
            .state = .free,
            .ep = .empty,
            .pending_data = .{},
        };

        // Wake all waiting threads.
        sock.cv.broadcast();
    }

    /// Get a socket by its descriptor.
    fn get(self: *Self, desc: usize) *Socket {
        rtt.expect(desc < self.sockets.len);
        return &self.sockets[desc];
    }

    /// Select the socket matching the given local endpoint.
    ///
    /// .any IP address matches any remote IP address.
    fn select(self: *Self, local: Endpoint) ?*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        for (&self.sockets) |*s| {
            if (s.state != .open) continue;
            if (s.ep.port != local.port) continue;
            if (s.ep.ip.eql(local.ip) or s.ep.ip.eql(.any) or local.ip.eql(.any)) {
                return s;
            }
        } else return null;
    }

    /// Get the index of the given socket in the table.
    fn indexOf(self: *Self, sock: *const Socket) usize {
        const index = (@intFromPtr(sock) - @intFromPtr(&self.sockets)) / @sizeOf(Socket);
        rtt.expect(index < self.sockets.len);
        return index;
    }
};

// =============================================================
// Data structures
// =============================================================

/// UDP port type.
const Port = u16;

/// UDP header as defined in RFC 768.
const Header = extern struct {
    /// Source port.
    src: Port,
    /// Destination port.
    dst: Port,
    /// Length of the UDP header and payload in bytes.
    length: u16,
    /// Checksum.
    checksum: u16,
};

/// Pseudo header used for checksum calculation.
const PseudoHeader = extern struct {
    /// Source IP address.
    src: IpAddr,
    /// Destination IP address.
    dst: IpAddr,
    /// Always zero.
    zero: u8 = 0,
    /// Protocol number.
    protocol: net.ip.Protocol,
    /// Length of the UDP header and payload in bytes.
    length: u16,
};

// =============================================================
// Debug
// =============================================================

/// debug print the given UDP packet.
fn print(data: []const u8, comptime logger: anytype) void {
    const io = net.util.WireReader(Header).new(data);

    logger("UDP: {d} -> {d}, length={d}, checksum={X:0>4}", .{
        io.read(.src),
        io.read(.dst),
        io.read(.length),
        io.read(.checksum),
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.udp);
const trace = urd.trace.scoped(.net, .udp);
const Allocator = std.mem.Allocator;
const common = @import("common");
const Range = common.Range;
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
const SpinLock = urd.sync.SpinLock;
const net = urd.net;
const IpAddr = net.ip.IpAddr;
