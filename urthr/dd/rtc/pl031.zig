//! ARM PrimeCell Real Time Clock PL031
//!
//! ref. ARM PrimeCell Real Time Clock (PL031) Technical Reference Manual

// =============================================================
// Module Definition
// =============================================================

var pl031 = mmio.Module(.{ .size = u32 }, .{
    Reg(0x00, u32).as(.dr), // RTCDR
}){};

// =============================================================

/// Set the base address of the PL031 RTC.
pub fn setBase(base: usize) void {
    pl031.setBase(base);
}

/// Get the current wall-clock time in seconds since the UNIX epoch.
pub fn getEpochSeconds() u64 {
    return pl031.read(.dr);
}

// =============================================================
// Imports
// =============================================================

const common = @import("common");
const mmio = common.io.mmio;
const Reg = common.io.Reg;
