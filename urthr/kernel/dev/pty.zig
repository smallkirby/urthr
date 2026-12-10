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
const max_ptys = 1024;
/// Size of the buffer of data from the slave to the master.
///
/// Since data from the master to slave is immediately pushed to line discipline,
/// there is no need for a buffer in that direction.
const size_out = 4096;

/// PTY instance.
///
/// Slave is TTY, but master is not TTY.
///
/// Lifetime is managed by the reference count.
/// The instance is destroyed when the last reference is dropped.
pub const Pty = struct {
    /// Number of the PTY.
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

    /// Reference count.
    refs: std.atomic.Value(usize) = .init(1),
    /// Whether the master is open.
    master_open: bool = true,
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

            if (!self.master_open) {
                return fs.Error.NotFound;
            }
            if (self.locked) {
                return fs.Error.IoError;
            }
            self.slave_count += 1;
            self.slave_open = true;
        }

        // The slave file holds a reference.
        _ = self.refs.fetchAdd(1, .monotonic);

        // PTY slave is never owned by a process other than a session leader.
        const group = urd.sched.getCurrent().group;
        if (group.getSid() == group.getTgid()) {
            self.tty.onOpen();
        }
    }

    /// Close one of the slave sides.
    fn slaveClose(t: *Tty) void {
        const self: *Pty = @fieldParentPtr("tty", t);

        const last = blk: {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);

            self.slave_count -= 1;
            break :blk self.slave_count == 0;
        };
        if (last) {
            self.cv_read.broadcast();
            self.ev_master.wakeAll();
        }

        put(self);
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
    const index = fs.DevPts.indexOf(inode) orelse {
        return fs.Error.NotFound;
    };

    return @ptrCast(try openSlaveByIndex(index));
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
    self.tty.signalHangup();
    self.tty.ldisc.hangup();
    self.cv_write.broadcast();

    // Drop the reference to the PTY.
    put(self);
}

/// Iteration over the master is not supported.
fn masterIterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

// =============================================================
// PTY management

/// Table of PTYs indexed by the PTY number.
var table: [max_ptys]?*Pty = @splat(null);
/// Lock protecting the PTY table.
var table_lock: SpinLock = .{};

/// Open the slave side of the PTY with the given number.
fn openSlaveByIndex(index: u32) fs.Error!*Tty {
    const pty = acquire(index) orelse {
        return fs.Error.NotFound;
    };
    defer put(pty);

    try pty.tty.ops.open(&pty.tty);
    return &pty.tty;
}

/// Open the slave side of the PTY controlling the given session.
///
/// Returns null if there is no such PTY.
pub fn openSlaveBySession(sid: u32) fs.Error!?*Tty {
    const pty = findBySession(sid) orelse {
        return null;
    };
    defer put(pty);

    try pty.tty.ops.open(&pty.tty);
    return &pty.tty;
}

/// Check if the PTY with the given number exists and its slave is visible.
pub fn exists(index: u32) bool {
    if (index >= max_ptys) {
        return false;
    }

    const ie = table_lock.lockDisableIrq();
    defer table_lock.unlockRestoreIrq(ie);

    const pty = table[index] orelse {
        return false;
    };
    return isVisible(pty);
}

/// Find the smallest number of the existing PTYs where the number >= `min`.
pub fn nextIndex(min: u32) ?u32 {
    const ie = table_lock.lockDisableIrq();
    defer table_lock.unlockRestoreIrq(ie);

    var index = min;
    while (index < max_ptys) : (index += 1) {
        const pty = table[index] orelse continue;
        if (isVisible(pty)) return index;
    }

    return null;
}

/// Check if the slave of the PTY is visible.
///
/// The slave is visible while the master is open.
fn isVisible(pty: *Pty) bool {
    rtt.expect(table_lock.isLocked());

    const ie = pty.lock.lockDisableIrq();
    defer pty.lock.unlockRestoreIrq(ie);

    return pty.master_open;
}

/// Get the PTY with the given number.
///
/// Caller owns the returned reference.
fn acquire(index: u32) ?*Pty {
    if (index >= max_ptys) {
        return null;
    }

    const ie = table_lock.lockDisableIrq();
    defer table_lock.unlockRestoreIrq(ie);

    const pty = table[index] orelse {
        return null;
    };
    return if (tryGet(pty)) pty else null;
}

/// Find the PTY owned by the given session.
///
/// Caller owns the returned reference.
fn findBySession(sid: u32) ?*Pty {
    const ie = table_lock.lockDisableIrq();
    defer table_lock.unlockRestoreIrq(ie);

    for (table) |entry| {
        const pty = entry orelse continue;
        if (pty.tty.sid == sid and tryGet(pty)) {
            return pty;
        }
    }

    return null;
}

/// Take a reference to the PTY.
///
/// Returns false if the PTY is no longer referenced and being destroyed.
fn tryGet(pty: *Pty) bool {
    var refs = pty.refs.load(.monotonic);
    while (refs != 0) {
        refs = pty.refs.cmpxchgWeak(
            refs,
            refs + 1,
            .acquire,
            .monotonic,
        ) orelse return true;
    }

    return false;
}

/// Drop a reference to the PTY.
///
/// If it was the last reference, destroy the PTY.
fn put(pty: *Pty) void {
    if (pty.refs.fetchSub(1, .acq_rel) != 1) {
        return;
    }

    {
        const ie = table_lock.lockDisableIrq();
        defer table_lock.unlockRestoreIrq(ie);
        rtt.expect(table[pty.index] == pty);
        table[pty.index] = null;
    }
    urd.mem.bin.destroy(pty);
}

/// Allocate a PTY with the smallest unused number, and open its master side.
fn allocate() fs.Error!*Pty {
    const pty = try urd.mem.bin.create(Pty);
    errdefer urd.mem.bin.destroy(pty);
    pty.* = .{
        .index = 0, // assigned later
        .tty = .{
            .ops = &Pty.slave_ops,
            .ldisc = .{ .echo_sink = .{
                .ctx = pty,
                .write = Pty.echo,
            } },
        },
    };

    const ie = table_lock.lockDisableIrq();
    defer table_lock.unlockRestoreIrq(ie);

    for (&table, 0..) |*entry, index| {
        if (entry.* != null) continue;

        pty.index = @intCast(index);
        entry.* = pty;
        return pty;
    }

    return fs.Error.NoSpace;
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
const SpinLock = sync.SpinLock;
const tty = @import("tty.zig");
const Tty = tty.Tty;
