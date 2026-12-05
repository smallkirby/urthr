//! Goldfish Real Time Clock
//!

// =============================================================
// Module Definition
// =============================================================

var goldfish = mmio.Module(.{ .size = u32 }, .{
    Reg(0x00, u32).as(.time_low), // TIME_LOW
    Reg(0x04, u32).as(.time_high), // TIME_HIGH
}){};

// =============================================================

/// Set the base address of the Goldfish RTC.
pub fn setBase(base: usize) void {
    goldfish.setBase(base);
}

/// Get the current wall-clock time in seconds since the UNIX epoch.
pub fn getEpoch() u64 {
    const low: u64 = goldfish.read(.time_low);
    const high: u64 = goldfish.read(.time_high);
    return ((high << 32) | low) / std.time.ns_per_s;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const mmio = common.io.mmio;
const Reg = common.io.Reg;
