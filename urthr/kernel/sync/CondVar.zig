//! Synchronization primitive for blocking threads until a condition is met.

const Self = @This();

/// Protects the wait list.
_guard: SpinLock = .{},
/// List of threads blocked on this condition variable.
_waiters: Waiter.List = .{},

pub const Error = error{
    /// The wait was interrupted before signalled.
    Interrupted,
};

/// Wake one waiting thread.
///
/// NOP if there are no waiters.
pub fn signal(self: *Self) void {
    const ie = self._guard.lockDisableIrq();
    defer self._guard.unlockRestoreIrq(ie);

    if (self._waiters.popFirst()) |waiter| {
        waiter.signaled = true;
        sched.wake(waiter.thread);
    }
}

/// Wake all waiting threads.
///
/// NOP if there are no waiters.
pub fn broadcast(self: *Self) void {
    const ie = self._guard.lockDisableIrq();
    defer self._guard.unlockRestoreIrq(ie);

    while (self._waiters.popFirst()) |waiter| {
        waiter.signaled = true;
        sched.wake(waiter.thread);
    }
}

/// Block the current thread until it is signalled,
/// or interrupted if in interruptible mode.
///
/// The caller must hold the protecting lock on entry.
/// The lock is re-acquired before returning even on error.
///
/// This must NOT be called from IRQ context.
pub fn wait(self: *Self, lock: anytype, comptime mode: sched.BlockMode) Result(mode) {
    rtt.expect(lock.isLocked());

    var waiter: Waiter = .{ .thread = sched.getCurrent() };
    const ie = self._guard.lockDisableIrq();
    self._waiters.append(&waiter);

    // Release the protecting lock and switch to another thread.
    lock.unlock();
    sched.blockCurrent(&self._guard, mode);

    // Remove this waiter from the list even if signaled.
    self._guard.lock();
    const signaled = waiter.signaled;
    if (!signaled) {
        self._waiters.remove(&waiter);
    }
    self._guard.unlock();

    // Re-acquire the protecting lock and restore the caller's interrupt mask.
    lock.lock();
    arch.intr.setMask(ie);

    if (mode == .interruptible) {
        if (!signaled) return Error.Interrupted;
    }
}

/// Return type of a wait.
pub fn Result(comptime mode: sched.BlockMode) type {
    return switch (mode) {
        .interruptible => Error!void,
        .uninterruptible => void,
    };
}

/// Thread blocked on a condition variable.
const Waiter = struct {
    /// Waiting thread.
    thread: *Thread,
    /// Whether the waiter has been removed from the list.
    signaled: bool = false,
    /// List head.
    head: List.Head = .{},

    const List = common.typing.InlineDoublyLinkedList(Waiter, "head");
};

// =============================================================
// Imports
// =============================================================

const common = @import("common");
const rtt = common.rtt;
const arch = @import("arch").impl;
const urd = @import("urthr");
const sched = urd.sched;
const thread = urd.task.thread;
const Thread = thread.Thread;
const SpinLock = @import("SpinLock.zig");
