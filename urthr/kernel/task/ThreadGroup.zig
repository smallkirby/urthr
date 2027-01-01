//! Shared state for a thread group (process).
//!
//! All threads sharing a TGID hold a reference to the same this struct.

const Self = @This();

/// Live children forked by any thread in this group.
///
/// Protected by `zombie_lock`.
children: thread.ChildrenList = .{},
/// Condition variable any thread in this group blocks on to wait for the child to exit.
child_exit_cv: CondVar = .{},

/// Signal that stopped this group, or null if it is not stopped.
_stop_signal: ?Signal = null,
/// Job control state change not yet reported to the parent.
_wait_report: ?JobChange = null,
/// Whether the parent has not yet been notified of the child's resume.
_pending_signal_resume: bool = false,
/// Condition variable stopped members sleep on.
_resume_cv: CondVar = .{},

/// Reference count.
///
/// The group is freed when it drops to zero.
_refcnt: usize = 1,
/// The original thread on creation of this group.
///
/// This field is never reassigned even if the thread exits before the rest of the group.
/// So leader's TID is always equal to the group's TGID.
_leader: *Thread,
/// Live, not yet exited, members of this group.
_members: MemberList = .{},

/// Exit action to be taken when this group terminates.
_exit_action: ExitAction = .none,
/// Serialize access to `_exit_action`.
_exit_lock: SpinLock = .{},

/// TGID of this group.
///
/// Equal to the leader's TID.
_tgid: thread.Tgid,
/// TGID of the parent of this group.
_ppid: thread.Tgid,
/// Process group ID of this group.
_pgid: thread.Pgid,
/// Session ID of this group.
_sid: thread.Sid,
/// Credential of this group.
_credential: Credential = .{},
/// Absolute path of the executable running as this group.
_exe_path: ?[]const u8 = null,
/// Command line of this group.
_cmdline: ?[]const u8 = null,

/// Raw timer count at which this group was created.
_start_ticks: u64,
/// CPU time consumed by members that have already exited.
_exited_times: thread.CpuTimes = .{},
/// CPU time consumed by children that have been waited-for and terminated.
_children_times: thread.CpuTimes = .{},

/// List node for the process table.
_pt_node: PTable.Node = .{},

/// Protects fields of this struct.
_lock: SpinLock = .{},

/// List of threads sharing the same thread group.
pub const MemberList = typing.InlineDoublyLinkedList(Thread, "tg_sibling");

/// Tree of processes keyed by TGID.
pub const PTable = common.RbTree(Self, "_pt_node", cmpByTgid, cmpKeyTgid);

/// Job control state change of a group.
pub const JobChange = union(enum) {
    /// Stopped by the signal.
    stopped: Signal,
    /// Resumed by signal.
    continued,
};

/// Action to be taken when a thread group terminates.
pub const ExitAction = union(enum) {
    /// Thread group is live and no action is needed.
    none,
    /// Thread group is being exited with this exit status.
    exit: thread.ExitStatus,
    /// Thread group is being replaced by a new executable.
    /// This thread is the caller of exec and all other threads in the group are terminated.
    exec: *Thread,
};

/// Maximum length of the recorded command line.
pub const cmdline_max = 512;

/// Create a new thread group whose sole member and leader is `leader`.
///
/// The caller is responsible for adding `leader` to `members` once it has been fully initialized.
pub fn new(allocator: Allocator, leader: *Thread, tgid: thread.Tgid, ppid: thread.Tgid, pgid: thread.Pgid, sid: thread.Sid) Allocator.Error!*Self {
    const self = try allocator.create(Self);
    self.* = .{
        ._leader = leader,
        ._tgid = tgid,
        ._ppid = ppid,
        ._pgid = pgid,
        ._sid = sid,
        ._start_ticks = urd.time.getTicks(),
    };
    return self;
}

/// Get the TGID of the parent of this group.
pub fn getPpid(self: *const Self) thread.Tgid {
    return self._ppid;
}

/// Set the TGID of the parent of this group.
pub fn setPpid(self: *Self, ppid: thread.Tgid) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._ppid = ppid;
}

/// Get the process group ID.
pub fn getPgid(self: *const Self) thread.Pgid {
    return self._pgid;
}

/// Set the process group ID.
pub fn setPgid(self: *Self, pgid: thread.Pgid) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._pgid = pgid;
}

/// Get the session ID.
pub fn getSid(self: *const Self) thread.Sid {
    return self._sid;
}

/// Set the session ID.
pub fn setSid(self: *Self, sid: thread.Sid) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._sid = sid;
    self._pgid = sid;
}

/// Get the copy of credential of this group.
pub fn getCredential(self: *const Self) Credential {
    return self._credential;
}

/// Set the credential of this group.
pub fn setCredential(self: *Self, credential: Credential) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._credential = credential;
}

/// Copy the absolute path of the executable running as this group into the buffer.
///
/// Returns the number of bytes written, or null if no executable path is recorded.
pub fn getExePath(self: *Self, buf: []u8) ?usize {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    const path = self._exe_path orelse return null;
    const n = @min(path.len, buf.len);
    @memcpy(buf[0..n], path[0..n]);
    return n;
}

/// Set the absolute path of the executable running as this group.
pub fn setExePath(self: *Self, allocator: Allocator, path: []const u8) Allocator.Error!void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    const copy = try allocator.dupe(u8, path);
    if (self._exe_path) |old| allocator.free(old);
    self._exe_path = copy;
}

/// Get the current working directory of this group.
///
/// Returns null if the group has no living thread.
/// Caller owns the returned path and is responsible for freeing it.
pub fn getCwd(self: *Self) ?urd.fs.Path {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var it = self._members.iter();
    const th = it.next() orelse return null;
    return th.fs.info.getCwd();
}

/// Copy the command line of this group into the buffer.
///
/// Returns the number of bytes written, or null if no command line is recorded.
pub fn getCmdline(self: *Self, buf: []u8) ?usize {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    const cmdline = self._cmdline orelse return null;
    const n = @min(cmdline.len, buf.len);
    @memcpy(buf[0..n], cmdline[0..n]);
    return n;
}

/// Copy the command line of another group into this group.
pub fn copyCmdlineFrom(self: *Self, allocator: Allocator, src: *Self) Allocator.Error!void {
    const copy = blk: {
        const ie = src._lock.lockDisableIrq();
        defer src._lock.unlockRestoreIrq(ie);
        const cmdline = src._cmdline orelse return;
        break :blk try allocator.dupe(u8, cmdline);
    };

    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    if (self._cmdline) |old| {
        allocator.free(old);
    }
    self._cmdline = copy;
}

/// Replace the executable image information of this group.
///
/// Ownership of strings of arguments are transferred.
pub fn setImageInfo(self: *Self, exe: []const u8, cmdline: []const u8, allocator: Allocator) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    if (self._exe_path) |old| {
        allocator.free(old);
    }
    if (self._cmdline) |old| {
        allocator.free(old);
    }

    self._exe_path = exe;
    self._cmdline = cmdline;
}

/// Increment the reference count to share this thread group.
pub fn ref(self: *Self) *Self {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._refcnt += 1;
    return self;
}

/// Decrement the reference count, freeing the group when it reaches zero.
pub fn deref(self: *Self, allocator: Allocator) void {
    const ie = self._lock.lockDisableIrq();
    self._refcnt -= 1;
    const last = self._refcnt == 0;
    self._lock.unlockRestoreIrq(ie);

    if (!last) return;

    // No other thread can reach this group anymore.
    if (self._exe_path) |path| {
        allocator.free(path);
    }
    if (self._cmdline) |cmdline| {
        allocator.free(cmdline);
    }
    allocator.destroy(self);
}

/// Get the CPU time consumed by all threads in this group, including exited members.
///
/// The value does not include the time of waited-for terminated children.
pub fn getCpuTimes(self: *Self) thread.CpuTimes {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var total = self._exited_times;
    var it = self._members.iter();
    while (it.next()) |th| {
        total.add(th.cpu.times);
    }
    return total;
}

/// Get the CPU time consumed by all waited-for terminated children of this group.
pub fn getChildrenCpuTimes(self: *Self) thread.CpuTimes {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    return self._children_times;
}

/// Get the CPU time of this fully exited group.
///
/// This function must be called only for a fully exited group.
/// The value includes the CPU time of all threads in this group and all waited-for terminated children.
pub fn getFinalCpuTimes(self: *Self) thread.CpuTimes {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var total = self._exited_times;
    total.add(self._children_times);
    return total;
}

/// Add the CPU time of a waited-for terminated child to this group.
pub fn accountChild(self: *Self, times: thread.CpuTimes) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._children_times.add(times);
}

/// Account the final CPU time of an exited member thread into this group.
///
/// The member must have been switched out and removed from the live members.
pub fn accountExited(self: *Self, th: *const Thread) void {
    rtt.expect(th.state == .moribund or th.state == .dead);
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._exited_times.add(th.cpu.times);
}

/// Get a thread leader whose TID is equal to this group's TGID.
pub fn getLeader(self: *const Self) *Thread {
    return self._leader;
}

/// Replace the current thread leader with a new thread.
pub fn replaceLeader(self: *Self, new_leader: *Thread) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    rtt.expect(self._leader != new_leader);
    rtt.expect(self.isAloneLocked(new_leader));
    rtt.expectEqual(.zombie, self._leader.state);
    rtt.expectEqual(new_leader, self._members.first);
    self._leader = new_leader;
}

/// Get the TGID of this group.
pub fn getTgid(self: *const Self) thread.Tgid {
    return self._tgid;
}

/// Add a fully-initialized thread to this group's live members.
pub fn addMember(self: *Self, th: *Thread) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._members.append(th);
}

/// Remove the thread from this group's live members.
///
/// Returns whether the thread was the last live member.
pub fn leave(self: *Self, th: *Thread) bool {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    self._members.remove(th);
    return self._members.isEmpty();
}

/// Find a live member of this group with the given TID.
pub fn findMember(self: *Self, tid: thread.Id) ?*Thread {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var it = self._members.iter();
    while (it.next()) |th| {
        if (th.id == tid) return th;
    } else return null;
}

/// Count all live members of this group.
pub fn countMembers(self: *Self) usize {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var total: usize = 0;
    var it = self._members.iter();
    while (it.next()) |_| total += 1;
    return total;
}

/// Count live members of this group in the given state.
pub fn countMembersIn(self: *Self, state: thread.State) usize {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var total: usize = 0;
    var it = self._members.iter();
    while (it.next()) |th| {
        if (th.state == state) total += 1;
    }
    return total;
}

/// Request all threads in this group to exit with the given status.
///
/// Threads in this group will terminate cooperatively in the checkpoints.
pub fn beginExit(self: *Self, status: thread.ExitStatus) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    self.setExitAction(.{ .exit = status });
    self._stop_signal = null;
    self._resume_cv.broadcast();

    var it = self._members.iter();
    while (it.next()) |th| sched.interrupt(th);
}

/// Request all threads in this group to prepare for exec.
///
/// Only `caller` is kept alive and all other threads will terminate cooperatively in the checkpoints.
///
/// Returns false if the group is already being exited or prepared for exec.
pub fn beginExec(self: *Self, caller: *Thread) bool {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    if (self.getExitAction() != .none) {
        return false;
    }

    self.setExitAction(.{ .exec = caller });
    self._stop_signal = null;
    self._resume_cv.broadcast();

    var it = self._members.iter();
    while (it.next()) |th| if (th != caller) sched.interrupt(th);

    return true;
}

/// Finalize the exec preparation for the caller.
///
/// Caller must ensure that all other threads have exited.
///
/// Returns false if the group is not in the exec preparation state.
pub fn endExec(self: *Self, caller: *Thread) bool {
    const ie = self._exit_lock.lockDisableIrq();
    defer self._exit_lock.unlockRestoreIrq(ie);
    switch (self._exit_action) {
        .exec => |th| if (th != caller) @panic("corrupted exec state"),
        else => return false,
    }
    self._exit_action = .none;
    return true;
}

/// Block until all threads in this group except the caller to exit.
///
/// Returns false if the group is being exited
/// and cannot wait to be alone since the `caller` also needs to exit.
pub fn waitAlone(self: *Self, caller: *Thread) bool {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    while (true) {
        if (self.getExitAction() == .exit) {
            return false;
        }
        if (self.isAloneLocked(caller)) {
            return true;
        }
        self._resume_cv.wait(&self._lock, .uninterruptible);
    }
}

/// Check if the caller is the only thread in this group.
fn isAloneLocked(self: *Self, caller: *Thread) bool {
    rtt.expect(self._lock.isLocked());

    var it = self._members.iter();
    while (it.next()) |th| {
        if (th != caller) return false;
    }

    // Thread may be running on its stack even after it left the group.
    // So check if at least leader is ensured to be never rescheduled.
    const im_leader = caller == self._leader;
    return im_leader or self._leader.state == .zombie;
}

/// Set the actions to be taken when this group exits.
fn setExitAction(self: *Self, action: ExitAction) void {
    const ie = self._exit_lock.lockDisableIrq();
    defer self._exit_lock.unlockRestoreIrq(ie);
    self._exit_action = action;
}

/// Called when an exited non-last member thread has been switched out.
///
/// The member is ensured to be never scheduled again.
pub fn notifyMemberDead(self: *Self, th: *Thread) void {
    rtt.expectEqual(.dead, th.state);
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    // Leader waits for being reaped by the caller of exec as zombie.
    if (th == self._leader) {
        th.state = .zombie;
    }

    self._resume_cv.broadcast();
}

/// Get the actions to be taken to exit this group.
///
/// When `none` is returned, no action is needed.
pub fn getExitAction(self: *Self) ExitAction {
    const ie = self._exit_lock.lockDisableIrq();
    defer self._exit_lock.unlockRestoreIrq(ie);
    return self._exit_action;
}

/// Consume the pending stop signal of the member and stop every member of this group.
///
/// Returns false if the signal is no longer pending,
/// or if the group is already stopped or exiting.
pub fn stop(self: *Self, th: *Thread, signo: Signal) bool {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    // Checked under the lock so that SIGCONT can't discard pending signals.
    const bit = @as(signal.Mask, 1) << @intCast(@backingInt(signo) - 1);
    if (th.sigstate.pending & bit == 0) {
        return false;
    }
    th.sigstate.pending &= ~bit;

    // Check if already stopped or being exiting.
    switch (self.getExitAction()) {
        .exit => return false,
        .exec => |caller| if (th != caller) return false,
        .none => {},
    }
    if (self._stop_signal != null) {
        return false;
    }

    self._stop_signal = signo;
    self._wait_report = .{ .stopped = signo };
    self._pending_signal_resume = false;

    var it = self._members.iter();
    while (it.next()) |m| sched.interrupt(m);
    return true;
}

/// Resume the stopped group.
///
/// Does nothing if the group is not stopped.
///
/// `report` indicates whether the parent should be notified of the resume.
pub fn cont(self: *Self, report: bool) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    if (self._stop_signal == null) {
        return;
    }
    self._stop_signal = null;

    if (report) {
        self._wait_report = .continued;
        self._pending_signal_resume = true;
    }
    self._resume_cv.broadcast();
}

/// Whether the group is stopped.
pub fn isStopped(self: *const Self) bool {
    return self._stop_signal != null;
}

/// Block the current thread while the group is stopped.
pub fn waitWhileStopped(self: *Self) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    while (self._stop_signal != null) {
        self._resume_cv.wait(&self._lock, .uninterruptible);
    }
}

/// Claim the pending notification of the resume.
///
/// Caller is responsible for notifying the parent if this returns true.
pub fn takeResumeNotice(self: *Self) bool {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);
    defer self._pending_signal_resume = false;
    return self._pending_signal_resume;
}

/// Consume the state change to report.
///
/// Returns null if there is no pending change or it is not requested.
pub fn takeWaitReport(self: *Self, stopped: bool, continued: bool) ?JobChange {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    const report = self._wait_report orelse {
        return null;
    };
    const wanted = switch (report) {
        .stopped => stopped,
        .continued => continued,
    };
    if (!wanted) {
        return null;
    }

    self._wait_report = null;
    return report;
}

/// Discard the pending signals of every member.
pub fn discardPending(self: *Self, mask: signal.Mask) void {
    const ie = self._lock.lockDisableIrq();
    defer self._lock.unlockRestoreIrq(ie);

    var it = self._members.iter();
    while (it.next()) |th| th.sigstate.pending &= ~mask;
}

/// Get the raw timer count at which this group was created.
pub fn getStartTicks(self: *const Self) u64 {
    return self._start_ticks;
}

/// Compare two thread groups by TGID.
fn cmpByTgid(a: *const Self, b: *const Self) std.math.Order {
    return std.math.order(a._tgid, b._tgid);
}

/// Compare a TGID to a thread group by TGID.
fn cmpKeyTgid(tgid: thread.Tgid, g: *const Self) std.math.Order {
    return std.math.order(tgid, g._tgid);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const typing = common.typing;
const urd = @import("urthr");
const sched = urd.sched;
const SpinLock = urd.sync.SpinLock;
const CondVar = urd.sync.CondVar;
const thread = @import("thread.zig");
const signal = @import("signal.zig");
const Signal = signal.Signal;
const Thread = thread.Thread;
const Credential = @import("Credential.zig");
