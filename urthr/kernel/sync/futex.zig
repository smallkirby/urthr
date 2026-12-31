pub const Error = error{
    /// Address is not mapped or not aligned.
    InvalidAddress,
    /// Failed to allocate memory.
    OutOfMemory,
    /// The futex value did not match the expected value.
    NotExpected,
};

/// Result of the futex wait.
pub const WaitResult = enum {
    /// Woken up normally.
    woken,
    /// The deadline has expired.
    timeout,
    /// Interrupted.
    interrupted,
};

/// Wait for the futex at the given address.
///
/// `deadline_ns` is absolute time in nanoseconds by which the wait should time out.
pub fn wait(addr: FutexAddress, expected: usize, vmm: *Vmm, deadline_ns: ?u64) Error!WaitResult {
    const linear = try toLinear(addr, vmm);

    // Lock the futex entry list.
    const eptr = map.get(linear);
    const ie = eptr.lock.lockDisableIrq();

    // Check if the futex value matches the expected value.
    const fptr: *std.atomic.Value(FutexValue) = @ptrFromInt(linear);
    if (fptr.load(.acquire) != expected) {
        eptr.lock.unlockRestoreIrq(ie);
        return Error.NotExpected;
    }

    // Push the futex key into the entry list.
    const key = try eptr.keys.getOrAppend(linear);
    rtt.expectEqual(fptr, key.addr);

    // Add this thread to the futex waiters list.
    var waiter: FutexWaiter = .{
        .th = sched.getCurrent(),
        .key = key,
    };
    key.waiters.append(&waiter);

    // Arm the timeout.
    if (deadline_ns) |dl| {
        waiter.deadline = .{
            .deadline_ns = dl,
            .callback = wakeOnTimeout,
        };
        time.scheduleTimer(&waiter.deadline);
    }

    // Wait for the futex to be woken up.
    sched.blockCurrent(&eptr.lock, .interruptible);
    if (deadline_ns != null) {
        _ = time.cancelTimer(&waiter.deadline);
    }

    // The waiter might be requeued to another futex while sleeping.

    // Remove the waiter from the list.
    {
        // Protect the waiter entry since its key might be changed by requeue.
        const locked = lockEntryOf(&waiter);
        defer locked.entry.lock.unlockRestoreIrq(locked.ie);

        if (!waiter.removed) {
            waiter.key.waiters.remove(&waiter);
            waiter.removed = true;
            return .interrupted;
        }
    }

    return if (waiter.timed_out) .timeout else .woken;
}

/// Wake up to `max` threads waiting on the futex at the given address.
///
/// Returns the number of threads that were woken up.
pub fn wake(addr: FutexAddress, vmm: *Vmm, max: usize) Error!usize {
    const linear = try toLinear(addr, vmm);

    const eptr = map.get(linear);
    const ie = eptr.lock.lockDisableIrq();
    defer eptr.lock.unlockRestoreIrq(ie);
    const key = eptr.keys.get(linear) orelse return 0;

    var woken: usize = 0;
    while (woken < max) : (woken += 1) {
        const waiter = key.waiters.pop() orelse break;
        waiter.removed = true;
        sched.wake(waiter.th);
    }

    return woken;
}

/// Wake up to `max_wake` threads waiting on the futex at `addr`,
/// and move up to `max_requeue` of the remaining threads to the futex at `addr2`.
///
/// If `expected` is given, fails unless the futex at `addr` still contains that value.
///
/// Returns the number of threads that were woken up or moved.
pub fn requeue(addr: FutexAddress, addr2: FutexAddress, vmm: *Vmm, max_wake: usize, max_requeue: usize, expected: ?FutexValue) Error!usize {
    const linear = try toLinear(addr, vmm);
    const linear2 = try toLinear(addr2, vmm);
    const src = map.get(linear);
    const dst = map.get(linear2);

    // Lock must be taken in address order not to deadlock in concurrent opposite direction requeue.
    const first, const second =
        if (@intFromPtr(src) < @intFromPtr(dst)) .{ src, dst } else .{ dst, src };
    const ie = first.lock.lockDisableIrq();
    defer first.lock.unlockRestoreIrq(ie);
    if (first != second) second.lock.lock();
    defer if (first != second) second.lock.unlock();

    if (expected) |value| {
        const fptr: *std.atomic.Value(FutexValue) = @ptrFromInt(linear);
        if (fptr.load(.acquire) != value) {
            return Error.NotExpected;
        }
    }

    const key = src.keys.get(linear) orelse return 0;
    const key2 = try dst.keys.getOrAppend(linear2);

    // Wake up to `max_wake` threads.
    var woken: usize = 0;
    while (woken < max_wake) : (woken += 1) {
        const waiter = key.waiters.pop() orelse break;
        waiter.removed = true;
        sched.wake(waiter.th);
    }

    // Behave as if the remaining waiters are requeued to the destination.
    if (key == key2) {
        return woken + @min(key.waiters.len, max_requeue);
    }

    // Requeue up to `max_requeue` remaining waiters to the destination futex.
    var moved: usize = 0;
    while (moved < max_requeue) : (moved += 1) {
        const waiter = key.waiters.pop() orelse break;
        @atomicStore(*FutexKey, &waiter.key, key2, .release);
        key2.waiters.append(waiter);
    }

    return woken + moved;
}

// =============================================================
// Internals
// =============================================================

/// Futex hash table instance.
var map: FutexMap = .{};

/// Address of a futex in the kernel's linear address space.
const FutexAddress = usize;
/// Value of a futex.
const FutexValue = u32;

/// Futex hash table type.
const FutexMap = struct {
    const capacity = 256;

    entries: [capacity]Entry = @splat(.{}),

    pub fn get(self: *FutexMap, addr: FutexAddress) *Entry {
        const key = FutexKey{ .addr = @ptrFromInt(addr) };
        const hash = key.hash();
        const index = hash % capacity;
        return &self.entries[index];
    }

    const Entry = struct {
        /// Lock protecting the futex keys.
        lock: SpinLock = .{},
        /// Futex keys.
        keys: KeyList = .{},
    };
};

/// Key of a futex.
const FutexKey = struct {
    /// Kernel linear address of the futex.
    addr: *std.atomic.Value(FutexValue),
    /// Threads waiting on this futex.
    waiters: FutexWaiter.List = .{},

    pub fn hash(self: FutexKey) usize {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self.addr));
    }
};

/// Waiter type waiting on a futex.
const FutexWaiter = struct {
    /// Waiting thread.
    th: *Thread,
    /// Key this waiter belongs to.
    key: *FutexKey = undefined,
    /// Whether this waiter has been removed from the waiters list.
    removed: bool = false,
    /// Whether this waiter has been removed due to its deadline expired.
    timed_out: bool = false,
    /// Deadline used to time out the wait. Only valid if a deadline was given.
    deadline: time.Timer = undefined,
    /// List head.
    head: List.Head = .{},

    const List = InlineDoublyLinkedList(FutexWaiter, "head");
};

/// List type of of futex keys.
const KeyList = struct {
    _items: std.array_list.Aligned(*FutexKey, null) = .empty,

    pub fn get(self: *KeyList, addr: FutexAddress) ?*FutexKey {
        for (self._items.items) |k| {
            if (@intFromPtr(k.addr) == addr) return k;
        } else return null;
    }

    pub fn getOrAppend(self: *KeyList, addr: FutexAddress) Error!*FutexKey {
        for (self._items.items) |k| {
            if (@intFromPtr(k.addr) == addr) return k;
        }

        const key = try mem.bin.create(FutexKey);
        key.* = .{
            .addr = @ptrFromInt(addr),
            .waiters = .{},
        };
        try self._items.append(mem.bin, key);

        return key;
    }
};

/// Calculate kernel linear address of the futex at the given user address.
fn toLinear(addr: FutexAddress, vmm: *Vmm) Error!FutexAddress {
    const phys = arch.mmu.translateWalk(vmm.as, addr, mem.page) orelse {
        return Error.InvalidAddress;
    };
    if (phys % @sizeOf(FutexValue) != 0) {
        return Error.InvalidAddress;
    }
    return phys + mem.vmap.linear.start;
}

/// Lock the hash table entry the waiter currently belongs to.
fn lockEntryOf(waiter: *FutexWaiter) struct { entry: *FutexMap.Entry, ie: u64 } {
    while (true) {
        const key = @atomicLoad(*FutexKey, &waiter.key, .acquire);
        const entry = map.get(@intFromPtr(key.addr));
        const ie = entry.lock.lockDisableIrq();

        // Check if the waiter has not been requeued to another futex key under lock.
        if (key == @atomicLoad(*FutexKey, &waiter.key, .acquire)) {
            return .{ .entry = entry, .ie = ie };
        }
        // Requeued in the meantime. Retry.
        entry.lock.unlockRestoreIrq(ie);
    }
}

/// Removes the waiter paired with the given deadline from its key's waiters list to wake it up.
///
/// Runs in a hard IRQ context.
fn wakeOnTimeout(entry: *time.Timer) void {
    const waiter: *FutexWaiter = @fieldParentPtr("deadline", entry);

    const locked = lockEntryOf(waiter);
    defer locked.entry.lock.unlockRestoreIrq(locked.ie);

    if (waiter.removed) return;

    waiter.removed = true;
    waiter.timed_out = true;
    waiter.key.waiters.remove(waiter);
    sched.wake(waiter.th);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const arch = @import("arch").impl;
const common = @import("common");
const rtt = common.rtt;
const InlineDoublyLinkedList = common.typing.InlineDoublyLinkedList;
const urd = @import("urthr");
const mem = urd.mem;
const sched = urd.sched;
const time = urd.time;
const sync = urd.sync;
const SpinLock = sync.SpinLock;
const Thread = urd.task.thread.Thread;
const Vmm = urd.task.Vmm;
