comptime {
    _ = @import("net/socket.zig");
    _ = @import("net/bind.zig");
    _ = @import("net/connect.zig");
    _ = @import("net/listen.zig");
    _ = @import("net/interrupt.zig");
    _ = @import("net/ioctl.zig");
    _ = @import("net/recvfrom.zig");
    _ = @import("net/sendrecv.zig");
    _ = @import("net/shutdown.zig");
    _ = @import("net/sockopt.zig");
    _ = @import("net/dns.zig");
}

/// Default gateway address for QEMU SLIRP networking.
pub const gateway_addr = std.mem.nativeToBig(u32, 0x0A000202);
/// String representation of the default gateway address for QEMU SLIRP networking.
pub const gateway_addr_str = "10.0.2.2";
/// Default gateway port for QEMU SLIRP networking.
pub const gateway_port: u16 = 18080;

/// Address of the fake DNS server started by the test harness.
pub const dns_addr = gateway_addr;
/// Port of the fake DNS server started by the test harness.
pub const dns_port: u16 = 5553;
/// Fixed IPv4 answer that the fake DNS server always returns.
pub const dns_answer_ip = [4]u8{ 93, 184, 216, 34 };

// =============================================================
// Helpers
// =============================================================

/// Loopback address in network byte order.
pub const loopback_addr = std.mem.nativeToBig(u32, 0x7F000001);

/// Create a new socket of the specified kind.
pub fn newSocket(kind: u32) !i32 {
    const fd = linux.socket(linux.AF.INET, kind, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd));
    return @intCast(fd);
}

/// Create a TCP socket listening on the loopback address.
pub fn listenOn(port: u16, kind: u32) !i32 {
    const fd = try newSocket(linux.SOCK.STREAM | kind);
    errdefer _ = linux.close(fd);

    const addr: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = loopback_addr,
    };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(
        fd,
        @ptrCast(&addr),
        @sizeOf(linux.sockaddr.in),
    )));
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(
        fd,
        4,
    )));

    return fd;
}

/// Connect a new TCP socket to the loopback address.
pub fn connectTo(port: u16) !i32 {
    const fd = try newSocket(linux.SOCK.STREAM);
    errdefer _ = linux.close(fd);

    const addr: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = loopback_addr,
    };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.connect(
        fd,
        @ptrCast(&addr),
        @sizeOf(linux.sockaddr.in),
    )));

    return fd;
}

/// Accept an incoming connection on the listening socket.
pub fn acceptOn(fd: i32) !i32 {
    const conn = linux.accept(fd, null, null);
    try testing.expectEqual(.SUCCESS, linux.errno(conn));
    return @intCast(conn);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
