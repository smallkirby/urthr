/// Ready queue of threads.
///
/// Idle thread is not included in the ready queue and is handled separately.
var qready: ThreadList = .{};
/// Idle thread.
var idle: *Thread linksection(pcpu.section) = undefined;
/// Currently running thread.
var current: ?*Thread linksection(pcpu.section) = null;
/// Lock that must be released after new thread has been switched-in.
var pending_unlock: ?*SpinLock linksection(pcpu.section) = null;
/// Counter of disabled preemption on this core.
var preempt_disable_count: usize linksection(pcpu.section) = 0;

/// CPU time accounted on this core.
var cpu_stat: CpuStat linksection(pcpu.section) = .{};
/// Number of context switches on this core.
var ctxt_count: u64 linksection(pcpu.section) = 0;

/// Bitmask of cores running their idle thread.
var idle_cores: CpuMask = 0;

/// Spin lock for scheduler and thread management.
var lock: SpinLock = .{};
/// Thread ID assigned to the next created thread.
var id_next: thread.Id = 1;

pub const Error = error{
    /// Invalid argument provided.
    InvalidArgument,
    /// Memory allocation failed.
    OutOfMemory,
};

/// Initialize the scheduler.
///
/// Currently running context is set to the idle thread.
pub fn initLocal() Allocator.Error!void {
    const allocator = urd.mem.bin;

    // Create the idle thread.
    const th = try allocator.create(Thread);
    errdefer allocator.destroy(th);
    const vmm = try urd.task.Vmm.new(allocator, urd.mem.getKernelPageTable());
    errdefer vmm.release(allocator);

    // Create a new thread group for the idle thread.
    const group = try urd.task.ThreadGroup.new(allocator, th, 0, 0, 0, 0);
    errdefer group.deref(allocator);
    const handlers = try urd.task.signal.Handlers.new(allocator);
    errdefer handlers.deinit(allocator);

    th.* = .{
        .id = 0,
        .name = "idle", // TODO: should be unique per core.
        .state = .running,
        .sp = undefined,
        .fpu = try arch.thread.initFpu(allocator),
        .vmm = vmm,
        .fs = undefined, // filled later on fs subsystem initialization.
        .sigstate = .{ .handlers = handlers },
        .group = group,
    };
    group.addMember(th);
    pcpu.ptr(&idle).* = th;

    // Set the idle thread as the current thread.
    setCurrent(th);
}

/// Start the scheduler of this core.
pub fn start() !void {
    rtt.expectEqual(getIdle(), getCurrent());

    // Start sampling the call stack for profiling.
    try sperf.startSampling();

    // Initialize idle thread runtime accounting.
    getCurrent().cpu.last_exec_start = arch.timer.getCount();

    // The idle thread is running at this point.
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);
    setIdle(true);
}

/// Add a thread to the ready queue.
pub fn enqueue(th: *Thread) void {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    th.state = .running;
    qready.append(th);

    kickIdleCore(th);
}

/// Record whether this core is running its idle thread.
fn setIdle(is_idle: bool) void {
    rtt.expect(lock.isLocked());

    if (is_idle)
        idle_cores |= getCurrentCoreBit()
    else
        idle_cores &= ~getCurrentCoreBit();
}

/// Wake up an idle core eligible to run the thread.
///
/// Does nothing if no other core is idle.
fn kickIdleCore(th: *Thread) void {
    rtt.expect(lock.isLocked());

    const self_bit = getCurrentCoreBit();
    const candidates = idle_cores & th.affinity & ~self_bit;
    if (candidates == 0) return;

    const cpu = @ctz(candidates);
    idle_cores &= ~(@as(CpuMask, 1) << @intCast(cpu));
    urd.ipi.sendReschedule(cpu);
}

/// Get the logical core ID bit of the current core.
inline fn getCurrentCoreBit() CpuMask {
    return @as(CpuMask, 1) << @intCast(urd.smp.getLogicalCoreId());
}

/// Set the CPU affinity mask of a thread.
///
/// Marks the thread as needing rescheduling so that it's immediately migrated to eligible cores.
pub fn setAffinity(th: *Thread, mask: CpuMask) void {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    th.affinity = mask;
    th.need_resched = true;
}

/// Enqueue a thread only if it is currently blocked.
///
/// If the thread is not blocked, nop.
pub fn wake(th: *Thread) void {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    if (th.state == .blocked or th.state == .interruptible) {
        wakeLocked(th);
    }
}

/// Wake a thread only if it is blocked in an interruptible wait.
///
/// NOP if the thread is not in an interruptible state,
/// or if there is no reason to interrupt it.
pub fn interrupt(th: *Thread) void {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    if (th.state == .interruptible and signal.shouldInterrupt(th)) {
        wakeLocked(th);
    }
}

/// Move a blocked thread to the ready queue.
fn wakeLocked(th: *Thread) void {
    rtt.expect(lock.isLocked());

    th.state = .running;
    qready.append(th);
    markNeedResched();
    kickIdleCore(th);
}

/// Yield the current thread to allow other threads to run.
pub fn reschedule() void {
    rescheduleImpl(null, .running, null);
}

/// Whether a block can be interrupted.
pub const BlockMode = enum {
    /// Woken up when interrupted, in addition to the awaited event.
    interruptible,
    /// Woken up only by the awaited event.
    uninterruptible,
};

/// Put the current thread to sleep.
///
/// Returns immediately if `woken` is already set.
///
/// Marks the current thread as blocked before switching.
pub fn blockCurrentCheckWoken(woken: *const std.atomic.Value(bool), mode: BlockMode) void {
    const state: thread.State = switch (mode) {
        .interruptible => .interruptible,
        .uninterruptible => .blocked,
    };
    rescheduleImpl(null, state, woken);
}

/// Put the current thread to sleep.
///
/// Marks the current thread as blocked before switching.
///
/// The lock is released on return.
pub fn blockCurrent(caller_lock: ?*SpinLock, mode: BlockMode) void {
    const state: thread.State = switch (mode) {
        .interruptible => .interruptible,
        .uninterruptible => .blocked,
    };
    rescheduleImpl(caller_lock, state, null);
}

/// Exit the current thread.
pub fn exitCurrent(state: thread.State) noreturn {
    rtt.expect(state == .dead or state == .moribund);

    rescheduleImpl(null, state, null);

    // This thread should not be scheduled again.
    unreachable;
}

/// Halt this core until the next interrupt.
///
/// Returns immediately if the current thread is being requested to be rescheduled.
pub fn halt() void {
    // Needs IRQ disabled to atomically check the reschedule flag.
    const ie = arch.intr.maskAll();
    defer arch.intr.setMask(ie);

    if (!getCurrent().need_resched) {
        arch.wfi();
    }
}

/// Check if the current thread needs to be rescheduled and yield if possible.
pub fn shouldReschedule() bool {
    if (pcpu.get(&preempt_disable_count) != 0) return false;
    return if (getCurrentNullable()) |c| c.need_resched else false;
}

/// Disable context switching on this core.
///
/// This does not mask IRQs.
pub fn preemptDisable() void {
    const ie = arch.intr.maskAll();
    defer arch.intr.setMask(ie);

    pcpu.ptr(&preempt_disable_count).* += 1;
}

/// Re-enable context switching on this core.
pub fn preemptEnable() void {
    const ie = arch.intr.maskAll();
    defer arch.intr.setMask(ie);

    const count = pcpu.ptr(&preempt_disable_count);
    rtt.expect(count.* > 0);
    count.* -= 1;
}

/// Mark the current thread as running in kernel.
pub fn enterKernel() void {
    setExecMode(.kernel);
}

/// Mark the current thread as returning to userland.
pub fn leaveKernel() void {
    setExecMode(.user);
}

fn setExecMode(mode: thread.ExecMode) void {
    const ie = arch.intr.maskAll();
    defer arch.intr.setMask(ie);

    accountRuntime();
    getCurrent().cpu.mode = mode;
}

/// Mark the currently running thread as needing rescheduling.
pub fn markNeedResched() void {
    getCurrent().need_resched = true;
}

/// Top of the given thread's kernel stack, or 0 if it has none.
fn kstackTopOf(th: *Thread) usize {
    return if (th.stack) |kstack| @intFromPtr(kstack.ptr) + kstack.len else 0;
}

/// Select the next thread to run and switch to it.
///
/// If the caller lock is provided, it is released after the current thread has been switched-out.
///
/// If `skip` is provided and points to a true value, returns immediately.
fn rescheduleImpl(caller_lock: ?*SpinLock, next_state: thread.State, skip: ?*const std.atomic.Value(bool)) void {
    const ie = lock.lockDisableIrq();
    if (caller_lock) |l| rtt.expect(l.isLocked());

    if (skip) |s| if (s.load(.acquire)) {
        return lock.unlockRestoreIrq(ie);
    };

    // If the thread is already interrupted, early return.
    if (next_state == .interruptible and signal.shouldInterrupt(getCurrent())) {
        lock.unlock();
        if (caller_lock) |l| l.unlock();
        return arch.intr.setMask(ie);
    }

    // Get the next thread from the ready queue eligible to run on this core.
    const core_bit = getCurrentCoreBit();
    const next = pickNext();
    if (next == getIdle() and
        next_state == .running and
        getCurrent().affinity & core_bit != 0)
    {
        getCurrent().need_resched = false;
        setIdle(getCurrent() == getIdle());
        return lock.unlockRestoreIrq(ie);
    }

    const prev = blk: {
        // Account runtime before switching away from the current thread.
        accountRuntime();

        // Move the current thread to the ready queue.
        const cur = getCurrent();
        cur.state = next_state;
        cur.need_resched = false;
        if (cur.state == .running and cur != getIdle()) {
            qready.append(cur);
        }
        setCurrent(next);
        setIdle(next == getIdle());
        pcpu.ptr(&ctxt_count).* += 1;

        // Switch user-space page table if needed.
        arch.mmu.switchAddressSpace(next.vmm.as, urd.mem.page);

        // Stash the caller's lock so it can be released after switch-out.
        pcpu.ptr(&pending_unlock).* = caller_lock;

        // Switch to the next thread. IRQs remain disabled.
        break :blk arch.thread.switchContext(
            &cur.sp,
            &next.sp,
            kstackTopOf(next),
            cur,
            cur.fpu,
        );
    };

    {
        // Do deferred work for the previous thread.
        onSwitchedIn(@ptrCast(@alignCast(prev)));
    }

    // Restore IRQ mask.
    arch.intr.setMask(ie);
}

/// Called by a newly switched-in thread when a thread is switched out.
///
/// Do some deferred work for the previous thread.
export fn onSwitchedIn(prev: *Thread) callconv(.c) void {
    // Unlock scheduler and the caller's lock if provided.
    lock.unlock();
    const pending = pcpu.ptr(&pending_unlock);
    if (pending.*) |l| {
        pending.* = null;
        l.unlock();
    }

    // Do deferred work for the previous thread.
    urd.task.onSwitchedOut(prev);

    // Re-arm scheduling tick if necessary.
    updateTick();

    // Restore FPU state.
    const cur = getCurrent();
    if (cur.fpu) |f| {
        arch.thread.restoreFpu(f);
    }

    // Structured perf recording.
    if (options.enable_sperf) {
        sperf.record(.init(.sched_switch, .{
            .name = .init(cur.name),
        }));
    }

    // Update the last switch-in timestamp.
    updateLastExecTimestamp();
}

/// Pick the next thread from the ready queue eligible to run on this core.
///
/// Falls back to the idle thread if no other thread is eligible to run on this core.
fn pickNext() *Thread {
    rtt.expect(lock.isLocked());

    const core_bit = getCurrentCoreBit();

    var it = qready.iter();
    while (it.next()) |th| {
        if (th.affinity & core_bit != 0) {
            qready.remove(th);
            return th;
        }
    } else return getIdle();
}

/// Get the currently running thread.
pub fn getCurrent() *Thread {
    return getCurrentNullable().?;
}

/// Get the ISR context of the current thread.
///
/// Valid only when called from a syscall handler.
pub fn getCurrentCtx() *arch.exception.Context {
    return arch.thread.isrContextOf(getCurrent().stack.?);
}

/// Get the currently running thread, or null if no thread is running.
noinline fn getCurrentNullable() ?*Thread {
    return pcpu.get(&current);
}

/// Set the currently running thread.
fn setCurrent(th: *Thread) void {
    pcpu.ptr(&current).* = th;
}

/// Get the idle thread for this core.
fn getIdle() *Thread {
    return pcpu.get(&idle);
}

/// Get the idle thread for the specified core.
///
/// Caller must ensure that the core has been initialized, and has its idle thread.
fn getIdleFor(core: usize) *Thread {
    rtt.expect(lock.isLocked());
    rtt.expect(core < board.num_cpus);
    return pcpu.getFor(&idle, core);
}

/// Check if the specified core is currently idle.
fn isCoreIdle(core: usize) bool {
    return (idle_cores & (@as(CpuMask, 1) << @intCast(core))) != 0;
}

/// CPU time of a core in raw timer ticks.
pub const CpuStat = struct {
    /// Time spent in userland.
    user: u64 = 0,
    /// Time spent in kernel, excluding idle.
    sys: u64 = 0,
    /// Time spent in the idle thread.
    idle: u64 = 0,

    /// Accumulate CPU time.
    pub fn add(self: *CpuStat, other: CpuStat) void {
        self.user += other.user;
        self.sys += other.sys;
        self.idle += other.idle;
    }
};

/// Get the CPU time in raw timer ticks accounted on each core.
///
/// Caller must ensure that all cores have been initialized and have their idle threads set.
pub fn getCpuStats() [board.num_cpus]CpuStat {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);
    const now = arch.timer.getCount();

    var stats: [board.num_cpus]CpuStat = undefined;
    for (&stats, 0..) |*stat, core| {
        stat.* = pcpu.getFor(&cpu_stat, core);

        if (isCoreIdle(core)) {
            stat.idle += now -| getIdleFor(core).cpu.last_exec_start;
        }
    }
    return stats;
}

/// Get the CPU time in raw timer ticks accounted across all cores.
pub fn getCpuStat() CpuStat {
    var total: CpuStat = .{};
    for (getCpuStats()) |stat| {
        total.add(stat);
    }
    return total;
}

/// Count the number of context switches since boot across all cores.
pub fn getCtxtSwitchCount() u64 {
    var total: u64 = 0;
    for (0..board.num_cpus) |core| {
        total += pcpu.ptrFor(&ctxt_count, core).*;
    }
    return total;
}

/// Count runnable threads.
pub fn countRunnable() usize {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    // Count threads in the ready queue.
    var total: usize = 0;
    var it = qready.iter();
    while (it.next()) |_| total += 1;
    // Count threads currently running on each core.
    for (0..board.num_cpus) |core| {
        const cur = pcpu.getFor(&current, core) orelse continue;
        if (cur != getIdleFor(core)) total += 1;
    }
    return total;
}

// =============================================================
// Timer
// =============================================================

/// Scheduler preemption interval in microseconds.
const tick_interval_us: u64 = 10 * std.time.us_per_ms;

/// Per-CPU preemption tick timer.
///
/// This is queued only while a non-idle thread is running.
var tick_timer: time.Timer linksection(pcpu.section) = .{
    .deadline_ns = 0,
    .callback = onTimerTick,
    .interval_ns = tick_interval_us * std.time.ns_per_us,
    .fired = true,
};

/// Update the tick timer state based on the current thread.
///
/// When a non-idle thread is running, the preemption timer is armed.
/// Otherwise, the preemption timer is disarmed.
fn updateTick() void {
    const timer = pcpu.ptr(&tick_timer);
    const need_tick = getCurrent() != getIdle();

    if (need_tick and timer.fired) {
        timer.deadline_ns = time.getMonotonic() + timer.interval_ns;
        time.scheduleTimer(timer);
    } else if (!need_tick and !timer.fired) {
        _ = time.cancelTimer(timer);
    }
}

/// Scheduler preemption callback.
fn onTimerTick(_: *time.Timer) void {
    markNeedResched();
    accountRuntime();
}

/// Account the runtime of the current thread since the last timestamp.
fn accountRuntime() void {
    const cur = getCurrent();
    const now = arch.timer.getCount();
    const delta = now - cur.cpu.last_exec_start;

    // Account of the current thread's runtime.
    cur.cpu.last_exec_start = now;
    switch (cur.cpu.mode) {
        .user => cur.cpu.times.user += delta,
        .kernel => cur.cpu.times.sys += delta,
    }

    // Account of the current core's CPU time.
    const stat = pcpu.ptr(&cpu_stat);
    if (cur == getIdle()) {
        stat.idle += delta;
    } else switch (cur.cpu.mode) {
        .user => stat.user += delta,
        .kernel => stat.sys += delta,
    }
}

/// Update the last execution timestamp for the current thread.
fn updateLastExecTimestamp() void {
    getCurrent().cpu.last_exec_start = arch.timer.getCount();
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const arch = @import("arch").impl;
const options = @import("options");
const common = @import("common");
const rtt = common.rtt;
const page_size = common.mem.size_4kib;
const board = @import("board").impl;
const urd = @import("urthr");
const pcpu = urd.pcpu;
const sperf = urd.sperf;
const SpinLock = urd.sync.SpinLock;
const thread = urd.task.thread;
const signal = urd.task.signal;
const CpuMask = urd.task.CpuMask;
const Thread = thread.Thread;
const ThreadList = thread.ThreadList;
const time = @import("time.zig");
