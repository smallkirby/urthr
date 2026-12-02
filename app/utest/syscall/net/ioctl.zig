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

test "SIOCSIFADDR sets the address and resets the netmask" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);
    defer restoreLoopback(fd);

    try setAddr(fd, linux.SIOCSIFADDR, "lo", .{ 127, 0, 0, 2 });
    try expectAddr(fd, linux.SIOCGIFADDR, "lo", .{ 127, 0, 0, 2 });
    try expectAddr(fd, linux.SIOCGIFNETMASK, "lo", .{ 255, 0, 0, 0 });

    // The netmask follows the class of the new address.
    try setAddr(fd, linux.SIOCSIFADDR, "lo", .{ 172, 16, 0, 1 }); // class B
    try expectAddr(fd, linux.SIOCGIFNETMASK, "lo", .{ 255, 255, 0, 0 });
}

test "SIOCSIFADDR with 0.0.0.0 removes the address" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);
    defer restoreLoopback(fd);

    try setAddr(fd, linux.SIOCSIFADDR, "lo", .{ 0, 0, 0, 0 });

    var ifr = newIfReq("lo");
    try expectIoctl(.ADDRNOTAVAIL, fd, linux.SIOCGIFADDR, &ifr);
}

test "SIOCSIFNETMASK sets the netmask" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);
    defer restoreLoopback(fd);

    try setAddr(fd, linux.SIOCSIFNETMASK, "lo", .{ 255, 255, 0, 0 });
    try expectAddr(fd, linux.SIOCGIFNETMASK, "lo", .{ 255, 255, 0, 0 });
    try expectAddr(fd, linux.SIOCGIFADDR, "lo", .{ 127, 0, 0, 1 });
}

test "SIOCSIFNETMASK with a non-contiguous netmask fails with EINVAL" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var ifr = newAddrReq("lo", .{ 255, 0, 255, 0 });
    try expectIoctl(.INVAL, fd, linux.SIOCSIFNETMASK, &ifr);
}

test "SIOCSIFBRDADDR sets the broadcast address" {
    try utest.skipIfNetUnsupported();

    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    const orig = try getAddr(fd, linux.SIOCGIFBRDADDR, "eth0");
    defer setAddr(fd, linux.SIOCSIFBRDADDR, "eth0", @bitCast(orig)) catch unreachable;

    try setAddr(fd, linux.SIOCSIFBRDADDR, "eth0", .{ 10, 0, 2, 254 });
    try expectAddr(fd, linux.SIOCGIFBRDADDR, "eth0", .{ 10, 0, 2, 254 });
}

test "SIOCSIFFLAGS changes the state of the interface" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);
    defer setState(fd, true) catch unreachable;

    try setState(fd, false);
    var ifr = newIfReq("lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFFLAGS, &ifr);
    try testing.expectEqual(false, ifr.ifru.flags.UP);

    try setState(fd, true);
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFFLAGS, &ifr);
    try testing.expectEqual(true, ifr.ifru.flags.UP);
}

test "set requests with an unknown interface fail with ENODEV" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var ifr = newAddrReq("dne0", .{ 127, 0, 0, 2 });
    try expectIoctl(.NODEV, fd, linux.SIOCSIFADDR, &ifr);
    try expectIoctl(.NODEV, fd, linux.SIOCSIFFLAGS, &ifr);
}

test "SIOCADDRT adds a route and SIOCDELRT deletes it" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var rt = newRoute(.{ 192, 0, 2, 0 }, .{ 255, 255, 255, 0 }, null, "lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCADDRT, &rt);
    errdefer _ = linux.ioctl(fd, linux.SIOCDELRT, @intFromPtr(&rt));

    try expectIoctl(.EXIST, fd, linux.SIOCADDRT, &rt);
    try expectIoctl(.SUCCESS, fd, linux.SIOCDELRT, &rt);
    try expectIoctl(.SRCH, fd, linux.SIOCDELRT, &rt);
}

test "SIOCDELRT without the interface still can delete the route" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var rt = newRoute(.{ 192, 0, 2, 0 }, .{ 255, 255, 255, 0 }, null, "lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCADDRT, &rt);

    rt.dev = null;
    try expectIoctl(.SUCCESS, fd, linux.SIOCDELRT, &rt);
}

test "SIOCADDRT accepts an unspecified netmask as the default route" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var rt = newRoute(.{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, null, "lo");
    rt.genmask = std.mem.zeroes(linux.sockaddr.in);
    try expectIoctl(.SUCCESS, fd, linux.SIOCADDRT, &rt);
    try expectIoctl(.SUCCESS, fd, linux.SIOCDELRT, &rt);

    // Unspecified family with a non-zero value is invalid.
    rt.genmask.addr = 1;
    try expectIoctl(.AFNOSUPPORT, fd, linux.SIOCADDRT, &rt);
}

test "SIOCADDRT with a gateway outside the subnet fails with ENETUNREACH" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    var rt = newRoute(.{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 192, 0, 2, 1 }, "lo");
    try expectIoctl(.NETUNREACH, fd, linux.SIOCADDRT, &rt);
}

test "SIOCADDRT with invalid arguments fails" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    // Non-contiguous netmask.
    var rt = newRoute(.{ 192, 0, 2, 0 }, .{ 255, 0, 255, 0 }, null, "lo");
    try expectIoctl(.INVAL, fd, linux.SIOCADDRT, &rt);

    // The destination has host bits.
    rt = newRoute(.{ 192, 0, 2, 1 }, .{ 255, 255, 255, 0 }, null, "lo");
    try expectIoctl(.INVAL, fd, linux.SIOCADDRT, &rt);

    // Unknown interface.
    rt = newRoute(.{ 192, 0, 2, 0 }, .{ 255, 255, 255, 0 }, null, "dne0");
    try expectIoctl(.NODEV, fd, linux.SIOCADDRT, &rt);
}

test "without the privilege fails with EPERM" {
    const fd = try net.newSocket(linux.SOCK.DGRAM);
    defer _ = linux.close(fd);

    try testing.expectEqual(.SUCCESS, linux.errno(
        linux.setreuid(1000, 1000),
    ));

    var ifr = newAddrReq("lo", .{ 127, 0, 0, 2 });
    try expectIoctl(.PERM, fd, linux.SIOCSIFADDR, &ifr);
    try expectIoctl(.PERM, fd, linux.SIOCSIFFLAGS, &ifr);

    var rt = newRoute(.{ 192, 0, 2, 0 }, .{ 255, 255, 255, 0 }, null, "lo");
    try expectIoctl(.PERM, fd, linux.SIOCADDRT, &rt);
    try expectIoctl(.PERM, fd, linux.SIOCDELRT, &rt);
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

const RtEntry = extern struct {
    pad1: usize = 0,
    dst: linux.sockaddr.in,
    gateway: linux.sockaddr.in,
    genmask: linux.sockaddr.in,
    flags: u16,
    pad2: i16 = 0,
    pad3: usize = 0,
    pad4: usize = 0,
    metric: i16 = 0,
    dev: ?[*:0]const u8,
    mtu: usize = 0,
    window: usize = 0,
    irtt: u16 = 0,
};

// Flags for the route entry.
const rtf_up: u16 = 0x1;
const rtf_gateway: u16 = 0x2;

/// Construct a route entry.
fn newRoute(dst: [4]u8, mask: [4]u8, gateway: ?[4]u8, dev: [:0]const u8) RtEntry {
    return .{
        .dst = inet(dst),
        .gateway = inet(gateway orelse .{ 0, 0, 0, 0 }),
        .genmask = inet(mask),
        .flags = rtf_up | if (gateway != null) rtf_gateway else @as(u16, 0),
        .dev = dev.ptr,
    };
}

/// Convert an IPv4 address to socket address structure.
fn inet(addr: [4]u8) linux.sockaddr.in {
    return .{ .port = 0, .addr = @bitCast(addr) };
}

/// Construct a new `ifreq` with its name and IPv4 address filled.
fn newAddrReq(name: []const u8, addr: [4]u8) linux.ifreq {
    var ifr = newIfReq(name);
    const sin: *linux.sockaddr.in = @ptrCast(@alignCast(&ifr.ifru.addr));
    sin.* = inet(addr);
    return ifr;
}

/// Set the IPv4 address of the specified interface.
fn setAddr(fd: i32, request: u32, name: []const u8, addr: [4]u8) !void {
    var ifr = newAddrReq(name, addr);
    try expectIoctl(.SUCCESS, fd, request, &ifr);
}

/// Set the state of the loopback interface.
fn setState(fd: i32, up: bool) !void {
    var ifr = newIfReq("lo");
    try expectIoctl(.SUCCESS, fd, linux.SIOCGIFFLAGS, &ifr);
    ifr.ifru.flags.UP = up;
    try expectIoctl(.SUCCESS, fd, linux.SIOCSIFFLAGS, &ifr);
}

/// Restore the default configuration of the loopback interface.
fn restoreLoopback(fd: i32) void {
    setAddr(fd, linux.SIOCSIFADDR, "lo", .{ 127, 0, 0, 1 }) catch unreachable;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const net = utest.net;
