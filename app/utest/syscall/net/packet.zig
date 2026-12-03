//! Tests AF_PACKET sockets.
//!

test "receives IPv4 packets arriving at the interface" {
    try utest.skipIfNetUnsupported();

    const eth = try net.getInterface("eth0");
    const pfd = try newPacketSocket(0);
    defer _ = linux.close(pfd);
    try bindTo(pfd, eth.index);

    // Send a DNS query from a UDP socket and wait for the response on the packet socket.
    const ufd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(ufd);
    const dest = inet(net.dns_addr, net.dns_port);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.sendto(ufd, &dns_query, dns_query.len, 0, @ptrCast(&dest), @sizeOf(linux.sockaddr.in)),
    ));
    const local_port = try getLocalPort(ufd);

    // Receive packets on the packet socket.
    var buf: [1500]u8 = undefined;
    var from: linux.sockaddr.ll = undefined;
    while (true) {
        const pkt = try recvPacket(pfd, &buf, &from);
        const udp = parseUdp(pkt) orelse continue;
        if (udp.src_port == net.dns_port and udp.dst_port == local_port) {
            break;
        }
    }

    try testing.expectEqual(linux.AF.PACKET, from.family);
    try testing.expectEqual(eth_p_ip, from.protocol);
    try testing.expectEqual(eth.index, from.ifindex);
    try testing.expectEqual(net.arphrd_ether, from.hatype);
    try testing.expectEqual(linux.PACKET.HOST, from.pkttype);
    try testing.expectEqual(6, from.halen);
}

test "sendto transmits a datagram with the given link-layer destination" {
    try utest.skipIfNetUnsupported();

    const eth = try net.getInterface("eth0");
    const pfd = try newPacketSocket(eth_p_ip);
    defer _ = linux.close(pfd);

    // Bind a UDP socket.
    const ufd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(ufd);
    const local = inet(eth.addr, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.bind(ufd, @ptrCast(&local), @sizeOf(linux.sockaddr.in)),
    ));
    const local_port = try getLocalPort(ufd);

    // Send the UDP datagram through the packet socket.
    var buf: [64]u8 = undefined;
    const pkt = buildUdp(
        &buf,
        eth.addr,
        local_port,
        net.dns_addr,
        net.dns_port,
        &dns_query,
    );
    const dest = linkAddr(eth.index, &broadcast_mac);
    const sent = linux.sendto(pfd, pkt.ptr, pkt.len, 0, @ptrCast(&dest), @sizeOf(linux.sockaddr.ll));
    try testing.expectEqual(.SUCCESS, linux.errno(sent));
    try testing.expectEqual(pkt.len, sent);

    // Receive on the UDP socket.
    try waitReadable(ufd);
    var resp: [256]u8 = undefined;
    const got = linux.recvfrom(ufd, &resp, resp.len, 0, null, null);
    try testing.expectEqual(.SUCCESS, linux.errno(got));
    try testing.expectEqualSlices(u8, &net.dns_answer_ip, resp[got - 4 .. got]);
}

test "getsockname reports the bound interface" {
    const fd = try newPacketSocket(eth_p_ip);
    defer _ = linux.close(fd);
    try bindTo(fd, loopback_index);

    var addr: linux.sockaddr.ll = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.ll);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.getsockname(fd, @ptrCast(&addr), &len),
    ));
    try testing.expectEqual(@sizeOf(linux.sockaddr.ll), len);
    try testing.expectEqual(linux.AF.PACKET, addr.family);
    try testing.expectEqual(eth_p_ip, addr.protocol);
    try testing.expectEqual(loopback_index, addr.ifindex);
    try testing.expectEqual(net.arphrd_loopback, addr.hatype);
    try testing.expectEqual(0, addr.halen);
}

test "recvfrom on a non-blocking socket fails with EAGAIN when no packet is pending" {
    const fd = linux.socket(linux.AF.PACKET, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));

    var buf: [16]u8 = undefined;
    try testing.expectEqual(.AGAIN, linux.errno(
        linux.recvfrom(@intCast(fd), &buf, buf.len, 0, null, null),
    ));
}

test "with an unsupported type fails with ESOCKTNOSUPPORT" {
    const fd = linux.socket(linux.AF.PACKET, linux.SOCK.STREAM, eth_p_ip);
    try testing.expectEqual(.SOCKTNOSUPPORT, linux.errno(fd));
}

test "without the privilege fails with EPERM" {
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.setreuid(1000, 1000),
    ));

    const fd = linux.socket(linux.AF.PACKET, linux.SOCK.DGRAM, eth_p_ip);
    try testing.expectEqual(.PERM, linux.errno(fd));
}

test "bind with invalid arguments fails" {
    const fd = try newPacketSocket(eth_p_ip);
    defer _ = linux.close(fd);

    // Unknown interface.
    var addr = linkAddr(1000, &.{});
    try testing.expectEqual(.NODEV, linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.ll))));

    // Too short address.
    addr = linkAddr(loopback_index, &.{});
    try testing.expectEqual(.INVAL, linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))));

    // Address of another family.
    const in = inet(0, 0);
    try testing.expectEqual(.INVAL, linux.errno(linux.bind(fd, @ptrCast(&in), @sizeOf(linux.sockaddr.in))));
}

test "sendto with invalid arguments fails" {
    try utest.skipIfNetUnsupported();

    const eth = try net.getInterface("eth0");
    const fd = try newPacketSocket(eth_p_ip);
    defer _ = linux.close(fd);

    var buf: [1501]u8 = @splat(0);

    // No interface.
    var dest = linkAddr(0, &broadcast_mac);
    try expectSendTo(.NXIO, fd, buf[0..64], &dest);

    // Larger than the MTU.
    dest = linkAddr(eth.index, &broadcast_mac);
    try expectSendTo(.MSGSIZE, fd, &buf, &dest);

    // Too short hardware address.
    dest = linkAddr(eth.index, &.{ 0xFF, 0xFF });
    try expectSendTo(.INVAL, fd, buf[0..64], &dest);
}

test "sendto on a down interface fails with ENETDOWN" {
    const fd = try newPacketSocket(eth_p_ip);
    defer _ = linux.close(fd);

    try net.setInterfaceState(fd, "lo", false);
    defer net.setInterfaceState(fd, "lo", true) catch {};

    var buf: [64]u8 = @splat(0);
    const dest = linkAddr(loopback_index, &.{});
    try expectSendTo(.NETDOWN, fd, &buf, &dest);
}

// =============================================================
// Helpers

/// Index of "lo" interface.
const loopback_index = 1;
/// MAC address for broadcast.
const broadcast_mac = [6]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
/// EtherType for IPv4 in network byte order.
const eth_p_ip = std.mem.nativeToBig(u16, linux.ETH.P.IP);

/// Meaningless query to the fake DNS server.
const dns_query = [_]u8{ 0xAB, 0xCD };

/// Create a packet socket receiving the given protocol.
fn newPacketSocket(protocol: u16) !i32 {
    const fd = linux.socket(linux.AF.PACKET, linux.SOCK.DGRAM, protocol);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    return @intCast(fd);
}

/// Bind the packet socket to the interface to receive IPv4 packets.
fn bindTo(fd: i32, ifindex: i32) !void {
    const addr = linkAddr(ifindex, &.{});
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.ll)),
    ));
}

/// Construct `sockaddr.ll`.
fn linkAddr(ifindex: i32, hwaddr: []const u8) linux.sockaddr.ll {
    var addr = std.mem.zeroes(linux.sockaddr.ll);
    addr.family = linux.AF.PACKET;
    addr.protocol = eth_p_ip;
    addr.ifindex = ifindex;
    addr.halen = @intCast(hwaddr.len);
    @memcpy(addr.addr[0..hwaddr.len], hwaddr);
    return addr;
}

/// Construct `sockaddr.in` for the given IPv4 address and port.
fn inet(addr: u32, port: u16) linux.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = addr,
    };
}

/// Perform `sendto` and expect the given result.
fn expectSendTo(expected: linux.E, fd: i32, data: []const u8, dest: *const linux.sockaddr.ll) !void {
    try testing.expectEqual(expected, linux.errno(
        linux.sendto(fd, data.ptr, data.len, 0, @ptrCast(dest), @sizeOf(linux.sockaddr.ll)),
    ));
}

/// Receive a packet from the packet socket.
fn recvPacket(fd: i32, buf: []u8, from: *linux.sockaddr.ll) ![]u8 {
    try waitReadable(fd);

    var len: linux.socklen_t = @sizeOf(linux.sockaddr.ll);
    const got = linux.recvfrom(fd, buf.ptr, buf.len, 0, @ptrCast(from), &len);
    try testing.expectEqual(.SUCCESS, linux.errno(got));
    try testing.expectEqual(@sizeOf(linux.sockaddr.ll), len);
    return buf[0..got];
}

/// Wait until the socket becomes readable.
fn waitReadable(fd: i32) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    var timeout: linux.timespec = .{ .sec = 2, .nsec = 0 };
    const ret = linux.ppoll(&fds, fds.len, &timeout, null);
    try testing.expectEqual(.SUCCESS, linux.errno(ret));
    try testing.expectEqual(1, ret);
}

/// Get the local port of the socket in host byte order.
fn getLocalPort(fd: i32) !u16 {
    var addr: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.getsockname(fd, @ptrCast(&addr), &len),
    ));
    return std.mem.bigToNative(u16, addr.port);
}

/// UDP source and destination port pair.
const UdpPorts = struct {
    src_port: u16,
    dst_port: u16,
};

/// IPv4 header without options.
const Ipv4Header = extern struct {
    ver_ihl: u8, // Version and header length in 4-bit units.
    tos: u8 = 0,
    total_len: u16,
    id: u16 = 0,
    frag: u16 = 0,
    ttl: u8,
    protocol: u8,
    checksum: u16 = 0,
    src: u32,
    dst: u32,
};

/// UDP header.
const UdpHeader = extern struct {
    src_port: u16,
    dst_port: u16,
    len: u16,
    checksum: u16 = 0,
};

/// Parse the UDP datagram to get the ports of the UDP datagram in the IPv4 packet.
fn parseUdp(pkt: []const u8) ?UdpPorts {
    if (pkt.len < @sizeOf(Ipv4Header)) {
        return null;
    }

    const ip = std.mem.bytesToValue(Ipv4Header, pkt[0..@sizeOf(Ipv4Header)]);
    if (ip.ver_ihl >> 4 != 4 or ip.protocol != linux.IPPROTO.UDP) {
        return null;
    }

    const hlen = @as(usize, ip.ver_ihl & 0xF) * 4;
    if (hlen < @sizeOf(Ipv4Header) or pkt.len < hlen + @sizeOf(UdpHeader)) {
        return null;
    }

    const udp = std.mem.bytesToValue(UdpHeader, pkt[hlen..][0..@sizeOf(UdpHeader)]);
    return .{
        .src_port = std.mem.bigToNative(u16, udp.src_port),
        .dst_port = std.mem.bigToNative(u16, udp.dst_port),
    };
}

/// Construct an IPv4 packet carrying the UDP datagram.
///
/// Addresses are in network byte order, and ports are in host byte order.
fn buildUdp(buf: []u8, src: u32, src_port: u16, dst: u32, dst_port: u16, payload: []const u8) []u8 {
    const udp_len = @sizeOf(UdpHeader) + payload.len;
    const total = @sizeOf(Ipv4Header) + udp_len;

    var ip: Ipv4Header = .{
        .ver_ihl = 0x40 | @sizeOf(Ipv4Header) / 4,
        .total_len = std.mem.nativeToBig(u16, @intCast(total)),
        .ttl = 64,
        .protocol = linux.IPPROTO.UDP,
        .src = src,
        .dst = dst,
    };
    ip.checksum = std.mem.nativeToBig(u16, checksum(std.mem.asBytes(&ip)));

    const udp: UdpHeader = .{
        .src_port = std.mem.nativeToBig(u16, src_port),
        .dst_port = std.mem.nativeToBig(u16, dst_port),
        .len = std.mem.nativeToBig(u16, @intCast(udp_len)),
        // UDP checksum is optional for IPv4.
    };

    const pkt = buf[0..total];
    @memcpy(pkt[0..@sizeOf(Ipv4Header)], std.mem.asBytes(&ip));
    @memcpy(pkt[@sizeOf(Ipv4Header)..][0..@sizeOf(UdpHeader)], std.mem.asBytes(&udp));
    @memcpy(pkt[@sizeOf(Ipv4Header) + @sizeOf(UdpHeader) ..], payload);

    return pkt;
}

/// Internet checksum of the even-length data.
fn checksum(data: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 2) {
        sum += std.mem.readInt(u16, data[i..][0..2], .big);
    }
    while (sum > 0xFFFF) sum = (sum & 0xFFFF) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const net = utest.net;
