//! TTY character device.
//!
//! Implements `fs.File` interface.

/// File operations of /dev/tty.
///
/// Opens the controlling terminal of the calling process.
pub const fops = generate(openCtty);

pub const name = "tty";

/// Open function of a TTY device.
pub const OpenFn = @FieldType(fs.File.Ops, "open");

/// Generate file operations of a common TTY device.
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
    /// Operations specific to the kind of the terminal.
    ops: *const Ops,
    /// Line discipline.
    ldisc: ldisc.Ldisc,
    /// Foreground process group of this terminal.
    fg_pgid: u32 = 0,
    /// Session owning this terminal.
    sid: u32 = 0,
    /// Window size.
    winsize: WinSize = std.mem.zeroes(WinSize),

    /// TTY operations.
    pub const Ops = struct {
        /// Called when the terminal is opened.
        open: *const fn (tty: *Tty) fs.Error!void,
        /// Write to the terminal.
        write: *const fn (tty: *Tty, buf: []const u8, nonblock: bool) fs.Error!usize,
        /// Called when the file referring to the terminal is closed.
        close: *const fn (tty: *Tty) void,
    };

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
        if (self.fg_pgid == 0) return;

        const send = struct {
            fn send(sig: Signal, group: *task.ThreadGroup) void {
                task.signal.pushTo(group.getLeader(), sig);
            }
        }.send;

        _ = task.forEachProcess(self.fg_pgid, signo, send);
    }

    /// Send a hangup to the foreground process group and the session leader.
    ///
    /// Session leader is ensured to receive a hangup signal
    /// even if not in the foreground process group.
    /// Does nothing if no session owns the terminal.
    pub fn signalHangup(self: *const Tty) void {
        if (self.sid == 0) return;

        // Signal to the foreground process group.
        self.signalFg(.hang);

        // Session leader receives a hangup even if not in the foreground process group.
        if (task.findProcess(self.sid)) |leader| {
            if (leader.getPgid() != self.fg_pgid) {
                task.signal.pushTo(leader.getLeader(), .hang);
            }
        }
    }

    /// Whether the terminal is owned by the given session.
    ///
    /// If the session leader is already dead, returns null.
    fn isOwnedBy(self: *const Tty, sid: u32) bool {
        return self.sid == sid and task.findProcess(sid) != null;
    }
};

/// Open the controlling terminal of the current session.
fn openCtty(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    const sid = urd.sched.getCurrent().group.getSid();
    const tty = findBySession(sid) orelse {
        return fs.Error.NoDevice;
    };

    try tty.ops.open(tty);
    return @ptrCast(tty);
}

/// Find the controlling terminal of the given session.
fn findBySession(sid: u32) ?*Tty {
    // TODO: should not change behavior depending on TTY kind.
    if (console.console_tty.isOwnedBy(sid)) {
        return &console.console_tty;
    } else {
        return pty.findBySession(sid);
    }
}

// =============================================================
// Common TTY file operations

/// Write data to the terminal.
fn write(file: *fs.File, buf: []const u8, _: usize) fs.Error!usize {
    const tty = ctx(file);
    return tty.ops.write(tty, buf, file.status_flags.nonblock);
}

/// Read data from the terminal.
fn read(file: *fs.File, buf: []u8, _: usize) fs.Error!usize {
    const tty = ctx(file);
    return tty.ldisc.read(buf, file.status_flags.nonblock) catch |err| switch (err) {
        error.WouldBlock => fs.Error.WouldBlock,
        error.Interrupted => fs.Error.Interrupted,
    };
}

fn ioctl(file: *fs.File, request: u64, arg: usize) fs.Error!usize {
    return ttyIoctl(ctx(file), request, arg);
}

/// Handle ioctl requests common to the terminal.
pub fn ttyIoctl(tty: *Tty, request: u64, arg: usize) fs.Error!usize {
    const req: Request = @fromBackingInt(@intCast(request));

    switch (req) {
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

            // Flush input if requested.
            if (req == .tcsetsf) {
                tty.ldisc.discardInput();
            }
        },
        .tiocgwinsz => {
            urd.uaccess.putUser(WinSize, arg, tty.winsize) catch {
                return fs.Error.InvalidArgument;
            };
        },
        .tiocswinsz => {
            const winsize = urd.uaccess.getUser(WinSize, arg) catch {
                return fs.Error.InvalidArgument;
            };
            if (!std.meta.eql(winsize, tty.winsize)) {
                tty.winsize = winsize;
                tty.signalFg(.winch);
            }
        },
        .tiocsctty => {
            const group = urd.sched.getCurrent().group;

            // Only a session leader can acquire a controlling terminal.
            if (group.getSid() != group.getTgid()) {
                return fs.Error.Unsupported;
            }
            // The terminal must not be owned by a live session.
            if (tty.sid != 0 and tty.isOwnedBy(tty.sid) and tty.sid != group.getSid()) {
                return fs.Error.Unsupported;
            }
            tty.sid = group.getSid();
            tty.fg_pgid = group.getPgid();
        },
        .tiocnotty => {
            const group = urd.sched.getCurrent().group;
            // Only a session leader can release the controlling terminal.
            if (tty.sid == group.getSid()) {
                tty.sid = 0;
                tty.fg_pgid = 0;
            }
        },
        .tiocgsid => {
            if (tty.sid == 0) {
                return fs.Error.InvalidArgument;
            }
            urd.uaccess.putUser(u32, arg, tty.sid) catch {
                return fs.Error.InvalidArgument;
            };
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
        .fionread => {
            urd.uaccess.putUser(
                i32,
                arg,
                @intCast(tty.ldisc.pending()),
            ) catch return fs.Error.InvalidArgument;
        },
        .tcflsh => {
            switch (arg) {
                // TCIFLUSH, TCIOFLUSH
                0, 2 => tty.ldisc.discardInput(),
                // TCOFLUSH
                1 => {},
                //
                else => return fs.Error.InvalidArgument,
            }
        },
        .tcsbrk, .tcxonc => {
            // nop
        },
        else => return fs.Error.Unsupported,
    }
    return 0;
}

fn poll(file: *fs.File) fs.Error!fs.PollResult {
    const tty = ctx(file);
    return .{
        .events = .{
            .in = tty.ldisc.available() or tty.ldisc.isHungUp(),
            .out = true,
            .hup = tty.ldisc.isHungUp(),
        },
        .wait = &tty.ldisc.event,
    };
}

fn iterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

fn close(c: *anyopaque, _: Allocator) void {
    const tty: *Tty = @ptrCast(@alignCast(c));
    tty.ops.close(tty);
}

inline fn ctx(file: *fs.File) *Tty {
    return @ptrCast(@alignCast(file.ctx));
}

/// Window size of the terminal.
pub const WinSize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16,
    ypixel: u16,
};

/// ioctl requests for terminals.
pub const Request = enum(u64) {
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
    /// Set window size.
    tiocswinsz = 0x5414,
    /// Give up this controlling terminal.
    tiocnotty = 0x5422,
    /// Get the session ID of the given terminal.
    tiocgsid = 0x5429,
    /// Get the number of bytes in the input buffer.
    fionread = 0x541B,
    /// Discard pending input and/or output.
    tcflsh = 0x540B,
    /// Send a break (a stream of zero bits).
    tcsbrk = 0x5409,
    /// Suspend or restart output.
    tcxonc = 0x540A,
    /// Get the number of the PTY slave.
    tiocgptn = 0x8004_5430,
    /// Lock or unlock the slave of the PTY.
    tiocsptlck = 0x4004_5431,
    /// Get the lock state of the slave of the PTY.
    tiocgptlck = 0x8004_5439,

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
const pty = @import("pty.zig");
