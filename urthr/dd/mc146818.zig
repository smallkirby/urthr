//! MC146818-compatible CMOS real-time clock.
//!
//! Accessed only via Port I/O.

// =============================================================
// Module Definition
// =============================================================

var cmos = pio.Module(.{ .natural = u16 }, .{
    Reg(0x00, Index),
    Reg(0x01, u8).as(.data),
}){};

/// Address type of registers.
const Address = pio.Bus.Address;

/// Set the base of the RTC registers.
pub fn setBase(base: Address) void {
    cmos.setBase(base);
}

// =============================================================

/// Get the current wall-clock time in seconds since the UNIX epoch.
pub fn getEpoch() u64 {
    var cur = readrtc();
    while (true) {
        const next = readrtc();
        if (std.meta.eql(cur, next)) break;
        cur = next;
    }

    return cur.decode(readStatusB()).toEpoch();
}

/// Date and time held by the RTC.
const DateTime = struct {
    year: u64,
    month: u64,
    day: u64,
    hour: u64,
    minute: u64,
    second: u64,

    /// Convert to seconds since the UNIX epoch.
    ///
    /// Using Howard Hinnant's civil algorithm.
    pub fn toEpoch(self: DateTime) u64 {
        const y = if (self.month <= 2) self.year - 1 else self.year;
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const mp = @mod(self.month + 9, 12);
        const doy = @divFloor(153 * mp + 2, 5) + self.day - 1;
        const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        const days = era * 146097 + doe - 719468;

        return ((days * 24 + self.hour) * 60 + self.minute) * 60 + self.second;
    }
};

/// Raw register values of the RTC.
const RawDateTime = struct {
    year: u8,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    /// Decode the raw values according to the data mode.
    pub fn decode(self: RawDateTime, status: StatusB) DateTime {
        const pm = self.hour & 0x80 != 0;
        var hour = conv(self.hour & 0x7F, status);
        if (!status.hour24) {
            hour = hour % 12 + if (pm) @as(u64, 12) else 0;
        }

        return .{
            .year = 2000 + conv(self.year, status),
            .month = conv(self.month, status),
            .day = conv(self.day, status),
            .hour = hour,
            .minute = conv(self.minute, status),
            .second = conv(self.second, status),
        };
    }

    /// Convert a raw value according to the data mode.
    fn conv(value: u8, status: StatusB) u64 {
        return if (status.binary)
            value
        else
            (value >> 4) * 10 + (value & 0x0F);
    }
};

/// Read the raw date and time from the RTC.
fn readrtc() RawDateTime {
    while (readStatusA().uip) {
        std.atomic.spinLoopHint();
    }

    return .{
        .year = read(.year),
        .month = read(.month),
        .day = read(.day),
        .hour = read(.hour),
        .minute = read(.minute),
        .second = read(.second),
    };
}

/// Read Status Register A.
fn readStatusA() StatusA {
    return @bitCast(read(.status_a));
}

/// Read Status Register B.
fn readStatusB() StatusB {
    return @bitCast(read(.status_b));
}

/// Read a CMOS register.
fn read(index: RegIndex) u8 {
    cmos.write(Index, .{ .index = index });
    return cmos.read(.data);
}

// =============================================================
// Registers
// =============================================================

/// CMOS register index.
const RegIndex = enum(u7) {
    /// Seconds.
    second = 0x00,
    /// Minutes.
    minute = 0x02,
    /// Hours.
    hour = 0x04,
    /// Day of Month.
    day = 0x07,
    /// Month.
    month = 0x08,
    /// Year.
    year = 0x09,
    /// Status Register A.
    status_a = 0x0A,
    /// Status Register B.
    status_b = 0x0B,
    _,
};

/// Index register.
const Index = packed struct(u8) {
    /// Register index.
    index: RegIndex,
    /// Disable NMI.
    nmi_disable: bool = false,
};

/// Status Register A.
const StatusA = packed struct(u8) {
    ///
    _0: u7 = 0,
    /// Update in progress.
    uip: bool,
};

/// Status Register B.
const StatusB = packed struct(u8) {
    ///
    _0: u1 = 0,
    /// 24-hour format.
    hour24: bool,
    /// Binary mode instead of BCD.
    binary: bool,
    ///
    _3: u5 = 0,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const pio = common.io.pio;
const Reg = common.io.Reg;
