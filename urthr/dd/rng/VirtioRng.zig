//! Virtio Random Number Generator.

const Self = @This();

pub const Error = error{
    /// Given MMIO region is not a valid virtio RNG device.
    InvalidDevice,
    /// Device operation error.
    DeviceError,
    /// Memory allocation failed.
    OutOfMemory,
};

/// Virtio device instance.
dev: virtio.Device,

/// Index of the request queue.
const queue_index = 0;

/// Initialize a virtio RNG device.
pub fn init(dev: virtio.Device, dma: DmaAllocator) Error!Self {
    // Setup the request queue.
    dev.setupQueue(queue_index, dma) catch |err| return switch (err) {
        virtio.Error.OutOfMemory => Error.OutOfMemory,
        else => Error.DeviceError,
    };

    // Complete device initialization.
    dev.finishInit();

    return .{ .dev = dev };
}

/// Read random data from the device into the given buffer.
///
/// This function does not guarantee to fill the entire buffer.
/// Returns a slice to the buffer containing the random data.
pub fn read(self: *Self, buf: []u8, allocator: PageAllocator) Error![]u8 {
    const size = buf.len;
    const dev = self.dev;

    // Enqueue the request.
    const vq = dev.getQueue(queue_index) orelse return Error.DeviceError;
    const out = allocator.allocBytesV(size) catch |err| return switch (err) {
        PageAllocator.Error.InvalidArgument => Error.DeviceError,
        PageAllocator.Error.OutOfMemory => Error.OutOfMemory,
    };
    defer allocator.freeBytesV(out);

    // Send request.
    const requests = [_]virtio.Buffer{
        .{
            .addr = @intFromPtr(allocator.translateP(out).ptr),
            .len = @intCast(size),
            .write = true,
        },
    };
    _ = vq.addBuf(&requests) catch return Error.DeviceError;

    // Notify the device.
    self.dev.notifyQueue(queue_index);

    // Wait for completion.
    var timer = arch.timer.createTimer();
    timer.start(.ms(500));
    const written = while (true) {
        if (vq.getUsed()) |used| break @min(used[1], size);
        if (timer.expired()) @panic("virtio RNG read timed out");
        std.atomic.spinLoopHint();
    };

    @memcpy(buf[0..written], out[0..written]);
    return buf[0..written];
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const PageAllocator = common.mem.PageAllocator;
const DmaAllocator = common.mem.DmaAllocator;
const arch = @import("arch").impl;
const dd = @import("dd");
const virtio = dd.virtio;
