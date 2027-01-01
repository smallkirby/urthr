//! Process and thread module.
//!
//! #### Transition of thread state
//!
//! - running -> blocked        : Thread blocks on an event and yields the CPU.
//! - running -> interruptible  : Same as `blocked`, but can be interruptible by signals.
//! - blocked -> running        : Thread is woken up by an event and added to the ready queue.
//! - interruptible -> running  : Thread is woken up and added to the ready queue.
//! - running -> moribund       : Last thread of a group exits and waits for being switched out.
//! - running -> dead           : Non-last thread of a group exits and waits for being switched out.
//! - moribund -> zombie        : Thread is switched out and wait for parent to reap it.
//! - dead -> zombie            : Non-last leader thread is switched out, but kept since it represents the group.
//! - dead -> (deinit)          : Non-last non-leader thread is freed immediately after switched out.
//! - zombie -> (deinit)        : Last thread is freed when the parent reaps it.
//!
//! Note that zombie leader is reaped by the last thread or the caller of exec, not by the parent.

pub const Itimer = @import("task/Itimer.zig");
pub const signal = @import("task/signal.zig");
pub const thread = @import("task/thread.zig");
pub const Vmm = @import("task/Vmm.zig");
pub const ThreadGroup = @import("task/ThreadGroup.zig");
pub const Credential = @import("task/Credential.zig");

/// Bitmask of logical CPU cores.
pub const CpuMask = u64;
comptime {
    if (board.num_cpus > @bitSizeOf(CpuMask)) {
        @compileError("CpuMask is too small to represent all cores.");
    }
}

pub const Error = error{
    /// Invalid argument provided.
    InvalidArgument,
    /// Memory allocation failed.
    OutOfMemory,
    /// There's no child process matching the given PID.
    NoChild,
    /// The operation cannot be performed, try again.
    Busy,
} || loader.Error;

/// The number of pages initially populated for user stack.
const num_initial_stack_pages = 32;
/// The number of pages reserved for user stack.
const num_total_stack_pages = 2048;
/// Base address of the user stack.
const stack_base = 0x7FFF_FF00_0000;
/// Maximum length of a path.
const path_max = 512;

/// Spin lock for scheduler and thread management.
var lock: SpinLock = .{};
/// Thread ID assigned to the next created thread.
var id_next: std.atomic.Value(thread.Id) = .init(1);

/// Dead threads waiting to be reaped by their parent.
var zombie_list: ThreadList = .{};
/// Protects the zombie list.
var zombie_lock: SpinLock = .{};

/// Initialize the task subsystem.
pub fn init() void {
    // Set #PF handler.
    arch.setPageFaultHandler(handlePageFault);
    // Set other user-mode exception handler.
    arch.setUserFaultHandler(handleUserFault);
}

/// Handle a page fault.
///
/// Backs the faulting page on demand, or delivers a signal if the access cannot be satisfied.
fn handlePageFault(far: usize, access: common.mem.AccessType, user: bool) bool {
    if (user) sched.enterKernel();
    defer if (user) sched.leaveKernel();

    const th = sched.getCurrent();

    th.vmm.faultIn(far, access) catch |err| {
        // Can't handle kernel page fault.
        if (!user) return false;

        // Send a SIGSEGV signal to the faulting thread.
        log.warn("Unhandled #PF: TGID={d} ID={d} FAR=0x{X} ACCESS={} ERR={}", .{ th.group.getTgid(), th.id, far, access, err });
        signal.pushSync(.segv, far);
    };

    return true;
}

/// Handle a CPU exception taken in user mode.
fn handleUserFault(kind: arch.exception.UserFault, addr: usize) void {
    sched.enterKernel();
    defer sched.leaveKernel();

    log.err("user fault: kind={t} addr=0x{X}", .{ kind, addr });

    // Terminate the thread by sending a signal.
    signal.pushSync(switch (kind) {
        .segv => .segv,
        .ill => .ill,
        .fpe => .fpe,
        .bus => .bus,
        .trap => .trap,
    }, addr);
}

/// Spawn a new kernel thread with the given entry function and arguments.
///
/// Entry function can have any signature.
/// The arguments are copied and passed to the entry function.
///
/// Spawned thread does not have a user context.
pub fn kspawn(filename: []const u8, entry: anytype, args: anytype) Error!*Thread {
    const cur = sched.getCurrent();
    const th = try mem.bin.create(Thread);
    errdefer mem.bin.destroy(th);
    const name = try mem.bin.dupe(u8, filename);
    errdefer mem.bin.free(name);

    // Copy arguments.
    const argv = try mem.bin.create(@TypeOf(args));
    errdefer mem.bin.destroy(argv);
    argv.* = args;

    // Define thread wrapper function.
    const Wrapper = ThreadFuncWrapper(entry, @TypeOf(args));

    // Initialize stack.
    const stack_size = thread.default_stack_size;
    const stack = try mem.page.allocBytesV(stack_size);
    errdefer mem.page.freeBytesV(stack);
    const sp = arch.thread.initStack(
        stack,
        &Wrapper.function,
        argv,
    );

    // Initialize FPU.
    const fpu = try arch.thread.initFpu(mem.bin);
    errdefer arch.thread.deinitFpu(fpu, mem.bin);

    // Create user-space page table.
    const vmm = try Vmm.new(mem.bin, mem.getKernelPageTable());
    errdefer vmm.release(mem.bin);

    // Create a new thread group for the new kernel thread.
    const id = allocateId();
    const group = try ThreadGroup.new(mem.bin, th, id, cur.group.getTgid(), id, id);
    errdefer group.deref(mem.bin);
    const handlers = try signal.Handlers.new(mem.bin);
    errdefer handlers.deinit(mem.bin);

    // Initialize FS.
    const fs = ThreadFs{
        .info = try cur.fs.info.clone(mem.bin),
        .fdtbl = try .new(mem.bin),
    };
    errdefer fs.info.deinit(mem.bin);
    errdefer fs.fdtbl.deinit(mem.bin);

    // =============================================================
    // No error can be returned after this point.

    // Initialize thread.
    th.* = .{
        .id = id,
        .name = name,
        .state = .running,
        .sp = @intFromPtr(sp.ptr) + sp.len,
        .stack = stack,
        .fpu = fpu,
        .vmm = vmm,
        .fs = fs,
        .sigstate = .{ .handlers = handlers },
        .group = group,
        .parent = cur.group.ref(),
    };
    group.addMember(th);
    registerGroup(group);

    // Register as a child of the current thread group.
    {
        const ie = zombie_lock.lockDisableIrq();
        defer zombie_lock.unlockRestoreIrq(ie);
        cur.group.children.append(th);
    }

    // Add the thread to the ready queue.
    sched.enqueue(th);

    return th;
}

/// Replace the current user process image with a new executable.
///
/// All other threads in the same thread group are terminated.
pub fn execve(
    filename: []const u8,
    args: []const []const u8,
    envs: []const []const u8,
) Error!void {
    const current = sched.getCurrent();
    const allocator = mem.bin;
    const name = try allocator.dupe(u8, filename);
    errdefer allocator.free(name);
    const comm = try allocator.dupe(u8, commOf(filename));
    errdefer allocator.free(comm);

    // Deep-copy arguments.
    const argv = try allocator.dupe([]const u8, args);
    for (argv, 0..) |*arg, i| {
        arg.* = try allocator.dupe(u8, args[i]);
    }
    errdefer {
        for (argv) |arg| allocator.free(arg);
        allocator.free(argv);
    }

    const envp = try allocator.dupe([]const u8, envs);
    for (envp, 0..) |*env, i| {
        env.* = try allocator.dupe(u8, envs[i]);
    }
    errdefer {
        for (envp) |env| allocator.free(env);
        allocator.free(envp);
    }

    // Replace VM.
    const old_vm = current.vmm;
    const new_vm = try Vmm.new(allocator, mem.getKernelPageTable());
    current.vmm = new_vm;
    arch.mmu.switchAddressSpace(new_vm.as, mem.page);
    // Rollback VM on failure.
    errdefer {
        current.vmm = old_vm;
        arch.mmu.switchAddressSpace(old_vm.as, mem.page);
        new_vm.release(allocator);
    }

    // Setup user image.
    const uimg = try setupUserImage(current, name, argv, envp);
    errdefer uimg.deinit(allocator);

    // Reset signal handlers.
    {
        const new_handlers = try current.sigstate.handlers.reset(allocator);
        const old_handlers = current.sigstate.handlers;
        {
            const ie = zombie_lock.lockDisableIrq();
            defer zombie_lock.unlockRestoreIrq(ie);
            current.sigstate.handlers = new_handlers;
        }
        old_handlers.deinit(allocator);
        current.sigstate.trampoline = null;
    }

    // =============================================================
    // Errors after this points lead to process termination.

    // Terminate all other threads in the same thread group.
    if (!current.group.beginExec(current)) {
        return Error.Busy;
    }
    if (!current.group.waitAlone(current)) {
        return Error.Busy;
    }
    if (current.group.getLeader() != current) {
        const leader = current.group.getLeader();
        rtt.expect(leader.state == .zombie);

        const zie = zombie_lock.lockDisableIrq();
        defer zombie_lock.unlockRestoreIrq(zie);
        const pie = ptable_lock.lockDisableIrq();
        defer ptable_lock.unlockRestoreIrq(pie);

        // Transfer identity of old leader.
        current.id = leader.id;

        // Transfer the parent of old leader.
        current.parent = leader.parent;
        leader.parent = null;
        if (current.parent) |parent| {
            parent.children.remove(leader);
            parent.children.append(current);
        }
        current.group.replaceLeader(current);

        // Take over the pending signals.
        current.sigstate.pending |= leader.sigstate.pending;

        // Shutdown the old leader.
        shutdownThread(leader);
    }
    if (!current.group.endExec(current)) {
        return Error.Busy;
    }

    // =============================================================
    // No error can be returned after this point.

    // Apply executable image info.
    uimg.commit(current.group, allocator);

    // Close descriptors marked as close-on-exec.
    current.fs.fdtbl.closeOnExec();

    // Update thread name.
    {
        const ie = ptable_lock.lockDisableIrq();
        defer ptable_lock.unlockRestoreIrq(ie);
        allocator.free(current.name);
        current.name = comm;
    }

    // Clean up memories.
    allocator.free(name);
    for (argv) |arg| {
        allocator.free(arg);
    }
    allocator.free(argv);
    for (envp) |env| {
        allocator.free(env);
    }
    allocator.free(envp);

    // Set thread pointer.
    arch.thread.setThreadPointer(uimg.tp);

    // Old VM is no longer needed.
    old_vm.release(allocator);

    // Wake up the parent waiting on a vfork-clone.
    if (current.vfork_done) |vd| {
        current.vfork_done = null;
        vd.complete();
    }

    // Enter userland.
    // Kernel stack is reset to the initial state.
    sched.leaveKernel();
    const kstack = current.stack.?;
    arch.thread.enterUserland(
        uimg.entry,
        uimg.sp,
        @intFromPtr(kstack.ptr) + kstack.len,
    );

    unreachable;
}

/// Get the thread name for the executable path.
fn commOf(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return base[0..@min(base.len, ProcessStat.comm_max)];
}

/// Enter userland by loading the specified executable.
///
/// This function does not return on success.
pub fn enterUser(
    filename: []const u8,
    args: []const []const u8,
    envs: []const []const u8,
) !noreturn {
    const current = sched.getCurrent();
    const allocator = mem.bin;

    // Initialize stdin.
    const stdin = try urd.fs.open("/dev/console", .read_only, allocator, true);
    defer stdin.unref();
    _ = try current.fs.fdtbl.set(0, stdin);

    // Initialize stdout and stderr.
    const console = try urd.fs.open("/dev/console", .write_only, allocator, true);
    defer console.unref();
    _ = try current.fs.fdtbl.set(1, console);
    _ = try current.fs.fdtbl.set(2, console);

    // Build the full argv.
    const argv = try allocator.alloc([]const u8, args.len + 1);
    errdefer allocator.free(argv);
    argv[0] = filename;
    @memcpy(argv[1..], args);

    // Setup user image.
    const uimg = try setupUserImage(
        current,
        filename,
        argv,
        envs,
    );
    uimg.commit(current.group, allocator);
    allocator.free(argv);

    // Set thread pointer.
    arch.thread.setThreadPointer(uimg.tp);

    // Enter userland.
    sched.leaveKernel();
    const kstack = current.stack.?;
    arch.thread.enterUserland(
        uimg.entry,
        uimg.sp,
        @intFromPtr(kstack.ptr) + kstack.len,
    );

    unreachable;
}

/// Flags for thread cloning.
pub const CloneFlags = struct {
    /// Shares the same address space.
    vm: bool,
    /// Suspend the parent thread until the child thread exits.
    suspend_parent: bool,
    /// Shares the same thread group as the caller.
    thread: bool,
    /// Shares the signal handler table with the caller.
    sighand: bool,
    /// Shares FS information with the caller.
    fs: bool,
    /// Shares the file descriptor table with the caller.
    files: bool,
    /// User address to be cleared and futex-woken when the child exits.
    child_tidp: ?*u32 = null,
    /// User address in parent memory where the child's thread ID is stored.
    parent_tidp: ?*u32 = null,
    /// Thread pointer for the child.
    tls: ?usize = null,
};

/// Clone the current thread.
pub fn clone(flags: CloneFlags, stack: usize) Error!*Thread {
    const th = try mem.bin.create(Thread);
    errdefer mem.bin.destroy(th);
    const cur = sched.getCurrent();
    const name = try mem.bin.dupe(u8, cur.name);
    errdefer mem.bin.free(name);

    // Initialize kernel stack with a copy of the parent's ISR context.
    const kstack = try mem.page.allocBytesV(thread.default_stack_size);
    errdefer mem.page.freeBytesV(kstack);
    const pctx = sched.getCurrentCtx();
    const usp = if (stack != 0)
        stack
    else
        arch.thread.userStackPointerOf(pctx);
    const sp = arch.thread.initStackFork(
        kstack,
        pctx,
        usp,
        flags.tls,
    );

    // Initialize FPU.
    const fpu = try arch.thread.initFpu(mem.bin);
    errdefer arch.thread.deinitFpu(fpu, mem.bin);

    const id = blk: {
        const ie = lock.lockDisableIrq();
        defer lock.unlockRestoreIrq(ie);
        break :blk allocateId();
    };

    // Store child's TID.
    if (flags.parent_tidp) |p| {
        // Access check should be performed by the caller.
        urd.uaccess.putUser(u32, p, @intCast(id)) catch unreachable;
    }

    // Share or copy VM.
    const vmm = if (flags.vm)
        cur.vmm.ref()
    else
        cur.vmm.clone(mem.bin) catch return Error.OutOfMemory;
    errdefer vmm.release(mem.bin);

    // Share or copy the thread group.
    const group = if (flags.thread)
        cur.group.ref()
    else blk: {
        const g = try ThreadGroup.new(
            mem.bin,
            th,
            id,
            cur.group.getTgid(),
            cur.group.getPgid(),
            cur.group.getSid(),
        );
        g.setCredential(cur.group.getCredential());

        // Set exe path.
        var exe_path_buf: [path_max]u8 = undefined;
        if (cur.group.getExePath(&exe_path_buf)) |n|
            try g.setExePath(mem.bin, exe_path_buf[0..n]);

        // Copy command line from the parent group.
        try g.copyCmdlineFrom(mem.bin, cur.group);

        break :blk g;
    };
    errdefer group.deref(mem.bin);

    // Share or copy the signal handler table.
    const handlers = if (flags.sighand)
        cur.sigstate.handlers.ref()
    else
        cur.sigstate.handlers.clone(mem.bin) catch return Error.OutOfMemory;
    errdefer handlers.deinit(mem.bin);

    // Share or copy fs information.
    const fs_info = if (flags.fs)
        cur.fs.info.ref()
    else
        cur.fs.info.clone(mem.bin) catch return Error.OutOfMemory;
    errdefer fs_info.deinit(mem.bin);

    // Share or copy the file descriptor table.
    const fdtbl = if (flags.files)
        cur.fs.fdtbl.ref()
    else
        cur.fs.fdtbl.clone(mem.bin) catch return Error.OutOfMemory;
    errdefer fdtbl.deinit(mem.bin);

    // =============================================================
    // No error can be returned after this point.

    const fs = ThreadFs{
        .info = fs_info,
        .fdtbl = fdtbl,
    };

    // Completion the child signals on exit or execve.
    var vforkw: VforkWaiter = .{};

    // Initialize thread struct.
    {
        const ie = lock.lockDisableIrq();
        defer lock.unlockRestoreIrq(ie);

        th.* = .{
            .id = id,
            .name = name,
            .state = .running,
            .sp = @intFromPtr(sp.ptr) + sp.len,
            .stack = kstack,
            .fpu = fpu,
            .vmm = vmm,
            .fs = fs,
            .sigstate = .{ .handlers = handlers, .blocked = cur.sigstate.blocked },
            .group = group,
            .vfork_done = if (flags.suspend_parent) &vforkw else null,
            .parent = if (flags.thread) null else cur.group.ref(),
            .clear_child_tid = if (flags.child_tidp) |p| p else null,
            .nice = cur.nice,
            .cpu = .{ .mode = .user },
        };
        group.addMember(th);
        if (!flags.thread) {
            registerGroup(group);
            const zombie_ie = zombie_lock.lockDisableIrq();
            defer zombie_lock.unlockRestoreIrq(zombie_ie);
            cur.group.children.append(th);
        }
        sched.enqueue(th);
    }

    // Wait for the child to exit or call execve.
    if (flags.suspend_parent) {
        vforkw.wait();
        // Clears the queue since the queue is available only on this stack frame.
        th.vfork_done = null;
    }

    return th;
}

/// Exit the current process with the given exit code or signal.
pub fn exit(status: thread.ExitStatus) noreturn {
    const cur = sched.getCurrent();
    cur.exit_status = status;

    // Check if the current thread is init.
    if (cur.group.getTgid() == 1 and cur.id == 1) {
        @branchHint(.cold);

        if (urd.allow_init_exit) {
            log.info("Init process exited with {}", .{status});

            urd.fs.syncAll() catch |err| {
                log.warn("Failed to sync FS: {t}", .{err});
            };
            urd.eol(switch (status) {
                .code => |c| @intCast(c),
                .signal => 1,
            });
        } else {
            @panic("Init process exited.");
        }
    }

    // Clear and futex-wake at the specified address.
    if (cur.clear_child_tid) |ctid| {
        urd.uaccess.putUser(u32, ctid, 0) catch {};
        _ = urd.sync.futex.wake(@intFromPtr(ctid), cur.vmm, 1) catch {};
    }

    // Release thread resources.
    releaseThread(cur);

    // Wake up the parent waiting on a vfork-clone.
    if (cur.vfork_done) |vd| {
        cur.vfork_done = null;
        vd.complete();
    }

    // Leave the thread group.
    const is_last = cur.group.leave(cur);
    if (is_last) unregisterGroup(cur.group);

    // Release fs information after leaving the group.
    cur.fs.info.deinit(mem.bin);

    // Switch to the next thread.
    sched.exitCurrent(if (is_last) .moribund else .dead);

    unreachable;
}

/// Called on a thread has been switched out.
pub fn onSwitchedOut(prev: *Thread) void {
    if (prev.state == .moribund or prev.state == .dead) {
        prev.group.accountExited(prev);

        // Drop the reference on behalf of the previous thread.
        prev.vmm.unref(mem.bin);
    }

    switch (prev.state) {
        // When the thread was a last member of the group.
        .moribund => {
            becomeZombie(prev);
        },
        // When the thread was not the last member of the group.
        // Group leader is kept alive until the last member exits.
        .dead => {
            const is_leader = prev.group.getLeader() == prev;
            prev.group.notifyMemberDead(prev);
            if (!is_leader) shutdownThread(prev);
        },
        else => {},
    }
}

/// Notify the parent that the group has stopped or resumed.
pub fn notifyJobChange(group: *ThreadGroup) void {
    const ie = zombie_lock.lockDisableIrq();
    defer zombie_lock.unlockRestoreIrq(ie);

    const parent = group.getLeader().parent orelse return;
    parent.child_exit_cv.broadcast();
    signal.pushChildStopped(parent.getLeader());
}

/// Turn the thread into a zombie thread.
fn becomeZombie(th: *Thread) void {
    const ie = zombie_lock.lockDisableIrq();
    defer zombie_lock.unlockRestoreIrq(ie);

    const leader = th.group.getLeader();
    if (leader != th) {
        // The original leader exited earlier and was kept alive for this.
        // Transfer its parent-group reference to the new leader.
        th.parent = leader.parent;
        leader.parent = null;
        if (th.parent) |p| p.children.remove(leader);
        // Then clean up the original leader.
        shutdownThread(leader);
    } else if (th.parent) |p| {
        p.children.remove(th);
    }

    // Append the thread to the zombie list.
    th.state = .zombie;
    zombie_list.append(th);

    // Notify the parent group that a child has exited.
    if (th.parent) |p| {
        p.child_exit_cv.broadcast();
        signal.pushTo(p.getLeader(), .child);
    }

    // Reparent the children of the exited group.
    reparent(th.group);
}

/// Reparent all children of the exited thread group to init process.
///
/// Both live and zombie children are reparented.
fn reparent(group: *ThreadGroup) void {
    rtt.expect(zombie_lock.isLocked());

    const init_group = findProcess(1) orelse return;
    rtt.expect(init_group != group);

    // Live children.
    while (group.children.popFirst()) |child| {
        adopt(init_group, child);
        init_group.children.append(child);
    }

    // Zombie children, which are no longer in the children list.
    var zombie_adopted = false;
    var it = zombie_list.iter();
    while (it.next()) |zombie| {
        if (zombie.group.getPpid() != group.getTgid()) continue;
        adopt(init_group, zombie);
        zombie_adopted = true;
    }

    // Notify init process of newly adopted zombie children.
    if (zombie_adopted) {
        init_group.child_exit_cv.broadcast();
        signal.pushTo(init_group.getLeader(), .child);
    }
}

/// Make the thread a child of the given thread group.
fn adopt(new_parent: *ThreadGroup, child: *Thread) void {
    const old_parent = child.parent;
    child.parent = new_parent.ref();
    child.group.setPpid(new_parent.getTgid());
    if (old_parent) |p| {
        p.deref(mem.bin);
    }
}

/// Release the resources of a thread.
///
/// Resources that can be accessed by this or other threads must NOT be released here.
fn releaseThread(th: *thread.Thread) void {
    // Disarm any interval timer.
    th.itimer.cancel();

    // Release the fd table.
    th.fs.fdtbl.deinit(mem.bin);

    // Leave the address space.
    // The page tables are still alive until unreferenced by a succeeding thread.
    th.vmm.leave();
}

/// Colempletely shutdown the given thread, freeing all its resources.
///
/// After this function, the thread struct and related resources are no longer accessible.
pub fn shutdownThread(th: *thread.Thread) void {
    // All resources here must be deinitialized only after thread is no longer running.

    // Running thread itself uses the stack.
    if (th.stack) |kstack| mem.page.freeBytesV(kstack);
    // Context switch uses the FPU state.
    if (th.fpu) |fpu| arch.thread.deinitFpu(fpu, mem.bin);
    // Becoming a zombie needs the parent reference.
    if (th.parent) |p| p.deref(mem.bin);
    // Children may access the signal handle table.
    th.sigstate.handlers.deinit(mem.bin);
    // Statistics may need the thread name.
    mem.bin.free(th.name);
    // Thread group must outlive the thread.
    th.group.deref(mem.bin);

    mem.bin.destroy(th);
}

/// Terminate every thread in the current thread group with the given exit code or signal.
///
/// Other threads in the group marked dying will cooperatively exit when they're scheduled.
pub fn exitGroup(status: thread.ExitStatus) noreturn {
    const cur = sched.getCurrent();
    cur.group.beginExit(status);
    exit(status);
}

/// Information returned to the parent when a child state has changed.
const WaitResult = struct {
    /// PID of the child.
    pid: u32,
    /// State change of the child.
    status: Status,
    /// CPU time consumed by the reaped child.
    cpu_times: thread.CpuTimes = .{},

    const Status = union(enum) {
        /// Exited and reaped.
        exited: thread.ExitStatus,
        /// Stopped by the signal.
        stopped: signal.Signal,
        /// Resumed by SIGCONT.
        continued,
    };
};

/// Target state changes to wait for.
pub const WaitFor = struct {
    /// Return immediately if there is nothing to report.
    nowait: bool,
    /// Report stopped children.
    stopped: bool,
    /// Report resumed children.
    continued: bool,
};

/// Wait for a child thread to change its state.
///
/// When a child exits, the child thread is reaped here.
///
/// Returns null when `nowait` is true and no matching child has anything to report.
/// Returns an error when there's no child matching the given PID, or the wait is interrupted.
pub fn waitChild(pid: i32, wait_for: WaitFor) error{ NoChild, Interrupted }!?WaitResult {
    const cur = sched.getCurrent();

    const ie = zombie_lock.lockDisableIrq();
    defer zombie_lock.unlockRestoreIrq(ie);

    while (true) {
        // Check zombie list.
        var it = zombie_list.iter();
        while (it.next()) |th| {
            if (!matchesChild(cur, pid, th)) {
                continue;
            }
            rtt.expectEqual(.zombie, th.state);

            zombie_list.remove(th);

            const times = th.group.getFinalCpuTimes();
            const result: WaitResult = .{
                .pid = th.group.getTgid(),
                .status = .{ .exited = th.exit_status },
                .cpu_times = times,
            };
            cur.group.accountChild(times);
            shutdownThread(th);

            return result;
        }

        // Check for alive matching children.
        var found = false;
        var child_it = cur.group.children.iter();
        while (child_it.next()) |th| {
            if (!matchesChild(cur, pid, th)) {
                continue;
            }
            found = true;

            const change = th.group.takeWaitReport(
                wait_for.stopped,
                wait_for.continued,
            ) orelse continue;

            return .{
                .pid = th.group.getTgid(),
                .status = switch (change) {
                    .stopped => |s| .{ .stopped = s },
                    .continued => .continued,
                },
            };
        }
        if (!found) {
            return error.NoChild;
        }

        if (!wait_for.nowait) {
            try cur.group.child_exit_cv.wait(&zombie_lock, .interruptible);
        } else {
            return null;
        }
    }
}

/// Check if the given child thread matches the PID in POSIX-way.
fn matchesChild(parent: *const Thread, pid: i32, child: *const Thread) bool {
    if (child.group.getPpid() != parent.group.getTgid()) return false;
    if (pid == -1) return true; // any child.
    if (pid > 0) return child.group.getTgid() == @as(u32, @bitCast(pid)); // any child in process group.
    if (pid == 0) return child.group.getPgid() == parent.group.getPgid(); // specific child with TGID == PID.
    return child.group.getPgid() == @as(u32, @bitCast(-pid)); // any child with PGID == -PID.
}

/// Find a process with the given TGID.
pub fn findProcess(tgid: thread.Tgid) ?*ThreadGroup {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const node = ptable.find(tgid) orelse return null;
    return node.container();
}

/// Find a live thread with the given TID.
pub fn findThread(tid: thread.Id) ?*Thread {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    var it = ptable.iterator();
    while (it.next()) |node| {
        if (node.container().findMember(tid)) |th| return th;
    } else return null;
}

/// Find the smallest TGID of live processes where TGID >= `min`.
pub fn findNextTgid(min: thread.Tgid) ?thread.Tgid {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const node = ptable.lowerBound(min) orelse return null;
    return node.container().getTgid();
}

/// Copy the executable path of the process with the given TGID into the buffer.
///
/// Returns the number of bytes written.
/// Returns null if there's no such process, or executable path is not recorded.
pub fn getExePathOf(tgid: thread.Tgid, buf: []u8) ?usize {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const node = ptable.find(tgid) orelse return null;
    return node.container().getExePath(buf);
}

/// Get the current working directory of the process with the given TGID.
///
/// Returns null if there's no such process, or it has no living thread.
/// Caller owns the returned path and is responsible for freeing it.
pub fn getCwdOf(tgid: thread.Tgid) ?urd.fs.Path {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const node = ptable.find(tgid) orelse return null;
    return node.container().getCwd();
}

/// Copy the command line of the process with the given TGID into the buffer.
///
/// Returns the number of bytes written.
/// Returns null if there's no such process, or command line is not recorded.
pub fn getCmdlineOf(tgid: thread.Tgid, buf: []u8) ?usize {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const node = ptable.find(tgid) orelse return null;
    return node.container().getCmdline(buf);
}

/// Invoke `action` for every live process with the given PGID.
///
/// Returns whether the action is invoked for at least one group.
pub fn forEachProcess(pgid: thread.Pgid, ctx: anytype, action: fn (@TypeOf(ctx), *ThreadGroup) void) bool {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    var found = false;
    var it = ptable.iterator();
    while (it.next()) |node| {
        const group = node.container();
        if (group.getPgid() != pgid) continue;
        found = true;
        action(ctx, group);
    }
    return found;
}

/// Count the number of threads created since boot.
pub fn countCreated() u64 {
    return id_next.load(.monotonic) - 1;
}

/// Count live threads.
pub fn countThreads() usize {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    var total: usize = 0;
    var it = ptable.iterator();
    while (it.next()) |node| {
        total += node.container().countMembers();
    }
    return total;
}

/// Count live threads in the given state.
pub fn countThreadsIn(state: thread.State) usize {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    var total: usize = 0;
    var it = ptable.iterator();
    while (it.next()) |node| {
        total += node.container().countMembersIn(state);
    }
    return total;
}

/// Snapshot of process statistics.
pub const ProcessStat = struct {
    /// Parent TGID.
    ppid: thread.Tgid,
    /// Process group ID.
    pgid: thread.Pgid,
    /// Session ID.
    sid: thread.Sid,
    /// State of the leader thread.
    state: thread.State,
    /// Whether the process is stopped.
    stopped: bool,
    /// Nice value of the leader thread.
    nice: thread.Nice,
    /// Name of the leader thread, truncated to `comm_max`.
    name: [comm_max]u8,
    /// Length of `name`.
    name_len: usize,
    /// Number of live threads.
    num_threads: usize,
    /// Raw timer count at which the process was created.
    start_ticks: u64,
    /// CPU time of the process in raw timer ticks.
    times: thread.CpuTimes,
    /// CPU time of waited-for and terminated children in raw timer ticks.
    children_times: thread.CpuTimes,

    /// Virtual memory size in bytes.
    vsize: usize,
    /// Pages actually resident in physical memory.
    rss: Vmm.Rss,

    /// Maximum length of the thread name.
    pub const comm_max = 15;
};

/// Get the snapshot of the status of the process with the given TGID.
///
/// This is a snapshot, so the state may change after the call of this function.
///
/// Returns null if there's no such process.
pub fn getStatOf(tgid: thread.Tgid) ?ProcessStat {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    const process = if (ptable.find(tgid)) |p| p.container() else {
        return null;
    };
    const leader = process.getLeader();
    const vmm_info = leader.vmm.getUsage();

    var name: [ProcessStat.comm_max]u8 = undefined;
    const name_len = @min(leader.name.len, ProcessStat.comm_max);
    @memcpy(name[0..name_len], leader.name[0..name_len]);

    return .{
        .ppid = process.getPpid(),
        .pgid = process.getPgid(),
        .sid = process.getSid(),
        .state = leader.state,
        .stopped = process.isStopped(),
        .nice = leader.nice,
        .name = name,
        .name_len = name_len,
        .num_threads = process.countMembers(),
        .start_ticks = process.getStartTicks(),
        .times = process.getCpuTimes(),
        .children_times = process.getChildrenCpuTimes(),

        .vsize = vmm_info.vsize,
        .rss = vmm_info.rss,
    };
}

/// Get the sum of resident pages of all live processes.
pub fn getRss() Vmm.Rss {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);

    var total: Vmm.Rss = .{};
    var it = ptable.iterator();
    while (it.next()) |node| {
        const rss = node.container().getLeader().vmm.rss.load();
        total.anon += rss.anon;
        total.file += rss.file;
        total.shmem += rss.shmem;
    }
    return total;
}

// =============================================================
// Internals

/// Tree of live processes.
var ptable: ThreadGroup.PTable = .{};
/// Protects process table.
var ptable_lock: SpinLock = .{};

/// Register a thread group.
fn registerGroup(group: *ThreadGroup) void {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);
    ptable.insert(group);
}

/// Unregister a thread group.
fn unregisterGroup(group: *ThreadGroup) void {
    const ie = ptable_lock.lockDisableIrq();
    defer ptable_lock.unlockRestoreIrq(ie);
    ptable.delete(group);
}

/// Allocate a new thread ID.
fn allocateId() thread.Id {
    return id_next.fetchAdd(1, .monotonic);
}

/// Information needed to start executing a user thread.
const UserImage = struct {
    /// Entry point of the user thread.
    entry: usize,
    /// Initial user stack pointer.
    sp: usize,
    /// Thread pointer.
    tp: usize,

    /// Absolute path of the executable.
    exe: []const u8,
    /// Command line arguments.
    cmdline: []const u8,
    /// SUID of the executable.
    setuid: ?u32,
    /// SGID of the executable.
    setgid: ?u32,

    pub fn deinit(self: UserImage, allocator: Allocator) void {
        allocator.free(self.exe);
        allocator.free(self.cmdline);
    }

    /// Apply the constructed user image attribute to the thread group.
    pub fn commit(self: UserImage, group: *ThreadGroup, allocator: Allocator) void {
        group.setImageInfo(self.exe, self.cmdline, allocator);

        var cred = group.getCredential();
        if (self.setuid) |uid| {
            cred.euid = uid;
            cred.suid = uid;
        }
        if (self.setgid) |gid| {
            cred.egid = gid;
            cred.sgid = gid;
        }
        group.setCredential(cred);
    }
};

/// Construct a user thread image by loading the executable and preparing the user stack.
///
/// Requires the VM is set for the target thread.
fn setupUserImage(th: *Thread, filename: []const u8, argv: []const []const u8, envs: []const []const u8) Error!UserImage {
    const allocator = mem.bin;
    var exec_filename = filename;
    var exec_argv = argv;

    // Resolve a shebang line first.
    var rewritten_argv: ?[][]const u8 = null;
    const shebang = try loader.parseShebang(filename, allocator);
    defer if (shebang) |sb| {
        allocator.free(sb.interp);
        if (sb.arg) |a| allocator.free(a);
    };
    defer if (rewritten_argv) |ra| {
        allocator.free(ra);
    };

    // Rewrite argv if a shebang is found.
    if (shebang) |sb| {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(allocator);

        // argv[0]: interpreter path
        try list.append(allocator, sb.interp);
        // argv[1]: optional argument to the interpreter
        if (sb.arg) |a| {
            try list.append(allocator, a);
        }
        // argv[2]: original executable path
        try list.append(allocator, filename);
        // argv[3..]: original arguments
        if (argv.len > 1) {
            try list.appendSlice(allocator, argv[1..]);
        }

        exec_filename = sb.interp;
        rewritten_argv = try list.toOwnedSlice(allocator);
        exec_argv = rewritten_argv.?;
    }

    // Load the executable.
    const ldr_info = try loader.load(th, exec_filename);
    th.vmm.brk = ldr_info.brk;

    // Build a executable path.
    const path = try urd.fs.resolve(exec_filename, allocator, true);
    defer path.put();
    const exe = try urd.fs.getPath(path, allocator);
    errdefer allocator.free(exe);

    // Build a command line argument string.
    const cmdline = try buildCmdline(exec_argv, allocator);
    errdefer allocator.free(cmdline);

    urd.uaccess.allowUserAccess();
    defer urd.uaccess.disallowUserAccess();

    // Prepare user stack.
    const stack = blk: {
        const populated = try th.vmm.map(
            stack_base,
            num_initial_stack_pages * mem.page_size,
            .rw,
        );
        @memset(populated, 0);

        const nstack_pages = num_total_stack_pages - num_initial_stack_pages;
        _ = try th.vmm.reserve(
            stack_base - nstack_pages * mem.page_size,
            nstack_pages * mem.page_size,
            .rw,
            .anon,
            false,
        );

        break :blk populated;
    };

    // Construct stack content.
    var scon = StackCreator.init(
        stack,
        stack_base,
        allocator,
    );
    // Arguments.
    {
        for (exec_argv) |arg| {
            try scon.appendArgv(arg);
        }
    }
    // Environment variables.
    {
        for (envs) |env| {
            try scon.appendEnv(env);
        }
    }
    // Auxiliary vectors.
    {
        // AT_PHDR, AT_PHENT, AT_PHNUM.
        try scon.appendAux(.new(.phdr, ldr_info.phdr_addr));
        try scon.appendAux(.new(.phent, ldr_info.phdr_entsize));
        try scon.appendAux(.new(.phnum, ldr_info.phdr_num));

        // AT_RANDOM.
        var random: [16]u8 = undefined;
        urd.rng.getRandom(&random);
        const handle = try scon.appendOpaque(&random);
        try scon.appendAux(.new(.random, @backingInt(handle)));

        // AT_PAGESZ.
        try scon.appendAux(.new(.pagesz, mem.page_size));

        // AT_BASE.
        try scon.appendAux(.new(.base, ldr_info.bias));

        // AT_ENTRY.
        try scon.appendAux(.new(.entry, ldr_info.entry2 orelse ldr_info.entry));
    }
    const usp = try scon.finalize();

    return .{
        .entry = ldr_info.entry,
        .sp = usp,
        .tp = ldr_info.tp,
        .exe = exe,
        .cmdline = cmdline,
        .setuid = ldr_info.setuid,
        .setgid = ldr_info.setgid,
    };
}

/// Construct a NULL-separated string from an array of strings.
///
/// Caller owns the returned slice.
fn buildCmdline(strings: []const []const u8, allocator: Allocator) Allocator.Error![]u8 {
    var total: usize = 0;
    for (strings) |s| {
        total += s.len + 1; // +1 for NULL terminator
    }
    const copy = try allocator.alloc(u8, @min(total, ThreadGroup.cmdline_max));

    var offset: usize = 0;
    for (strings) |s| {
        const n = @min(s.len, copy.len - offset);
        @memcpy(copy[offset..][0..n], s[0..n]);
        offset += n;

        if (offset == copy.len) {
            break;
        }
        copy[offset] = 0; // NULL terminator
        offset += 1;
    }
    return copy;
}

// =============================================================
// Thread entry point wrapper.

/// Create a wrapper struct that provides a thread entry point function.
fn ThreadFuncWrapper(comptime f: anytype, ArgType: type) type {
    return struct {
        pub fn function(argv: *const ArgType) callconv(.c) void {
            // Call function with the provided arguments.
            callThreadFunction(f, argv.*);

            // Destroy arguments.
            mem.bin.destroy(argv);

            // Leave the address space.
            sched.getCurrent().vmm.leave();

            // Exit thread.
            sched.exitCurrent(.dead);
        }
    };
}

/// Call a function with the given anytype argument.
fn callThreadFunction(comptime f: anytype, args: anytype) void {
    switch (@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?)) {
        .void, .noreturn => {
            @call(.never_inline, f, args);
        },
        .error_union => |info| {
            switch (info.payload) {
                void, noreturn => {
                    @call(.never_inline, f, args) catch |err| {
                        std.log.scoped(.thread).err(
                            "Thread returned error: {s}",
                            .{@errorName(err)},
                        );
                        @panic("Panic.");
                    };
                },
                else => @compileError("Kernel thread function cannot return value."),
            }
        },
        else => @compileError("Kernel thread function cannot return value."),
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.task);
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const arch = @import("arch").impl;
const board = @import("board").impl;
const urd = @import("urthr");
const SpinLock = urd.sync.SpinLock;
const mem = urd.mem;
const sched = urd.sched;
const Thread = thread.Thread;
const ThreadFs = thread.ThreadFs;
const ThreadList = thread.ThreadList;
const ChildrenList = thread.ChildrenList;
const VforkWaiter = thread.VforkWaiter;

const loader = @import("task/loader.zig");
const stk = @import("task/stack.zig");
const StackCreator = stk.StackCreator;
