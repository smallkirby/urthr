//! TTY character device.
//!
//! Implements `fs.File` interface.

/// TODO: should not depend on console.
pub const fops = generate(console.open);

pub const name = "tty";

/// Open function of a TTY device.
pub const OpenFn = @FieldType(fs.File.Ops, "open");

/// Generate file operations of a TTY device.
pub fn generate(open_fn: OpenFn) fs.File.Ops {
    return .{
        .open = open_fn,
        .iterate = iterate,
        .read = read,
        .write = write,
        .ioctl = ioctl,
        .close = close,
        .poll = poll,
    };
}

/// Per-TTY device state shared across all open file descriptors.
pub const Tty = struct {
    /// Line discipline.
    ldisc: ldisc.Ldisc,
    /// Foreground process group of this terminal.
    fg_pgid: u32 = 0,
    /// Session owning this terminal.
    sid: u32 = 0,
    /// Window size.
    winsize: WinSize = std.mem.zeroes(WinSize),

    /// Called when a process opens the terminal.
    ///
    /// A session leader takes the terminal unless a living session already owns it.
    /// While no session owns the terminal, the opener becomes the foreground.
    pub fn onOpen(self: *Tty) void {
        // Check if living session already owns the terminal.
        if (self.sid != 0 and task.findProcess(self.sid) != null) {
            return;
        }

        // init process never owns the terminal.
        const group = urd.sched.getCurrent().group;
        const leader = group.getSid() == group.getTgid();
        self.sid = if (leader and group.getTgid() != 1) group.getSid() else 0;
        self.fg_pgid = group.getPgid();
    }

    /// Send a signal to all processes in the foreground process group.
    pub fn signalFg(self: *const Tty, signo: Signal) void {
        const send = struct {
            fn send(sig: Signal, group: *task.ThreadGroup) void {
                task.signal.pushTo(group.getLeader(), sig);
            }
        }.send;

        _ = task.forEachProcess(self.fg_pgid, signo, send);
    }
};

fn write(_: *fs.File, buf: []const u8, _: usize) fs.Error!usize {
    urd.console.write(buf);
    return buf.len;
}

fn read(file: *fs.File, buf: []u8, _: usize) fs.Error!usize {
    const tty = ctx(file);
    return tty.ldisc.read(buf, file.status_flags.nonblock) catch |err| switch (err) {
        error.WouldBlock => fs.Error.WouldBlock,
        error.Interrupted => fs.Error.Interrupted,
    };
}

fn ioctl(file: *fs.File, request: u64, arg: usize) fs.Error!usize {
    const tty = ctx(file);

    switch (@as(Request, @fromBackingInt(@intCast(request)))) {
        .tcgets => {
            urd.uaccess.putUser(
                ldisc.Termios,
                arg,
                tty.ldisc.getTermios(),
            ) catch return fs.Error.InvalidArgument;
        },
        .tcsets, .tcsetsw, .tcsetsf => {
            const t = urd.uaccess.getUser(
                ldisc.Termios,
                arg,
            ) catch return fs.Error.InvalidArgument;
            tty.ldisc.setTermios(t);
        },
        .tiocgwinsz => {
            urd.uaccess.putUser(WinSize, arg, tty.winsize) catch {
                return fs.Error.InvalidArgument;
            };
        },
        .tiocsctty => {
            // TODO
        },
        .tiocgpgrp => {
            urd.uaccess.putUser(
                u32,
                arg,
                tty.fg_pgid,
            ) catch return fs.Error.InvalidArgument;
        },
        .tiocspgrp => {
            tty.fg_pgid = urd.uaccess.getUser(
                u32,
                arg,
            ) catch return fs.Error.InvalidArgument;
        },
        else => return fs.Error.Unsupported,
    }
    return 0;
}

fn poll(file: *fs.File) fs.Error!fs.PollResult {
    const tty = ctx(file);
    return .{
        .events = .{
            .in = tty.ldisc.available(),
            .out = true,
        },
        .wait = &tty.ldisc.event,
    };
}

fn iterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

fn close(_: *anyopaque, _: Allocator) void {}

inline fn ctx(file: *fs.File) *Tty {
    return @ptrCast(@alignCast(file.ctx));
}

const WinSize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16,
    ypixel: u16,
};

const Request = enum(u64) {
    /// Get the current serial port settings.
    tcgets = 0x5401,
    /// Set the serial port settings.
    tcsets = 0x5402,
    /// Allow the output buffer to drain, and set the current serial port settings.
    tcsetsw = 0x5403,
    /// Allow the output buffers to drain, discard pending input, and set the current serial port settings.
    tcsetsf = 0x5404,
    /// Make the given terminal the controlling terminal of the calling process.
    tiocsctty = 0x540E,
    /// Get the process group ID of the foreground process group of this terminal.
    tiocgpgrp = 0x540F,
    /// Set the foreground process group ID of this terminal.
    tiocspgrp = 0x5410,
    /// Get window size.
    tiocgwinsz = 0x5413,

    _,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const fs = urd.fs;
const task = urd.task;
const Signal = task.signal.Signal;
const ldisc = urd.input.ldisc;
const console = @import("console.zig");
