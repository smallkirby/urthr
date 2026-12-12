//! Common library code that can be used in every module.

pub const bits = @import("common/bits.zig");
pub const block = @import("common/block.zig");
pub const input_codes = @import("common/input_codes.zig");
pub const io = @import("common/io.zig");
pub const log_buffer = @import("common/log_buffer.zig");
pub const mem = @import("common/mem.zig");
pub const pcpu = @import("common/pcpu.zig");
pub const perf = @import("common/perf.zig");
pub const regex = @import("common/regex.zig");
pub const ring = @import("common/ring.zig");
pub const rtt = @import("common/rtt.zig");
pub const typing = @import("common/typing.zig");
pub const util = @import("common/util.zig");

pub const Console = @import("common/Console.zig");
pub const FbConsole = @import("common/FbConsole.zig");
pub const Framebuffer = @import("common/Framebuffer.zig");
pub const RbTree = @import("common/RbTree.zig").RbTree;
pub const Timer = @import("common/Timer.zig");
pub const UnsafeWriter = @import("common/UnsafeWriter.zig");

/// Units definition.
pub const units = struct {
    pub const kib = 1024;
    pub const mib = kib * 1024;
    pub const gib = mib * 1024;

    /// Convert bytes to KiB.
    pub fn toKib(bytes: usize) usize {
        return bytes / kib;
    }

    /// Convert bytes to MiB.
    pub fn toMib(bytes: usize) usize {
        return bytes / mib;
    }

    /// Convert bytes to GiB.
    pub fn toGib(bytes: usize) usize {
        return bytes / gib;
    }

    /// Convert bytes to KB.
    pub fn toKb(bytes: usize) usize {
        return bytes / 1000;
    }

    /// Convert bytes to MB.
    pub fn toMb(bytes: usize) usize {
        return bytes / 1_000_000;
    }

    /// Convert bytes to GB.
    pub fn toGb(bytes: usize) usize {
        return bytes / 1_000_000_000;
    }
};

/// Range structure.
pub const Range = struct {
    /// Start address (inclusive).
    start: usize,
    /// End address (exclusive).
    end: usize,

    /// Size of the range.
    pub fn size(self: Range) usize {
        return self.end - self.start;
    }

    /// Check if the given address is contained in the range.
    pub fn contains(self: Range, addr: usize) bool {
        return self.start <= addr and addr < self.end;
    }
};

/// Get a value type paired with its physical address.
pub fn Pair(T: type) type {
    return struct {
        /// Inner value.
        value: T,
        /// Physical address of the value.
        phys: usize,

        pub fn new(value: T, phys: usize) Pair(T) {
            return .{
                .value = value,
                .phys = phys,
            };
        }
    };
}

/// Compile-time assertion.
pub fn comptimeAssert(comptime condition: bool, comptime message: ?[]const u8) void {
    if (!condition) {
        if (message) |msg| {
            @compileError(msg);
        } else {
            @compileError("comptime assertion failed");
        }
    }
}

// =============================================================
// Tests
// =============================================================

test {
    _ = bits;
    _ = io;
    _ = mem;
    _ = regex;
    _ = typing;
    _ = util;
    _ = RbTree;
    _ = FbConsole;
}
