//! Console character device.
//!
//! TODO: instance should be routed by kernel command line argument.

pub const name = "console";

pub const fops = tty.generate(open);

/// Singleton of terminal of the system console.
var console_tty: Tty = .{
    .ldisc = .{
        .echo_sink = ldisc.Ldisc.console_sink,
    },
    .winsize = .{
        .row = 25,
        .col = 80,
        .xpixel = 0,
        .ypixel = 0,
    },
};

/// Open the console terminal.
pub fn open(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    console_tty.onOpen();
    return @ptrCast(&console_tty);
}

/// Push a character typed on the console.
pub fn pushChar(c: u8) void {
    if (console_tty.ldisc.push(c)) |signo| {
        console_tty.signalFg(signo);
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const fs = urd.fs;
const ldisc = urd.input.ldisc;
const tty = @import("tty.zig");
const Tty = tty.Tty;
