//! Mutex primitive.

const Self = @This();

/// Lock protecting fields.
_guard: SpinLock = .{},
/// Whether the mutex is currently held.
_locked: bool = false,
/// Signaled when the mutex is released.
_cv: CondVar = .{},

pub const Error = error{
    /// The wait was interrupted.
    Interrupted,
};

/// Acquire the mutex, blocking the current thread while it is held by another thread.
pub fn lock(self: *Self) void {
    self.lockImpl(.uninterruptible);
}

/// Release the mutex.
pub fn unlock(self: *Self) void {
    const ie = self._guard.lockDisableIrq();
    defer self._guard.unlockRestoreIrq(ie);

    self._locked = false;
    self._cv.signal();
}

/// Check if the mutex is currently held by any thread.
///
/// Note that this does not guarantee that the mutex will remain unlocked after this function.
/// Even if this mutex is locked by another thread, this function returns `true`.
pub fn isLocked(self: *const Self) bool {
    return self._locked;
}

/// Return type of a wait.
pub fn Result(comptime mode: sched.BlockMode) type {
    return switch (mode) {
        .interruptible => Error!void,
        .uninterruptible => void,
    };
}

fn lockImpl(self: *Self, comptime mode: sched.BlockMode) Result(mode) {
    const ie = self._guard.lockDisableIrq();
    defer self._guard.unlockRestoreIrq(ie);

    while (self._locked) {
        switch (mode) {
            .interruptible => try self._cv.wait(&self._guard, mode),
            .uninterruptible => self._cv.wait(&self._guard, mode),
        }
    }
    self._locked = true;
}

/// Mutex whose wait can be interrupted.
pub const Interruptible = struct {
    _mutex: Self = .{},

    /// Acquire the mutex, blocking the current thread while it is held by another thread.
    ///
    /// Returns error when interrupted, and the mutex is not acquired.
    pub fn lock(self: *Interruptible) CondVar.Error!void {
        return self._mutex.lockImpl(.interruptible);
    }

    /// Release the mutex.
    pub fn unlock(self: *Interruptible) void {
        self._mutex.unlock();
    }
};

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const sched = urd.sched;
const CondVar = @import("CondVar.zig");
const SpinLock = @import("SpinLock.zig");
