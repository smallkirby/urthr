//! Packet socket implementation.
//!
//! Implements `SocketFs.Backend`.
//!

/// L2 address of a packet.
pub const Address = struct {
    /// Index of the network device. Zero means any device.
    ifindex: usize = 0,
    /// EtherType of the packet.
    protocol: EtherType = no_protocol,
    /// Type of the network device.
    dev_type: ?Device.Type = null,
    /// Kind of the destination of the packet.
    pkttype: PacketType = .host,
    /// Hardware address.
    hwaddr: [Device.max_addr_len]u8 = @splat(0),
    /// Valid length of the HW address.
    hwaddr_len: u8 = 0,
};

/// Kind of the destination of a received packet.
pub const PacketType = enum {
    /// Destined to this host.
    host,
    /// Broadcast to all hosts.
    broadcast,
};

/// EtherType meaning no protocol.
///
/// Sockets with this protocol receive no packets.
const no_protocol: EtherType = @fromBackingInt(0);

/// Deliver a copy of the received L2 frame to all packet sockets.
///
/// `src` is the hardware address of the sender.
/// `data` is the payload without the L2 header.
pub fn input(dev: *const Device, protocol: EtherType, src: []const u8, pkttype: PacketType, data: []const u8) void {
    var from: Address = .{
        .ifindex = dev.index,
        .protocol = protocol,
        .dev_type = dev.dev_type,
        .pkttype = pkttype,
        .hwaddr_len = @intCast(@min(src.len, Device.max_addr_len)),
    };
    @memcpy(from.hwaddr[0..from.hwaddr_len], src[0..from.hwaddr_len]);

    for (&sockets) |*sock| {
        sock.push(from, data) catch {}; // drop on error
    }
}

// =============================================================
// Socket API
// =============================================================

/// Open a packet socket that receives packets of the given protocol.
pub fn open(protocol: EtherType) net.Error!usize {
    for (&sockets, 0..) |*sock, i| {
        const ie = sock.lock.lockDisableIrq();
        defer sock.lock.unlockRestoreIrq(ie);
        if (sock.state != .free) continue;

        sock.state = .open;
        sock.ifindex = 0;
        sock.protocol = protocol;
        return i;
    } else return net.Error.OutOfMemory;
}

/// Close the socket and discard the pending packets.
pub fn close(desc: usize) void {
    const sock = get(desc);

    var pending = blk: {
        const ie = sock.lock.lockDisableIrq();
        defer sock.lock.unlockRestoreIrq(ie);

        const pending = sock.pending;
        sock.state = .free;
        sock.pending = .{};
        break :blk pending;
    };
    sock.cv.broadcast();
    sock.ev.wakeAll();

    while (pending.popFirst()) |entry| {
        free(entry);
    }
}

/// Bind the socket to the device and the protocol.
///
/// If the specified protocol is `no_protocol`, the current protocol is kept.
pub fn bind(desc: usize, local: Address) net.Error!void {
    if (local.ifindex != 0 and net.findByIndex(local.ifindex) == null) {
        return net.Error.NotFound;
    }

    const sock = get(desc);
    const ie = sock.lock.lockDisableIrq();
    defer sock.lock.unlockRestoreIrq(ie);

    sock.ifindex = local.ifindex;
    if (local.protocol != no_protocol) {
        sock.protocol = local.protocol;
    }
}

/// Result of receiving a packet.
pub const RecvResult = struct {
    /// Number of bytes copied to the buffer.
    len: usize,
    /// Address the packet came from.
    from: Address,
};

/// Receive a packet from a packet socket.
///
/// If the buffer is smaller than the packet, the rest of the packet is discarded.
pub fn receive(desc: usize, buf: []u8, nonblock: bool) net.Error!RecvResult {
    const sock = get(desc);

    const entry: *const Pending = while (true) {
        const ie = sock.lock.lockDisableIrq();
        defer sock.lock.unlockRestoreIrq(ie);

        if (sock.pending.popFirst()) |entry| {
            break entry;
        }
        if (nonblock) {
            return net.Error.WouldBlock;
        }
        sock.cv.wait(&sock.lock, .interruptible) catch {
            return net.Error.Interrupted;
        };
    };
    defer free(entry);

    const len = @min(buf.len, entry.data.len);
    @memcpy(buf[0..len], entry.data[0..len]);

    return .{ .len = len, .from = entry.from };
}

/// Send a packet to the L2 destination.
///
/// Once the packet is sent, it's ensured that all of the data has been queued for transmission.
pub fn send(desc: usize, data: []const u8, dest: Address) net.Error!void {
    rtt.expectEqual(.open, get(desc).state);

    const dev = net.findByIndex(dest.ifindex) orelse {
        return net.Error.NotFound;
    };
    if (!dev.flags.up) {
        return net.Error.Unavailable;
    }
    if (data.len > dev.mtu) {
        return net.Error.InvalidPacket;
    }
    if (dest.hwaddr_len < dev.addr_len) {
        return net.Error.InvalidAddress;
    }

    var buf = try NetBuffer.init(data.len, urd.mem.bin);
    errdefer buf.deinit();
    @memcpy(try buf.append(data.len), data);

    net.enqueueTx(
        dev,
        dest.hwaddr[0..dev.addr_len],
        dest.protocol.into(),
        buf,
    );
}

/// Get the address the socket is bound to.
pub fn getLocal(desc: usize) Address {
    const sock = get(desc);

    var local: Address = blk: {
        const ie = sock.lock.lockDisableIrq();
        defer sock.lock.unlockRestoreIrq(ie);
        break :blk .{
            .ifindex = sock.ifindex,
            .protocol = sock.protocol,
        };
    };

    if (net.findByIndex(local.ifindex)) |dev| {
        const addr = dev.getAddr();
        local.dev_type = dev.dev_type;
        local.hwaddr_len = @intCast(addr.len);
        @memcpy(local.hwaddr[0..local.hwaddr_len], addr[0..local.hwaddr_len]);
    }

    return local;
}

/// Check if the socket has a pending packet.
pub fn hasPending(desc: usize) bool {
    const sock = get(desc);
    const ie = sock.lock.lockDisableIrq();
    defer sock.lock.unlockRestoreIrq(ie);

    return !sock.pending.isEmpty();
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

/// Read bytes from a packet socket, reporting the source address.
fn sockRead(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    const result = receive(desc, buf, nonblock) catch |err| return switch (err) {
        net.Error.WouldBlock => fs.Error.WouldBlock,
        net.Error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.Unsupported,
    };
    return .{
        .len = result.len,
        .from = .{ .packet = result.from },
    };
}

/// Sends a packet to the destination.
fn sockWrite(desc: usize, buf: []const u8, dest: ?fs.SocketFs.Endpoint, _: bool) fs.Error!usize {
    const addr = if (dest) |d| switch (d) {
        .packet => |addr| addr,
        else => return fs.Error.InvalidArgument,
    } else return fs.Error.InvalidArgument;

    send(desc, buf, addr) catch |err| return switch (err) {
        net.Error.NotFound => fs.Error.NotFound,
        net.Error.Unavailable => fs.Error.NetworkDown,
        net.Error.InvalidPacket => fs.Error.MessageTooLong,
        net.Error.OutOfMemory => fs.Error.OutOfMemory,
        else => fs.Error.InvalidArgument,
    };
    return buf.len;
}

/// Polls a packet socket for readability and writability.
fn sockPoll(desc: usize) fs.PollResult {
    return .{
        .events = .{
            .in = hasPending(desc),
            .out = true,
        },
        .wait = &get(desc).ev,
    };
}

/// Close a packet socket.
fn sockClose(desc: usize) void {
    close(desc);
}

/// Half-close of a packet socket is not supported.
fn sockShutdown(_: usize, _: fs.SocketFs.ShutdownOption) fs.Error!void {
    return fs.Error.Unsupported;
}

/// Packet sockets are released by close.
fn sockRelease(_: usize) void {}

/// Packet sockets do not support connect.
fn sockConnect(_: usize, _: fs.SocketFs.Endpoint, _: bool) fs.Error!void {
    return fs.Error.Unsupported;
}

/// Bind a packet socket to the specified endpoint.
fn sockBind(desc: usize, ep: fs.SocketFs.Endpoint) fs.Error!void {
    const addr = switch (ep) {
        .packet => |addr| addr,
        else => return fs.Error.InvalidArgument,
    };
    bind(desc, addr) catch |err| return switch (err) {
        net.Error.NotFound => fs.Error.NoDevice,
        else => fs.Error.InvalidArgument,
    };
}

/// Listening on a packet socket is not supported.
fn sockListen(_: usize, _: u32) fs.Error!void {
    return fs.Error.Unsupported;
}

/// Accepting on a packet socket is not supported.
fn sockAccept(_: usize, _: bool) fs.Error!usize {
    return fs.Error.Unsupported;
}

/// Get the local endpoint of a packet socket.
///
/// Fetching remote endpoint information is not supported.
fn sockGetEndpoint(desc: usize, host: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    return switch (host) {
        .local => .{ .packet = getLocal(desc) },
        .remote => fs.Error.Unsupported,
    };
}

// =============================================================
// Internals

/// Maximum number of sockets to be open at the same time.
const max_sockets = 32;
/// Maximum number of packets waiting to be received per socket.
const max_pending = 64;

/// Socket table.
var sockets: [max_sockets]Socket = @splat(.{});

/// Packet waiting to be received.
const Pending = struct {
    /// Address the packet came from.
    from: Address,
    /// Copy of the packet data.
    data: []const u8,

    /// List head for linking pending entries.
    _head: List.Head = .{},
    /// List type.
    const List = common.typing.InlineDoublyLinkedList(Pending, "_head");
};

/// Packet socket.
const Socket = struct {
    /// State of the socket.
    state: State = .free,
    /// Index of the bound device. Zero means any device.
    ifindex: usize = 0,
    /// EtherType of the packets to receive.
    protocol: EtherType = no_protocol,
    /// Packets waiting to be received.
    pending: Pending.List = .{},

    /// Wait queue for the receivers.
    cv: CondVar = .{},
    /// Event signaled to wake pollers when a socket state changes.
    ev: Event = .{},
    /// Lock protecting the socket.
    lock: SpinLock = .{},

    const State = enum {
        /// Not in use.
        free,
        /// Socket is open.
        open,
    };

    /// Queue a copy of the packet if this socket accepts it.
    ///
    /// The packet is dropped on error.
    pub fn push(self: *Socket, from: Address, data: []const u8) !void {
        {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);
            if (!self.accepts(from)) return;
        }

        const allocator = urd.mem.bin;
        const entry = try allocator.create(Pending);
        errdefer allocator.destroy(entry);
        const copy = try allocator.dupe(u8, data);
        entry.* = .{ .from = from, .data = copy };

        // The socket can be changed while allocating.
        const queued = blk: {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);

            if (!self.accepts(from) or self.pending.len >= max_pending) {
                break :blk false;
            }
            self.pending.append(entry);
            break :blk true;
        };
        if (!queued) {
            free(entry);
            return;
        }

        self.cv.signal();
        self.ev.wakeAll();
    }

    /// Check if the socket accepts the packet.
    ///
    /// Caller must hold the lock.
    fn accepts(self: *const Socket, from: Address) bool {
        return self.state == .open and
            self.protocol != no_protocol and
            self.protocol == from.protocol and
            (self.ifindex == 0 or self.ifindex == from.ifindex);
    }
};

/// Get the socket of the descriptor.
fn get(desc: usize) *Socket {
    rtt.expect(desc < sockets.len);
    return &sockets[desc];
}

/// Free the pending packet entry.
fn free(entry: *const Pending) void {
    const allocator = urd.mem.bin;
    allocator.free(entry.data);
    allocator.destroy(entry);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
const SpinLock = urd.sync.SpinLock;
const net = urd.net;
const Device = net.Device;
const NetBuffer = net.NetBuffer;
const EtherType = net.ether.EtherType;
