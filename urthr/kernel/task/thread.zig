/// Thread instance.
pub const Thread = struct {
    /// Thread ID.
    id: Id,

    /// Thread name.
    name: []const u8,
    /// Thread state.
    state: State,
    /// Thread stack pointer.
    sp: usize,
    /// Stack memory region.
    stack: ?[]u8 = null,
    /// Arch-specific FPU state.
    fpu: ?*anyopaque = null,

    /// Exit status of this thread. Valid only when the state is `dead`.
    exit_status: ExitStatus = .{ .code = 0 },
    /// Completion to signal on exit or execve when created by a vfork.
    vfork_done: ?*VforkWaiter = null,

    /// User address to clear and futex-wake on exit.
    clear_child_tid: ?*u32 = null,
    /// Signal handling state.
    sigstate: signal.State,

    /// Parent's thread group
    ///
    /// Stays valid even after the specific thread that created this thread has exited.
    ///
    /// null for the idle thread and non-leader members of a thread group.
    parent: ?*task.ThreadGroup = null,
    /// Link node in the parent group's children list.
    sibling: ChildrenList.Head = .{},

    /// Thread group this thread belongs to.
    ///
    /// Shared by all threads in the same thread group.
    group: *task.ThreadGroup,
    /// Link node for thread group members list.
    tg_sibling: task.ThreadGroup.MemberList.Head = .{},

    /// This thread needs to be rescheduled.
    need_resched: bool = false,
    /// Real-time interval timer.
    itimer: urd.task.Itimer = .{},
    /// CPU time accounting.
    cpu: CpuAccount = .{},
    /// CPU affinity mask.
    affinity: task.CpuMask = std.math.maxInt(task.CpuMask),
    /// Nice value.
    /// TODO: not used.
    nice: Nice = 0,

    /// Memory manager.
    vmm: *task.Vmm,
    /// File system information.
    fs: ThreadFs,

    /// Thread list node.
    head: ThreadList.Head = .{},
};

/// Default stack size for threads.
pub const default_stack_size = 64 * 1024; // 64 KiB

/// Thread ID type.
///
/// This value is purely unique for each thread until wrapped around.
pub const Id = u32;
/// Thread group ID type.
///
/// This is PID from userspace perspective.
/// For single-threaded processes this equals the thread ID.
pub const Tgid = u32;
/// Process group ID.
///
/// Collection of one or more threads that can receive signals together (job).
pub const Pgid = u32;
/// Session ID.
///
/// Collection of one or more process groups.
/// Shares only one controlling terminal by threads in the same session.
/// Cannot join a process group from a different session.
pub const Sid = u32;

/// CPU time in raw timer ticks.
pub const CpuTimes = struct {
    /// Time spent in userland.
    user: u64 = 0,
    /// Time spent in kernel.
    sys: u64 = 0,

    /// Accumulate CPU time.
    pub fn add(self: *CpuTimes, other: CpuTimes) void {
        self.user += other.user;
        self.sys += other.sys;
    }

    /// Get the total CPU time.
    pub fn total(self: CpuTimes) u64 {
        return self.user + self.sys;
    }
};

/// CPU time state of a thread.
pub const CpuAccount = struct {
    /// Accumulated CPU time.
    times: CpuTimes = .{},
    /// Current execution mode for CPU time accounting.
    mode: ExecMode = .kernel,
    /// Raw timer ticks when this thread last started executing.
    last_exec_start: u64 = 0,
};

/// Mode in which a thread consumes CPU time.
pub const ExecMode = enum {
    /// Executing userland code.
    user,
    /// Executing in kernel.
    kernel,
};

/// Thread state.
pub const State = enum {
    /// Thread is currently running or ready in the runqueue.
    running,
    /// Thread is blocked, waiting for an event.
    blocked,
    /// Thread is blocked, waiting for an event,
    /// but also can be woken up when interrupted.
    interruptible,
    /// Thread has finished execution as the last member of the group,
    /// and waiting to become zombie after switched-out.
    moribund,
    /// Thread has finished execution but is waiting for the parent to collect.
    /// This can be either a group leader or a non-leader member.
    /// This thread is never rescheduled.
    zombie,
    /// Thread has finished execution as a member of the group that still has other live members,
    /// and waits to be cleaned up.
    ///
    /// Non-leader is cleaned right after switched-out.
    /// Leader is kept until the last member exits.
    dead,
};

/// Exit status.
pub const ExitStatus = union(enum) {
    /// Normal exit status.
    code: i32,
    /// Signal that terminated this thread.
    signal: Signal,

    /// Exit status 0.
    pub const zero = ExitStatus{ .code = 0 };
};

/// Nice value.
///
/// Larger value means lower priority.
pub const Nice = i8;
/// Minimum (highest priority) nice value.
pub const nice_min: Nice = -20;
/// Maximum (lowest priority) nice value.
pub const nice_max: Nice = 19;

/// Wait-queue used by a parent to wait for a vfork-cloned child.
pub const VforkWaiter = struct {
    /// Lock protecting this completion.
    lock: SpinLock = .{},
    /// Queue the parent waits on.
    cv: CondVar = .{},
    /// Set when the child has exited or called execve.
    done: bool = false,

    /// Mark as completed and wake the waiting parent.
    pub fn complete(self: *VforkWaiter) void {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        self.done = true;
        self.cv.signal();
    }

    /// Block until the child signals completion.
    pub fn wait(self: *VforkWaiter) void {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        while (!self.done) {
            self.cv.wait(&self.lock, .uninterruptible);
        }
    }
};

/// Thread FS information.
pub const ThreadFs = struct {
    /// FS information.
    info: *FsInfo,
    /// File descriptor table.
    fdtbl: *FdTable,
};

/// FS information possibly shared among threads.
pub const FsInfo = struct {
    /// Root directory of this thread.
    root: urd.fs.Path,
    /// Current working directory of this thread.
    cwd: urd.fs.Path,
    /// File mode creation mask.
    umask: urd.fs.FileMode = .default,
    /// Number of threads sharing this instance.
    refcnt: usize = 1,
    /// Protects access to this instance.
    _lock: SpinLock = .{},

    /// Create a new instance.
    ///
    /// Takes over the caller's references to `root` and `cwd`.
    pub fn new(allocator: Allocator, root: urd.fs.Path, cwd: urd.fs.Path) Allocator.Error!*FsInfo {
        const self = try allocator.create(FsInfo);
        self.* = .{ .root = root, .cwd = cwd };
        return self;
    }

    /// Get the root directory.
    ///
    /// Caller must call `put()` for the returned path after use.
    pub fn getRoot(self: *FsInfo) urd.fs.Path {
        const ie = self._lock.lockDisableIrq();
        defer self._lock.unlockRestoreIrq(ie);
        return self.root.get();
    }

    /// Get the current working directory.
    ///
    /// Caller must call `put()` for the returned path after use.
    pub fn getCwd(self: *FsInfo) urd.fs.Path {
        const ie = self._lock.lockDisableIrq();
        defer self._lock.unlockRestoreIrq(ie);
        return self.cwd.get();
    }

    /// Replace the current working directory.
    ///
    /// Takes over the caller's reference to `path`.
    pub fn setCwd(self: *FsInfo, path: urd.fs.Path) void {
        const ie = self._lock.lockDisableIrq();
        const old = self.cwd;
        self.cwd = path;
        self._lock.unlockRestoreIrq(ie);
        old.put();
    }

    /// Increment the reference count to share this instance.
    pub fn ref(self: *FsInfo) *FsInfo {
        const ie = self._lock.lockDisableIrq();
        defer self._lock.unlockRestoreIrq(ie);
        self.refcnt += 1;
        return self;
    }

    /// Create an independent copy of this instance.
    pub fn clone(self: *FsInfo, allocator: Allocator) Allocator.Error!*FsInfo {
        const copy = try allocator.create(FsInfo);

        const ie = self._lock.lockDisableIrq();
        defer self._lock.unlockRestoreIrq(ie);
        copy.* = .{
            .root = self.root.get(),
            .cwd = self.cwd.get(),
            .umask = self.umask,
        };
        return copy;
    }

    /// Drop a reference to this instance, releasing its resources once unreferenced.
    pub fn deinit(self: *FsInfo, allocator: Allocator) void {
        const ie = self._lock.lockDisableIrq();
        const last = self.refcnt == 1;
        self.refcnt -= 1;
        self._lock.unlockRestoreIrq(ie);
        if (!last) return;

        self.root.dentry.unref();
        self.cwd.dentry.unref();
        allocator.destroy(self);
    }
};

/// Thread function type.
pub const ThreadFn = *const fn (?*anyopaque) callconv(.c) void;

/// List type of threads.
pub const ThreadList = typing.InlineDoublyLinkedList(Thread, "head");

/// List type for parent's live-children list.
pub const ChildrenList = typing.InlineDoublyLinkedList(Thread, "sibling");

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const typing = common.typing;
const arch = @import("arch").impl;
const urd = @import("urthr");
const task = urd.task;
const sync = urd.sync;
const CondVar = urd.sync.CondVar;
const FdTable = urd.fs.FdTable;
const SpinLock = sync.SpinLock;
const signal = @import("signal.zig");
const Signal = signal.Signal;
