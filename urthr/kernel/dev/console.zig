//! Console character device.
//!
//! TODO: instance should be routed by kernel command line argument.

pub const name = "console";

pub const fops = tty.generate(open);

/// Singleton of terminal of the system console.
///
/// TODO: should not export.
pub var console_tty: Tty = .{
    .ops = &console_ops,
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
    try console_tty.ops.open(&console_tty);
    return @ptrCast(&console_tty);
}

/// Push a character typed on the console.
pub fn pushChar(c: u8) void {
    if (console_tty.ldisc.push(c)) |signo| {
        console_tty.signalFg(signo);
    }
}

// =============================================================
// TTY operations

const console_ops: Tty.Ops = .{
    .open = ttyOpen,
    .write = ttyWrite,
    .close = ttyClose,
};

fn ttyOpen(t: *Tty) fs.Error!void {
    t.onOpen();
}

fn ttyWrite(t: *Tty, buf: []const u8, _: bool) fs.Error!usize {
    const oflag = t.ldisc.getTermios().oflag;
    if (oflag.opost and oflag.onlcr) {
        urd.console.write(buf);
    } else {
        urd.console.writeRaw(buf);
    }
    return buf.len;
}

fn ttyClose(_: *Tty) void {}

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
