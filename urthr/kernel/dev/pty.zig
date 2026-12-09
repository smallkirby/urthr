//! Pseudo terminal.
//!
//! PTY is a pair of the master (PTMX) and the slave (PTS).
//!
//! The master does not have associated file path.
//! Instead, the master is referenced only by its file descriptor.
//!
//! Data written to the master is processed by the line discipline of the slave.
//! Data written to the slave is delivered to the reader of the master.

/// The maximum number of PTY instances.
const max_ptys = 32;
/// Size of the buffer of data from the slave to the master.
///
/// Since data from the master to slave is immediately pushed to line discipline,
/// there is no need for a buffer in that direction.
const size_out = 4096;

/// PTY instance.
///
/// Slave is TTY, but master is not TTY.
pub const Pty = struct {
    /// Index of the PTY.
    index: u32,
    /// Terminal of the slave side.
    tty: Tty,

    /// Buffer of data from the slave to the master.
    out: [size_out]u8 = undefined,
    /// Read position of out buffer.
    out_head: usize = 0,
    /// Write position of out buffer.
    out_tail: usize = 0,
    /// Event signaled when the master becomes readable or hung up.
    ev_master: Event = .{},
    /// Blocked master readers.
    cv_read: CondVar = .{},
    /// Blocked slave writers.
    cv_write: CondVar = .{},

    /// Whether this slot is in use.
    in_use: bool = false,
    /// Whether the master is open.
    master_open: bool = false,
    /// Whether the slave has ever been opened.
    slave_open: bool = false,
    /// The number of open slaves.
    slave_count: u32 = 0,
    /// Whether the slave is locked.
    locked: bool = true,

    /// Lock protecting the fields above.
    lock: SpinLock = .{},

    /// Operations of the slave terminal.
    pub const slave_ops: Tty.Ops = .{
        .open = slaveOpen,
        .write = slaveWrite,
        .close = slaveClose,
    };

    /// Open the slave side.
    fn slaveOpen(t: *Tty) fs.Error!void {
        const self: *Pty = @fieldParentPtr("tty", t);

        {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);

            if (!self.in_use or !self.master_open or self.locked) {
                return fs.Error.NotFound;
            }
            self.slave_count += 1;
            self.slave_open = true;
        }

        // PTY slave is never owned by a process other than a session leader.
        const group = urd.sched.getCurrent().group;
        if (group.getSid() == group.getTgid()) {
            self.tty.onOpen();
        }
    }

    /// Close one of the slave sides.
    fn slaveClose(t: *Tty) void {
        const self: *Pty = @fieldParentPtr("tty", t);

        {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);

            self.slave_count -= 1;
            if (self.slave_count != 0) return;
            self.releaseIfIdle();
        }

        self.cv_read.broadcast();
        self.ev_master.wakeAll();
    }

    /// Handles a write to the slave file, which is delivered to the master.
    fn slaveWrite(t: *Tty, buf: []const u8, nonblock: bool) fs.Error!usize {
        const self: *Pty = @fieldParentPtr("tty", t);
        const termios = self.tty.ldisc.getTermios();
        const do_post = termios.oflag.opost and termios.oflag.onlcr;

        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var done: usize = 0;
        while (done < buf.len) {
            if (!self.master_open) {
                return if (done != 0) done else fs.Error.IoError;
            }

            // NL -> CRNL if post-processing is enabled.
            const c = buf[done];
            const need: usize = if (do_post and c == '\n') 2 else 1;

            // If the master buffer has insufficient space, wait for writable space.
            if (size_out - self.masterLen() < need) {
                self.wakeMaster();

                if (nonblock) {
                    return if (done != 0) done else fs.Error.WouldBlock;
                }
                self.cv_write.wait(&self.lock, .interruptible) catch {
                    return if (done != 0) done else fs.Error.Interrupted;
                };

                continue;
            }

            if (need == 2) {
                self.pushToMaster('\r');
            }
            if (true) {
                self.pushToMaster(c);
            }
            done += 1;
        }
        self.wakeMaster();

        return done;
    }

    /// Number of unread bytes in the master's buffer.
    fn masterLen(self: *const Pty) usize {
        return self.out_tail - self.out_head;
    }

    /// Push a byte to the master's buffer.
    ///
    /// Caller must ensure that there is enough space.
    fn pushToMaster(self: *Pty, c: u8) void {
        self.out[self.out_tail % size_out] = c;
        self.out_tail += 1;
    }

    /// Wake up the readers of the master.
    fn wakeMaster(self: *Pty) void {
        self.cv_read.broadcast();
        self.ev_master.wakeAll();
    }

    /// Release the slot if neither of the sides is open.
    fn releaseIfIdle(self: *Pty) void {
        rtt.expect(self.lock.isLocked());

        if (self.master_open or self.slave_count != 0) {
            return;
        }

        self.in_use = false;
        self.tty.sid = 0;
        self.tty.fg_pgid = 0;
    }

    /// Echo from the line discipline of the slave to the master.
    ///
    /// Characters are dropped if the buffer is full.
    fn echo(sink_ctx: ?*anyopaque, s: []const u8) void {
        const self: *Pty = @ptrCast(@alignCast(sink_ctx.?));
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        for (s) |c| {
            if (self.masterLen() == size_out) break;
            self.pushToMaster(c);
        }
        self.wakeMaster();
    }
};

// =============================================================
// Slave implementation

/// File operations of the slave /dev/pts/N.
pub const slave_fops = tty.generate(openSlave);

/// Open the slave side.
fn openSlave(inode: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    const impl = fs.DevFs.InodeImpl.from(inode);
    const slot: *Slot = @ptrCast(@alignCast(impl.ctx.?));
    const pty = slot.pty orelse {
        return fs.Error.NotFound;
    };

    try pty.tty.ops.open(&pty.tty);
    return @ptrCast(&pty.tty);
}

// =============================================================
// Master implementation

/// File operations of the master /dev/ptmx.
pub const master_fops = fs.File.Ops{
    .open = openMaster,
    .iterate = masterIterate,
    .read = masterRead,
    .write = masterWrite,
    .ioctl = masterIoctl,
    .close = masterClose,
    .poll = masterPoll,
};

/// Open the master side.
fn openMaster(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    return @ptrCast(try allocate());
}

/// Read data from the master side of the PTY.
fn masterRead(file: *fs.File, buf: []u8, _: usize) fs.Error!usize {
    if (buf.len == 0) return 0;

    const self = ctx(file);
    const nonblock = file.status_flags.nonblock;

    const ie = self.lock.lockDisableIrq();
    defer self.lock.unlockRestoreIrq(ie);

    while (self.masterLen() == 0) {
        if (self.slave_open and self.slave_count == 0) {
            return fs.Error.IoError;
        }
        if (nonblock) {
            return fs.Error.WouldBlock;
        }
        self.cv_read.wait(&self.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    const n = @min(buf.len, self.masterLen());
    for (buf[0..n]) |*b| {
        b.* = self.out[self.out_head % size_out];
        self.out_head += 1;
    }

    self.cv_write.broadcast();
    return n;
}

/// Write data to the master side of the PTY.
fn masterWrite(file: *fs.File, buf: []const u8, _: usize) fs.Error!usize {
    const self = ctx(file);

    for (buf) |c| {
        if (self.tty.ldisc.push(c)) |signo| {
            self.tty.signalFg(signo);
        }
    }

    return buf.len;
}

/// Handle ioctl requests on the master side of the PTY.
fn masterIoctl(file: *fs.File, request: u64, arg: usize) fs.Error!usize {
    const self = ctx(file);
    const req: tty.Request = @fromBackingInt(@intCast(request));

    switch (req) {
        .tiocgptn => {
            urd.uaccess.putUser(u32, arg, self.index) catch {
                return fs.Error.InvalidArgument;
            };
        },
        .tiocsptlck => {
            const locked = urd.uaccess.getUser(i32, arg) catch {
                return fs.Error.InvalidArgument;
            } != 0;
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);
            self.locked = locked;
        },
        .tiocgptlck => {
            urd.uaccess.putUser(i32, arg, @intFromBool(self.locked)) catch {
                return fs.Error.InvalidArgument;
            };
        },
        .fionread => {
            const ie = self.lock.lockDisableIrq();
            const n = self.masterLen();
            self.lock.unlockRestoreIrq(ie);
            urd.uaccess.putUser(i32, arg, @intCast(n)) catch {
                return fs.Error.InvalidArgument;
            };
        },
        .tcflsh => {
            switch (arg) {
                // Input of the slave.
                0 => self.tty.ldisc.discardInput(),
                // Output of the slave.
                1 => {
                    const ie = self.lock.lockDisableIrq();
                    self.out_head = self.out_tail;
                    self.lock.unlockRestoreIrq(ie);
                    self.cv_write.broadcast();
                },
                else => return fs.Error.InvalidArgument,
            }
        },

        // Session related requests are not allowed on the master.
        .tiocsctty,
        .tiocnotty,
        .tiocgsid,
        .tiocgpgrp,
        .tiocspgrp,
        => return fs.Error.Unsupported,
        // Other requests are forwarded to the terminal of the slave.
        else => return tty.ttyIoctl(&self.tty, request, arg),
    }

    return 0;
}

/// Report readability and writability of the master side of the PTY.
fn masterPoll(file: *fs.File) fs.Error!fs.PollResult {
    const self = ctx(file);
    const ie = self.lock.lockDisableIrq();
    defer self.lock.unlockRestoreIrq(ie);

    return .{
        .events = .{
            .in = self.masterLen() != 0,
            .out = true,
            .hup = self.slave_open and self.slave_count == 0,
        },
        .wait = &self.ev_master,
    };
}

/// Close the master side of the PTY.
fn masterClose(c: *anyopaque, _: Allocator) void {
    const self: *Pty = @ptrCast(@alignCast(c));

    // Close the master.
    {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);
        self.master_open = false;
    }

    // Notify the slave side.
    self.tty.ldisc.hangup();
    self.tty.signalHangup();
    self.cv_write.broadcast();

    // Release the PTY if no slave is attached.
    {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);
        self.releaseIfIdle();
    }
}

/// Iteration over the master is not supported.
fn masterIterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

// =============================================================
// PTY management

/// Slot of a PTY.
///
/// Slots are registered to devfs at boot.
///
/// TODO: should dynamically allocate and register slots.
pub const Slot = struct {
    /// Index of the slot.
    index: u32,
    /// PTY instance. Allocated when the slot is used for the first time.
    pty: ?*Pty = null,
};

/// Mutex serializing the allocation of PTYs.
var mutex: Mutex = .{};
/// Slots of PTYs.
var slots: [max_ptys]Slot = blk: {
    var list: [max_ptys]Slot = undefined;
    for (&list, 0..) |*slot, i| slot.* = .{ .index = i };
    break :blk list;
};

/// Register the slaves of all slots to devfs.
///
/// TODO: should dynamically allocate and register slots.
pub fn register() fs.Error!void {
    for (&slots) |*slot| {
        var buf: [16]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "pts/{d}", .{slot.index}) catch unreachable;
        try urd.dev.register(path, slave_fops, slot);
    }
}

/// Find the slave terminal owned by the given session.
///
/// TODO: should not export.
pub fn findBySession(sid: u32) ?*Tty {
    for (&slots) |*slot| {
        const pty = @atomicLoad(?*Pty, &slot.pty, .acquire) orelse {
            continue;
        };
        if (pty.in_use and pty.tty.sid == sid) {
            return &pty.tty;
        }
    }

    return null;
}

/// Allocate a PTY and open its master side.
fn allocate() fs.Error!*Pty {
    mutex.lock();
    defer mutex.unlock();

    for (&slots) |*slot| {
        const pty = slot.pty orelse try create(slot);
        const acquired = blk: {
            const ie = pty.lock.lockDisableIrq();
            defer pty.lock.unlockRestoreIrq(ie);

            if (pty.in_use) {
                break :blk false;
            }

            pty.in_use = true;
            pty.master_open = true;
            pty.slave_count = 0;
            pty.slave_open = false;
            pty.locked = true;
            pty.out_head = 0;
            pty.out_tail = 0;
            pty.tty.sid = 0;
            pty.tty.fg_pgid = 0;
            pty.tty.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
            break :blk true;
        };
        if (!acquired) {
            continue;
        }

        pty.tty.ldisc.reset();
        return pty;
    }

    return fs.Error.NoSpace;
}

/// Create a PTY for the slot.
fn create(slot: *Slot) fs.Error!*Pty {
    const pty = try urd.mem.bin.create(Pty);
    pty.* = .{
        .index = slot.index,
        .tty = .{
            .ops = &Pty.slave_ops,
            .ldisc = .{ .echo_sink = .{
                .ctx = pty,
                .write = Pty.echo,
            } },
        },
    };
    @atomicStore(?*Pty, &slot.pty, pty, .release);

    return pty;
}

// =============================================================
// Helpers

inline fn ctx(file: *fs.File) *Pty {
    return @ptrCast(@alignCast(file.ctx));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const sync = urd.sync;
const CondVar = sync.CondVar;
const Event = sync.Event;
const Mutex = sync.Mutex;
const SpinLock = sync.SpinLock;
const tty = @import("tty.zig");
const Tty = tty.Tty;
