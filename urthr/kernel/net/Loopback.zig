//! Loopback device.

const Self = @This();

/// Maximum Transmission Unit.
const mtu = std.math.maxInt(u16);

const vtable = Device.Vtable{
    .open = openImpl,
    .transmit = transmitImpl,
};

/// Queue of the packets waiting to be looped back.
var queue: TxQueue = .{};

/// Create a new loopback device.
pub fn new(allocator: Allocator) net.Error!*Device {
    const device = try allocator.create(Device);
    errdefer allocator.destroy(device);

    const flags = Device.Flag{
        .up = true,
    };

    device.* = .{
        .ctx = &.{},
        .vtable = vtable,
        .mtu = mtu,
        .flags = flags,
        .dev_type = .loopback,
        .addr = undefined,
        .addr_len = 0,
        .broadcast = undefined,
    };

    return device;
}

fn openImpl(_: *Device) net.Error!void {
    _ = urd.task.kspawn("net-lo", worker, .{}) catch {
        return net.Error.Unavailable;
    };
}

/// Transmit the given data to the device.
///
/// The packet is looped back to the input path without any L2 framing.
/// If the queue is full, the packet is dropped.
fn transmitImpl(dev: *Device, prot: Protocol, buf: *NetBuffer) net.Error!void {
    const data = buf.data();
    var copy = try NetBuffer.init(data.len, urd.mem.bin);
    errdefer copy.deinit();
    @memcpy(try copy.append(data.len), data);

    queue.tryEnqueue(.{
        .device = dev,
        .dest = undefined,
        .dest_len = 0,
        .protocol = prot,
        .buf = copy,
    }) catch {
        log.debug("Queue is full, dropping a packet.", .{});
        copy.deinit();
    };
}

/// Worker thread to process the looped back packets.
fn worker() void {
    while (true) {
        var pkt = queue.dequeue();
        defer pkt.buf.deinit();

        net.handleInput(
            pkt.device,
            pkt.protocol,
            pkt.buf.data(),
        ) catch |err| {
            log.warn("Failed to process a looped back packet: {t}", .{err});
        };
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.loopback);
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const net = urd.net;
const Protocol = net.Protocol;
const NetBuffer = net.NetBuffer;
const Device = @import("Device.zig");
const TxQueue = @import("queue.zig").TxQueue;
