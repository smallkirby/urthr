test "SIOCGIFINDEX and SIOCGIFNAME convert between name and index" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var ifr = newIfReq("lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFINDEX, &ifr);
    try testing.expectEqual(1, ifr.ifru.ivalue);

    @memset(&ifr.ifrn.name, 0);
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFNAME, &ifr);
    try testing.expectEqualStrings("lo", std.mem.sliceTo(&ifr.ifrn.name, 0));
}

test "reports the loopback interface" {
    const fd = try net.newSocket(linux.SOCK.STREAM);
    defer _ = linux.close(fd);

    var ifr = newIfReq("lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFFLAGS, &ifr);
    try testing.expectEqual(true, ifr.ifru.flags.UP);
    try testing.expectEqual(true, ifr.ifru.flags.RUNNING);
    try testing.expectEqual(true, ifr.ifru.flags.LOOPBACK);
    try testing.expectEqual(false, ifr.ifru.flags.BROADCAST);

    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFHWADDR, &ifr);
    try testing.expectEqual(arphrd_loopback, ifr.ifru.hwaddr.family);
    try testing.expectEqualSlices(u8, &@as([6]u8, @splat(0)), ifr.ifru.hwaddr.data[0..6]);

    try expectAddr(fd, linux.SIOCGIFADDR, "lo", .{ 127, 0, 0, 1 });
    try expectAddr(fd, linux.SIOCGIFNETMASK, "lo", .{ 255, 0, 0, 0 });

    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFMTU, &ifr);
    try testing.expect(ifr.ifru.mtu >= 65535);
}

test "reports the ethernet interface" {
    try utest.skipIfNetUnsupported();

    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var ifr = newIfReq("eth0");
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFINDEX, &ifr);
    try testing.expect(ifr.ifru.ivalue > 1); // first one is loopback

    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFFLAGS, &ifr);
    try testing.expectEqual(true, ifr.ifru.flags.UP);
    try testing.expectEqual(true, ifr.ifru.flags.RUNNING);
    try testing.expectEqual(true, ifr.ifru.flags.BROADCAST);
    try testing.expectEqual(false, ifr.ifru.flags.LOOPBACK);

    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFHWADDR, &ifr);
    try testing.expectEqual(arphrd_ether, ifr.ifru.hwaddr.family);
    try testing.expect(!std.mem.allEqual(u8, ifr.ifru.hwaddr.data[0..6], 0));

    // The addresses are assigned by DHCP, so check the relations among them.
    const addr = try getAddr(fd, linux.SIOCGIFADDR, "eth0");
    const mask = try getAddr(fd, linux.SIOCGIFNETMASK, "eth0");
    const brd = try getAddr(fd, linux.SIOCGIFBRDADDR, "eth0");
    const host_bits = ~std.mem.bigToNative(u32, mask);
    try testing.expect(addr != 0); // address must not be zero
    try testing.expect(mask != 0); // netmask must not be zero
    try testing.expectEqual(0, host_bits & (host_bits +% 1)); // netmask must be contiguous
    try testing.expectEqual(addr | ~mask, brd); // broadcast address

    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFMTU, &ifr);
    try testing.expectEqual(1500, ifr.ifru.mtu);
}

test "SIOCGIFCONF lists the interfaces" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    // Query the required length.
    var conf: IfConf = .{ .len = 0, .buf = null };
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFCONF, &conf);
    const required = conf.len;
    try testing.expect(required >= @sizeOf(linux.ifreq));

    // Enumerate interfaces.
    var reqs: [8]linux.ifreq = undefined;
    conf = .{ .len = @sizeOf(@TypeOf(reqs)), .buf = &reqs };
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFCONF, &conf);
    try testing.expectEqual(required, conf.len);
    try testing.expectEqualStrings("lo", std.mem.sliceTo(&reqs[0].ifrn.name, 0));

    // Buffer too small for an entry is left unused.
    conf = .{ .len = @sizeOf(linux.ifreq) - 1, .buf = &reqs };
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFCONF, &conf);
    try testing.expectEqual(0, conf.len);
}

test "with an unknown interface fails with ENODEV" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var ifr = newIfReq("dne0");
    try expectIoctl(.NODEV, fd, linux.SIOCGIFINDEX, &ifr);
    try expectIoctl(.NODEV, fd, linux.SIOCGIFFLAGS, &ifr);

    ifr.ifru.ivalue = 1000;
    try expectIoctl(.NODEV, fd, linux.SIOCGIFNAME, &ifr);
}

test "with an invalid pointer fails with EFAULT" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    try testing.expectEqual(.FAULT, linux.errno(
        linux.ioctl(fd, linux.SIOCGIFINDEX, 0),
    ));
    try testing.expectEqual(.FAULT, linux.errno(
        linux.ioctl(fd, linux.SIOCGIFCONF, 0),
    ));
}

// =============================================================
// Helpers

const arphrd_ether = 1;
const arphrd_loopback = 772;

const IfConf = extern struct {
    len: i32,
    buf: ?[*]linux.ifreq,
};

/// Construct a new `ifreq` with its name filled.
fn newIfReq(name: []const u8) linux.ifreq {
    var ifr = std.mem.zeroes(linux.ifreq);
    @memcpy(ifr.ifrn.name[0..name.len], name);
    return ifr;
}

/// Issue ioctl and expect the given result.
fn expectIoctl(expected: linux.E, fd: i32, request: u32, arg: anytype) !void {
    try testing.expectEqual(expected, linux.errno(
        linux.ioctl(fd, request, @intFromPtr(arg)),
    ));
}

/// Expect the given IPv4 address for the specified interface.
fn expectAddr(fd: i32, request: u32, name: []const u8, expected: [4]u8) !void {
    try testing.expectEqual(
        @as(u32, @bitCast(expected)),
        try getAddr(fd, request, name),
    );
}

/// Get the IPv4 address of the specified interface in network byte order.
fn getAddr(fd: i32, request: u32, name: []const u8) !u32 {
    var ifr = newIfReq(name);
    try expectIoctl(.SUCCESS, fd, request, &ifr);

    const addr: *const linux.sockaddr.in = @ptrCast(@alignCast(&ifr.ifru.addr));
    try testing.expectEqual(linux.AF.INET, addr.family);
    return addr.addr;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const net = utest.net;
