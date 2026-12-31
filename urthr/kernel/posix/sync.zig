/// syscall: futex
pub fn sysFutex(uaddr: *u32, op: FutexOp, val: i32, timeout: ?*align(1) const Timespec, uaddr2: ?*align(1) u32, val3: i32) ReturnType {
    const current = urd.sched.getCurrent();

    if (!urd.uaccess.accessOk(@intFromPtr(uaddr), @sizeOf(u32))) {
        return .err(.fault);
    }

    // TODO: should handle private flag.
    switch (op.command()) {
        .wait => {
            const utimeout = if (timeout) |t| blk: {
                const ts = uaccess.getUser(Timespec, t) catch return .err(.fault);
                const ns = ts.toNs() orelse return .err(.inval);
                break :blk urd.time.getMonotonic() +| ns;
            } else null;

            const result = sync.futex.wait(
                @intFromPtr(uaddr),
                @as(u32, @bitCast(val)),
                current.vmm,
                utimeout,
            ) catch |e| return switch (e) {
                error.InvalidAddress => .err(.inval),
                error.OutOfMemory => .err(.nomem),
                error.NotExpected => .err(.again),
            };

            return switch (result) {
                .woken => .success(0),
                .timeout => .err(.timedout),
                .interrupted => .err(if (utimeout == null) .restartsys else .intr),
            };
        },

        .wake => {
            const woken = sync.futex.wake(
                @intFromPtr(uaddr),
                current.vmm,
                @as(u32, @bitCast(val)),
            ) catch |e| return switch (e) {
                error.InvalidAddress => .err(.inval),
                error.OutOfMemory => .err(.nomem),
                error.NotExpected => .err(.again),
            };

            return .success(@intCast(woken));
        },

        .requeue, .cmp_requeue => {
            const val2: i32 = if (timeout) |t| @bitCast(@as(u32, @truncate(@intFromPtr(t)))) else 0;
            if (val < 0 or val2 < 0) {
                return .err(.inval);
            }

            const addr2 = @intFromPtr(uaddr2);
            if (!urd.uaccess.accessOk(addr2, @sizeOf(u32))) {
                return .err(.fault);
            }

            const count = sync.futex.requeue(
                @intFromPtr(uaddr),
                addr2,
                current.vmm,
                @intCast(val),
                @intCast(val2),
                if (op.command() == .cmp_requeue) @bitCast(val3) else null,
            ) catch |e| return switch (e) {
                error.InvalidAddress => .err(.inval),
                error.OutOfMemory => .err(.nomem),
                error.NotExpected => .err(.again),
            };

            return .success(@intCast(count));
        },

        _ => {
            log.warn("Unsupported futex operation: {d}", .{op});
            return .err(.nosys);
        },
    }
}

/// Futex operation, might be coupled with private flag.
const FutexOp = enum(i32) {
    /// Atomically verifies that the futex address still caintains the value,
    /// and sleeps awaiting a wakeup event on this futex address.
    wait = 0,
    /// Wakes at most `val` processes waiting on the futex address.
    wake = 1,
    /// Wakes at most `val` waiters, and moves at most `val2` of the remaining waiters to the futex at `uaddr2`.
    /// Does not check the current value of the futex at `uaddr`.
    requeue = 3,
    /// Wakes at most `val` waiters, and moves at most `val2` of the remaining waiters to the futex at `uaddr2`.
    /// Before operation, checks whether the futex still contains `val3`.
    cmp_requeue = 4,

    _,

    const command_mask = 0x7F;
    const private_flag = 0x80;

    pub fn isPrivate(self: FutexOp) bool {
        return (@backingInt(self) & private_flag) != 0;
    }

    pub fn command(self: FutexOp) FutexOp {
        return @fromBackingInt(@intCast(@backingInt(self) & command_mask));
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.posix);
const common = @import("common");
const urd = @import("urthr");
const sync = urd.sync;
const uaccess = urd.uaccess;
const Timespec = urd.posix.Timespec;
const ReturnType = urd.syscall.ReturnType;
