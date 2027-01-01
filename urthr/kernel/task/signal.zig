/// The number of signals supported.
pub const num_signals = 64;

/// Integer type for signal numbers.
const SigInt = u32;

/// Signal numbers.
///
/// POSIX-compliant.
pub const Signal = enum(SigInt) {
    /// Hangup detected on controlling terminal or death of controlling process.
    hang = 1,
    /// Interrupt from keyboard.
    interrupt = 2,
    /// Quit from keyboard.
    quit = 3,
    /// Illegal instruction.
    ill = 4,
    /// Trap.
    trap = 5,
    /// Bus error.
    bus = 7,
    /// Floating-point exception.
    fpe = 8,
    /// Kill signal.
    kill = 9,
    /// Segmentation fault.
    segv = 11,
    /// Broken pipe.
    pipe = 13,
    /// Timer signal from alarm.
    alarm = 14,
    /// Termination signal.
    term = 15,
    /// Child stopped or terminated.
    child = 17,
    /// Continue if stopped.
    cont = 18,
    /// Stop process.
    stop = 19,
    /// Terminal stop signal.
    tstp = 20,
    /// Background process attempting read.
    ttin = 21,
    /// Background process attempting write.
    ttou = 22,
    /// Window resize.
    winch = 28,

    _,

    /// Whether the signal reports a fault of the thread.
    fn isFault(self: Signal) bool {
        return switch (self) {
            .ill, .trap, .bus, .fpe, .segv => true,
            else => false,
        };
    }
};
comptime {
    for (std.enums.values(Signal)) |sig| {
        urd.comptimeAssert(@backingInt(sig) <= num_signals, "Invalid signal number.", .{});
    }
}

/// Bit mask type for signal sets.
pub const Mask = u64;
comptime {
    urd.comptimeAssert(@bitSizeOf(Mask) >= num_signals, "Mask type is too small.", .{});
}

/// Signal action descriptor.
pub const Action = struct {
    /// User-space handler address.
    handler: usize = sig_default,
    /// Additional signals to block while the handler runs.
    mask: Mask = 0,
    /// SA_* flags.
    flags: u32 = 0,

    /// SA_NOCLDSTOP: do not receive notification when child processes stop or resume.
    const flag_sa_nocldstop: u32 = 0x0000_0001;
    /// SA_RESTART: restart the interrupted system call after the handler returns.
    const flag_sa_restart: u32 = 0x1000_0000;

    /// Use default action for the given signal number.
    const sig_default: usize = 0;
    /// Ignore the given signal number.
    const sig_ignore: usize = 1;
};

/// Per-signal action table.
///
/// Might be shared by threads.
pub const Handlers = struct {
    /// Reference count.
    ///
    /// Freed when it drops to zero.
    refcnt: std.atomic.Value(usize) = .init(1),
    /// Per-signal action table (0-origin).
    actions: [num_signals]Action = @splat(.{}),

    /// Create a new, default-initialized handler table.
    pub fn new(allocator: Allocator) Allocator.Error!*Handlers {
        const self = try allocator.create(Handlers);
        self.* = .{};
        return self;
    }

    /// Create an independent copy of this handler table.
    pub fn clone(self: *const Handlers, allocator: Allocator) Allocator.Error!*Handlers {
        const new_handlers = try allocator.create(Handlers);
        new_handlers.* = .{ .actions = self.actions };
        return new_handlers;
    }

    /// Create a handler table for forked process.
    ///
    /// Only ignored signals are preserved.
    pub fn reset(self: *const Handlers, allocator: Allocator) Allocator.Error!*Handlers {
        const new_handlers = try allocator.create(Handlers);
        new_handlers.* = .{};
        for (self.actions, 0..) |action, i| {
            if (action.handler == Action.sig_ignore) {
                new_handlers.actions[i].handler = Action.sig_ignore;
            }
        }
        return new_handlers;
    }

    /// Increment the reference count to share this handler table.
    pub fn ref(self: *Handlers) *Handlers {
        _ = self.refcnt.fetchAdd(1, .acq_rel);
        return self;
    }

    /// Decrement the reference count, freeing the table when it reaches zero.
    pub fn deinit(self: *Handlers, allocator: Allocator) void {
        if (self.refcnt.fetchSub(1, .acq_rel) == 1) {
            allocator.destroy(self);
        }
    }
};

/// Per-thread signal state.
pub const State = struct {
    /// Handler table.
    ///
    /// Might be shared by threads.
    handlers: *Handlers,
    /// Pending signals not yet delivered.
    pending: Mask = 0,
    /// Currently blocked signals.
    blocked: Mask = 0,
    /// User-space address of the sigreturn trampoline page.
    trampoline: ?usize = null,
    /// Faulting address.
    fault: usize = 0,
    /// Mask to restore once the next pending signal is processed.
    saved_mask: ?Mask = null,
    /// Interrupted system call that can be restarted.
    restart: ?Syscall = null,
};

/// Information needed to restart an interrupted system call.
const Syscall = struct {
    /// System call number.
    nr: u64,
    /// First argument.
    arg0: u64,
};

/// Record the interrupted system call of the current thread.
pub fn setRestart(nr: u64, arg0: u64) void {
    sched.getCurrent().sigstate.restart = .{
        .nr = nr,
        .arg0 = arg0,
    };
}

/// Deliver all pending unblocked signals to the current thread.
pub fn deliver(ctx: *Context) void {
    const th = sched.getCurrent();

    if (!isDeliverable(0, ctx)) {
        return;
    }

    var restart = th.sigstate.restart;
    th.sigstate.restart = null;

    while (true) {
        // Cooperative stop checkpoint.
        waitForResume();
        // Cooperative thread-group termination checkpoint.
        switch (th.group.getExitAction()) {
            .exit => |status| task.exit(status),
            .exec => |caller| if (th != caller) task.exit(.zero),
            .none => {},
        }

        const deliverable = th.sigstate.pending & ~th.sigstate.blocked;
        if (deliverable == 0) break;

        const bit: u6 = @intCast(@ctz(deliverable));
        const signo: Signal = @fromBackingInt(@intCast(bit + 1));
        const action = th.sigstate.handlers.actions[bit];

        // Restore the saved mask.
        if (th.sigstate.saved_mask) |orig| {
            th.sigstate.blocked = orig;
            th.sigstate.saved_mask = null;
        }

        // Clear pending bit.
        if (!isStopping(th, signo)) {
            th.sigstate.pending &= ~(@as(Mask, 1) << bit);
        }

        // Ignore if the handler has no effect.
        if (isIgnored(th, signo)) continue;

        // Default action if the handler is set to default.
        if (action.handler == Action.sig_default) {
            getDefaultHandler(signo)(signo);
            continue;
        }

        // Fix up the interrupted system call before the context is saved.
        if (restart) |syscall| {
            if (action.flags & Action.flag_sa_restart != 0) {
                rewindSyscall(ctx, syscall);
            } else {
                failSyscall(ctx);
            }
            restart = null;
        }

        // Construct sigframe for user-space handler.
        setupSigFrame(
            ctx,
            th,
            @backingInt(signo),
            action,
        ) catch {
            log.err("Failed to setup sigframe for signal#{t}", .{signo});
            task.exitGroup(.{ .signal = .segv });
        };
        th.sigstate.blocked |= action.mask | (@as(Mask, 1) << bit);

        // Remaining signals delivered on next return from kernel.
        break;
    }

    // Restart if no handler has been invoked.
    if (restart) |syscall| {
        rewindSyscall(ctx, syscall);
    }
}

/// Stop here if requested to stop.
///
/// Called by a blocking system call.
///
/// This function first checks for pending stop signals and consume it before blocked.
pub fn stopPoint() void {
    const th = sched.getCurrent();

    // Consume pending stop signals so that resumed process is not interrupted.
    var deliverable = th.sigstate.pending & ~th.sigstate.blocked;
    while (deliverable != 0) : (deliverable &= deliverable - 1) {
        const bit: u6 = @intCast(@ctz(deliverable));
        const signo: Signal = @fromBackingInt(@intCast(@as(SigInt, bit) + 1));
        if (isStopping(th, signo)) {
            defaultStop(signo);
        }
    }

    // Wait for resume if stopped.
    waitForResume();
}

/// Block while the thread group of the current thread is stopped.
fn waitForResume() void {
    const group = sched.getCurrent().group;
    group.waitWhileStopped();
    if (group.takeResumeNotice()) {
        task.notifyJobChange(group);
    }
}

/// Modify the user context to execute the system call again.
fn rewindSyscall(ctx: *Context, syscall: Syscall) void {
    switch (builtin.cpu.arch) {
        .aarch64 => {
            ctx.x0 = syscall.arg0; // overwritten by the return value
            ctx.pc -= 4; // SVC
        },
        .x86_64 => {
            ctx.rax = syscall.nr; // overwritten by the return value
            ctx.rip -= 2; // SYSCALL
        },
        .riscv64 => {
            ctx.a0 = syscall.arg0; // overwritten by the return value
            ctx.sepc -= 4; // ECALL
        },
        else => @compileError("Unsupported architecture."),
    }
}

/// Make the interrupted system call return EINTR.
fn failSyscall(ctx: *Context) void {
    const value: u64 = @bitCast(@as(i64, @backingInt(urd.posix.ErrorEnum.intr)));
    switch (builtin.cpu.arch) {
        .aarch64 => ctx.x0 = value,
        .x86_64 => ctx.rax = value,
        .riscv64 => ctx.a0 = value,
        else => @compileError("Unsupported architecture."),
    }
}

/// Restore the user context from the sigframe.
pub fn sigreturn() void {
    const ctx = sched.getCurrentCtx();
    const th = sched.getCurrent();

    urd.uaccess.allowUserAccess();
    defer urd.uaccess.disallowUserAccess();

    const mask = switch (builtin.cpu.arch) {
        .aarch64 => blk: {
            const frame: *const SigFrame = @ptrFromInt(ctx.sp_el0);

            // Restore x0–x30.
            const ctx_regs: *[31]u64 = @ptrCast(ctx);
            ctx_regs.* = frame.mcontext.regs;
            // Restore SP, PC, PSTATE.
            ctx.sp_el0 = frame.mcontext.sp;
            ctx.pc = frame.mcontext.pc;
            ctx.pstate = frame.mcontext.pstate;
            // Restore FP context.
            FpContext.restore(frame);

            break :blk frame.saved_mask;
        },

        .x86_64 => blk: {
            const frame: *const SigFrame = @ptrFromInt(ctx.rsp);
            const mc = &frame.mcontext;
            const saved_mask = frame.saved_mask;

            // Restore general-purpose registers.
            ctx.r8 = mc.r8;
            ctx.r9 = mc.r9;
            ctx.r10 = mc.r10;
            ctx.r11 = mc.r11;
            ctx.r12 = mc.r12;
            ctx.r13 = mc.r13;
            ctx.r14 = mc.r14;
            ctx.r15 = mc.r15;
            ctx.rdi = mc.rdi;
            ctx.rsi = mc.rsi;
            ctx.rbp = mc.rbp;
            ctx.rbx = mc.rbx;
            ctx.rdx = mc.rdx;
            ctx.rax = mc.rax;
            ctx.rcx = mc.rcx;
            // Restore RSP, RIP, RFLAGS.
            ctx.rsp = mc.rsp;
            ctx.rip = mc.rip;
            ctx.rflags = mc.flags;
            // Restore FP context.
            FpContext.restore(frame);

            break :blk saved_mask;
        },

        .riscv64 => blk: {
            const frame: *const SigFrame = @ptrFromInt(ctx.sp);

            // Restore GPRs.
            const gpr = &frame.mcontext.gregs;
            ctx.sepc = gpr[0];
            ctx.ra = gpr[1];
            ctx.sp = gpr[2];
            ctx.gp = gpr[3];
            ctx.tp = gpr[4];
            ctx.t0 = gpr[5];
            ctx.t1 = gpr[6];
            ctx.t2 = gpr[7];
            ctx.s0 = gpr[8];
            ctx.s1 = gpr[9];
            ctx.a0 = gpr[10];
            ctx.a1 = gpr[11];
            ctx.a2 = gpr[12];
            ctx.a3 = gpr[13];
            ctx.a4 = gpr[14];
            ctx.a5 = gpr[15];
            ctx.a6 = gpr[16];
            ctx.a7 = gpr[17];
            ctx.s2 = gpr[18];
            ctx.s3 = gpr[19];
            ctx.s4 = gpr[20];
            ctx.s5 = gpr[21];
            ctx.s6 = gpr[22];
            ctx.s7 = gpr[23];
            ctx.s8 = gpr[24];
            ctx.s9 = gpr[25];
            ctx.s10 = gpr[26];
            ctx.s11 = gpr[27];
            ctx.t3 = gpr[28];
            ctx.t4 = gpr[29];
            ctx.t5 = gpr[30];
            ctx.t6 = gpr[31];

            // Restore FP context.
            FpContext.restore(frame);

            break :blk frame.saved_mask;
        },

        else => @compileError("Unsupported architecture."),
    };

    th.sigstate.blocked = mask;
}

/// Check if the thread has a reason to be interrupted.
pub fn shouldInterrupt(th: *const Thread) bool {
    // If thread group is exiting or stopping, the thread should be interrupted.
    switch (th.group.getExitAction()) {
        .exit => return true,
        .exec => |caller| if (th != caller) return true,
        .none => {},
    }
    if (th.group.isStopped()) {
        return true;
    }

    // Check if there're any pending signals.
    var deliverable = th.sigstate.pending & ~th.sigstate.blocked;
    while (deliverable != 0) : (deliverable &= deliverable - 1) {
        const bit: u6 = @intCast(@ctz(deliverable));
        const signo: Signal = @fromBackingInt(@intCast(@as(SigInt, bit) + 1));

        if (!isIgnored(th, signo)) {
            return true;
        }
    }

    return false;
}

/// Check if the thread has a reason to return to user, aborting the current operation.
///
/// Stop signals are ignored since the operation can be continued after resume.
pub fn shouldReturn(th: *const Thread) bool {
    // If thread group is exiting, the operation should be aborted.
    switch (th.group.getExitAction()) {
        .exit => return true,
        .exec => |caller| if (th != caller) return true,
        .none => {},
    }

    // Check if there're any pending signals.
    var deliverable = th.sigstate.pending & ~th.sigstate.blocked;
    while (deliverable != 0) : (deliverable &= deliverable - 1) {
        const bit: u6 = @intCast(@ctz(deliverable));
        const signo: Signal = @fromBackingInt(@intCast(@as(SigInt, bit) + 1));

        if (!isIgnored(th, signo) and !isStopping(th, signo)) {
            return true;
        }
    }

    return false;
}

/// Whether the signal has no effect on the thread.
fn isIgnored(th: *const Thread, signo: Signal) bool {
    const handler = th.sigstate.handlers.actions[@backingInt(signo) - 1].handler;
    if (handler == Action.sig_ignore) return true;
    if (handler != Action.sig_default) return false;
    if (getDefaultHandler(signo) == &defaultIgnore) return true;

    // Init is protected from the signals it doesn't handle.
    return th.group.getTgid() == 1 and !signo.isFault();
}

/// Whether the signal stops the thread group.
fn isStopping(th: *const Thread, signo: Signal) bool {
    const handler = th.sigstate.handlers.actions[@backingInt(signo) - 1].handler;
    return handler == Action.sig_default and
        getDefaultHandler(signo) == &defaultStop and
        !isIgnored(th, signo);
}

/// Push a pending signal to the current thread.
pub fn push(signo: Signal) void {
    pushTo(sched.getCurrent(), signo);
}

/// Push SIGCHLD to the parent thread reporting that a child has stopped or resumed.
///
/// NOP if the parent has set SA_NOCLDSTOP.
pub fn pushChildStopped(parent: *Thread) void {
    const action = parent.sigstate.handlers.actions[@backingInt(Signal.child) - 1];
    if (action.flags & Action.flag_sa_nocldstop == 0) {
        pushTo(parent, .child);
    }
}

/// Push a pending signal to the given thread.
pub fn pushTo(th: *Thread, signo: Signal) void {
    const bit: u6 = @intCast(@backingInt(signo) - 1);
    const bitmask = @as(Mask, 1) << bit;

    const ie = waiters_lock.lockDisableIrq();
    defer waiters_lock.unlockRestoreIrq(ie);

    // Stop signals and SIGCONT cancel each other.
    switch (signo) {
        .cont => th.group.discardPending(maskof(&.{ .stop, .tstp, .ttin, .ttou })),
        .stop, .tstp, .ttin, .ttou => th.group.discardPending(maskof(&.{.cont})),
        else => {},
    }

    // Set the pending bit for the signal.
    th.sigstate.pending |= bitmask;

    // Resume a stopped group.
    switch (signo) {
        .cont => th.group.cont(true),
        .kill => th.group.cont(false), // SIGKILL must be sent immediately
        else => {},
    }

    // Wake any thread blocked in the list waiting for this signal.
    var it = waiters.iter();
    while (it.next()) |w| {
        if (w.thread == th and w.mask & bitmask != 0) {
            _ = w.event.wake();
        }
    }

    // Interrupt the thread if it's interruptible blocked.
    sched.interrupt(th);
}

/// Get the mask containing the given signals.
inline fn maskof(comptime signos: []const Signal) Mask {
    comptime var mask: Mask = 0;
    inline for (signos) |signo| {
        mask |= @as(Mask, 1) << @intCast(@backingInt(signo) - 1);
    }
    return mask;
}

/// Thread descriptor blocked to wait for one of the signals.
const Waiter = struct {
    /// Thread waiting for a signal.
    thread: *Thread,
    /// Signals being waited for.
    mask: Mask,
    /// Event to wake once a matching signal becomes pending.
    event: *Event,
    /// List head.
    _head: List.Head = .{},

    const List = common.typing.InlineDoublyLinkedList(Waiter, "_head");
};

/// Lock protecting waiters list.
var waiters_lock: SpinLock = .{};
/// List of threads currently blocked waiting for a signal.
var waiters: Waiter.List = .{};

/// Block the current thread until one of the signals becomes pending.
/// Returns the signal number delivered.
///
/// Returns null if the deadline is given and no matching signal becomes pending before the deadline.
/// Otherwise, blocks indefinitely until the signals.
///
/// Returns an error when interrupted by another signal.
pub fn blocksFor(mask: Mask, deadline_ns: ?u64) Event.Error!?SigInt {
    const th = sched.getCurrent();
    var interrupted = false;

    while (true) {
        var event: Event = .{};
        var waiter: Waiter = .{
            .thread = th,
            .mask = mask,
            .event = &event,
        };

        // Check if any matching signal is already pending.
        {
            const ie = waiters_lock.lockDisableIrq();
            defer waiters_lock.unlockRestoreIrq(ie);

            const deliverable = th.sigstate.pending & mask;
            if (deliverable != 0) {
                const bit: u6 = @intCast(@ctz(deliverable));
                th.sigstate.pending &= ~(@as(Mask, 1) << bit);
                return @as(SigInt, bit) + 1;
            }
            if (interrupted) {
                return Event.Error.Interrupted;
            }

            waiters.append(&waiter);
        }

        // Wait for a matching signal to be pushed, the deadline to expire, or interrupted.
        const result = event.wait(deadline_ns, .interruptible);
        {
            const ie = waiters_lock.lockDisableIrq();
            defer waiters_lock.unlockRestoreIrq(ie);
            waiters.remove(&waiter);
        }

        const fired = result catch blk: {
            // This gives one more chance to check for pending signals before return.
            interrupted = true;
            break :blk true;
        };
        if (!fired) return null;
    }
}

/// Block the current thread until there is a signal to handle.
///
/// If this thread is stopped, waits until it is resumed.
///
/// The signal is left pending.
pub fn suspendCurrent() void {
    while (true) {
        // Cooperative stop checkpoint.
        stopPoint();
        // If there is a signal to handle, return.
        if (shouldReturn(sched.getCurrent())) break;

        sched.blockCurrent(null, .interruptible);
    }
}

/// Raise a synchronous fault signal on the current thread.
///
/// This function bypasses the signal mask
/// to ensure that the signal is always delivered to avoid infinite fault loops.
///
/// If the signal is blocked or already pending, this function immediately terminates the whole thread group.
pub fn pushSync(signo: Signal, fault: ?usize) void {
    const th = sched.getCurrent();
    const bit: u6 = @intCast(@backingInt(signo) - 1);
    const mask = @as(Mask, 1) << bit;

    if (th.sigstate.pending & mask != 0 or th.sigstate.blocked & mask != 0) {
        task.exitGroup(.{ .signal = signo });
    }

    th.sigstate.fault = if (fault) |addr| addr else 0;
    th.sigstate.blocked &= ~mask;
    th.sigstate.pending |= mask;
}

// =============================================================
// Arch-specific code
// =============================================================

const UcFlags = switch (builtin.cpu.arch) {
    .aarch64, .riscv64 => u64,
    .x86_64 => packed struct(u64) {
        /// Indicates the presence of extended state information.
        fp: bool = false,
        /// CS and SS field valid.
        ss: bool = false,
        /// Not used.
        _2: u62 = 0,
    },
    else => @compileError("Unsupported architecture."),
};

/// Register context saved onto the user stack when a signal is delivered.
///
/// Compatible with `ucontext_t` in the Linux ABI.
pub const SigFrame = switch (builtin.cpu.arch) {
    .aarch64 => extern struct {
        /// Context flags.
        flags: UcFlags = 0,
        /// Not used.
        link: u64 = 0,
        /// Stack information.
        stack: extern struct {
            /// Bottom of the stack.
            sp: usize,
            /// Stack flags.
            flags: i32 = 2, // disabled
            /// Size of the alternate stack region.
            size: usize = 0,
        },
        /// Signal mask.
        saved_mask: Mask = 0,
        /// Not used.
        _rsvd: [120]u8 = @splat(0),
        /// CPU context.
        mcontext: extern struct {
            /// Fault address.
            fault_addr: u64,
            /// General-purpose registers x0–x30.
            regs: [31]u64 = @splat(0),
            /// User SP.
            sp: u64,
            /// User PC at signal entry.
            pc: u64,
            /// User PSTATE.
            pstate: u64,
            /// FP/SIMD state and future expansion.
            reserved: [4096]u8 align(16) = @splat(0),
        } align(16),
    },

    .x86_64 => extern struct {
        /// Context flags.
        flags: UcFlags = .{},
        /// Not used.
        link: u64 = 0,
        /// Stack information.
        stack: extern struct {
            /// Bottom of the stack.
            sp: usize,
            /// Stack flags.
            flags: i32 = 2, // disabled
            /// Size of the alternate stack region.
            size: usize = 0,
        },
        /// CPU context.
        mcontext: extern struct {
            r8: u64,
            r9: u64,
            r10: u64,
            r11: u64,
            r12: u64,
            r13: u64,
            r14: u64,
            r15: u64,
            rdi: u64,
            rsi: u64,
            rbp: u64,
            rbx: u64,
            rdx: u64,
            rax: u64,
            rcx: u64,
            rsp: u64,
            rip: u64,
            flags: u64,
            cs: u16,
            gs: u16,
            fs: u16,
            ss: u16,
            err: u64,
            trapno: u64,
            oldmask: u64,
            cr2: u64,
            fpstate: u64 = 0, // User address of the saved FPU state.
            _reserved1: [8]u64 = @splat(0),
        },
        /// Saved signal mask.
        saved_mask: Mask,
    },

    .riscv64 => extern struct {
        /// Context flags.
        flags: UcFlags = 0,
        /// Not used.
        link: u64 = 0,
        /// Stack information.
        stack: extern struct {
            /// Bottom of the stack.
            sp: usize,
            /// Stack flags.
            flags: i32 = 2, // disabled
            /// Size of the alternate stack region.
            size: usize = 0,
        },
        /// Signal mask.
        saved_mask: Mask = 0,
        /// Not used.
        _rsvd: [1024 / 8 - @sizeOf(Mask)]u8 = @splat(0),
        /// CPU context.
        mcontext: extern struct {
            /// User-mode general-purpose registers.
            ///
            /// pc, ra, sp, gp, tp, t0-t2, s0, s1, a0-a7, s2-s11, t3-t6.
            gregs: [32]u64 = @splat(0),
            /// FP state.
            fpregs: FpState align(16) = .{ .q = .{} },
        } align(16),

        /// FP state layout, depending on the FLEN of the hart.
        const FpState = extern union {
            /// D extension.
            d: Dstate,
            /// Q extension.
            q: Qstate,
        };

        const Dstate = extern struct {
            /// FPU registers.
            f: [32]u64 = @splat(0),
            /// FCSR.
            fcsr: u32 = 0,
        };

        const Qstate = extern struct {
            /// FPU registers.
            f: [64]u64 = @splat(0),
            /// FCSR.
            fcsr: u32 = 0,
            /// Reserved.
            _rsvd: [3]u32 = @splat(0),
        };
    },

    else => @compileError("Unsupported architecture."),
};
comptime {
    urd.comptimeAssert(
        @offsetOf(SigFrame, "mcontext") == switch (builtin.cpu.arch) {
            .aarch64 => 176,
            .x86_64 => 40,
            .riscv64 => 176,
            else => unreachable,
        },
        "Invalid mcontext offset.",
        .{},
    );
    if (builtin.cpu.arch == .x86_64) {
        urd.comptimeAssert(
            @sizeOf(@FieldType(SigFrame, "mcontext")) == 256 and @offsetOf(SigFrame, "saved_mask") == 296,
            "Invalid mcontext size.",
            .{},
        );
    }
}

/// Signal information passed to a signal handler.
const SigInfo = extern struct {
    /// Signal number.
    signo: i32,
    /// Error number.
    errno: i32 = 0,
    /// Cause of the signal.
    code: i32 = 0,
    /// Reserved.
    _rsvd0: u32 = 0,
    /// Signal-specific information.
    sigfield: extern union {
        fault: extern struct {
            /// Faulting address.
            addr: usize,
            /// Padding.
            _rsvd1: [104]u8 = @splat(0),
        },
        zero: extern struct {
            _rsvd: [112]u8 = @splat(0),
        },
    } = .{ .zero = .{} },
};
comptime {
    urd.comptimeAssert(@sizeOf(SigInfo) == 128, "Invalid SigInfo size.", .{});
}

/// Stack frame pushed before delivering a signal.
const Frame = extern struct {
    /// CPU context.
    sigframe: SigFrame,
    /// Signal information.
    siginfo: SigInfo,
};

/// Size in bytes of the red-zone.
const red_zone_size: u64 = switch (builtin.cpu.arch) {
    .x86_64 => 128, // SysV
    .aarch64, .riscv64 => 0,
    else => @compileError("Unsupported architecture."),
};

/// Handles saving and restoring FP context in sigframe.
const FpContext = switch (builtin.cpu.arch) {
    .aarch64 => struct {
        /// Magic number.
        const fpsimd_magic = 0x46508001;

        /// Header of a record.
        const Head = extern struct {
            magic: u32,
            size: u32,
        };

        /// FP/SIMD state record.
        const FpSimd = extern struct {
            head: Head,
            fpsr: u32,
            fpcr: u32,
            vregs: [32][16]u8, // 32 128-bit vregisters.
        };

        /// Save the state into the sigframe.
        ///
        /// Returns the SP as is.
        fn save(sf: *SigFrame, sp: u64) !u64 {
            var state: arch.thread.FpuState align(16) = undefined;
            arch.thread.saveFpu(&state);

            const rec: FpSimd = .{
                .head = .{ .magic = fpsimd_magic, .size = @sizeOf(FpSimd) },
                .fpsr = state.fpsr,
                .fpcr = state.fpcr,
                .vregs = state.vregs,
            };
            @memcpy(sf.mcontext.reserved[0..@sizeOf(FpSimd)], std.mem.asBytes(&rec));

            return sp;
        }

        /// Restore the state from the sigframe.
        ///
        /// The FPU state is left untouched if there is no FP/SIMD record.
        fn restore(sf: *const SigFrame) void {
            const reserved = &sf.mcontext.reserved;
            var off: usize = 0;
            while (off + @sizeOf(Head) <= reserved.len) {
                const head = std.mem.bytesToValue(Head, reserved[off..][0..@sizeOf(Head)]);
                if (head.magic == 0 or head.size < @sizeOf(Head)) {
                    return;
                }
                if (head.size % 16 != 0) {
                    return;
                }
                if (off + head.size > reserved.len) {
                    return;
                }

                if (head.magic == fpsimd_magic and head.size >= @sizeOf(FpSimd)) {
                    const rec = std.mem.bytesToValue(FpSimd, reserved[off..][0..@sizeOf(FpSimd)]);
                    var state: arch.thread.FpuState align(16) = .{
                        .vregs = rec.vregs,
                        .fpsr = rec.fpsr,
                        .fpcr = rec.fpcr,
                    };
                    arch.thread.restoreFpu(&state);
                    return;
                }
                off += head.size;
            }
        }
    },

    .x86_64 => struct {
        /// Required alignment in bytes of the XSAVE area.
        const xarea_align = 64;
        /// Magic number indicating the XSAVE area.
        const xstate_magic1 = 0x46505853;
        /// Magic number placed after the XSAVE area.
        const xstate_magic2 = 0x46505845;
        /// Offset in the XSAVE area of the SW reserved area.
        const sw_reserved_offset = 464;

        /// SW reserved bytes in the XSAVE area.
        const SwBytes = extern struct {
            /// When set to magic1, this is an xstate context. Otherwise, legacy frame.
            magic1: u32,
            /// Total size in bytes of the fpstate area.
            extended_size: u32,
            /// Feature bit mask that's present in the memory layout.
            xfeatures: u64,
            /// Size in bytes of the XSAVE area.
            xstate_size: u32,
            ///
            _padding: [7]u32 = @splat(0),
        };

        /// Save the state onto the user stack.
        ///
        /// Returns the lowest user stack address occupied by the saved state.
        fn save(sf: *SigFrame, sp: u64) !u64 {
            // Copy to kernel buffer first.
            const size = arch.thread.getFpuStateSize();
            const total = size + @sizeOf(u32); // + for trailing magic2
            const raw = try mem.bin.alloc(u8, total + xarea_align);
            defer mem.bin.free(raw);
            const buf = raw[std.mem.alignPointerOffset(raw.ptr, xarea_align).?..][0..total];
            @memset(buf, 0);
            arch.thread.saveFpu(buf.ptr);

            // Describe the extent of the area.
            const sw: SwBytes = .{
                .magic1 = xstate_magic1,
                .extended_size = @intCast(total),
                .xfeatures = arch.thread.fpuXfeatures(),
                .xstate_size = @intCast(size),
            };
            @memcpy(buf[sw_reserved_offset..][0..@sizeOf(SwBytes)], std.mem.asBytes(&sw));
            std.mem.writeInt(u32, buf[size..][0..@sizeOf(u32)], xstate_magic2, .little);

            // Put the saved state onto the user stack.
            const uaddr = (sp - total) & ~@as(u64, xarea_align - 1);
            try urd.uaccess.copyToUser(uaddr, buf);

            // Update sigframe information.
            sf.flags.fp = true;
            sf.mcontext.fpstate = uaddr;

            return uaddr;
        }

        /// Restore the state from the sigframe.
        ///
        /// The FPU state is left untouched if the area can't be read or has an invalid header.
        fn restore(sf: *const SigFrame) void {
            // Copy from user stack into the kernel buffer first.
            const size = arch.thread.getFpuStateSize();
            const raw = mem.bin.alloc(u8, size + xarea_align) catch return;
            defer mem.bin.free(raw);
            const buf = raw[std.mem.alignPointerOffset(raw.ptr, xarea_align).?..][0..size];
            urd.uaccess.copyFromUser(buf, sf.mcontext.fpstate) catch return;

            // Validate FPU state so that restoring it always succeeds.
            if (!arch.thread.isValidFpuState(buf)) {
                return;
            }

            arch.thread.restoreFpu(buf.ptr);
        }
    },

    .riscv64 => struct {
        /// Save the state into the sigframe.
        ///
        /// Only D extension is supported.
        fn save(sf: *SigFrame) void {
            var state: arch.thread.FpuState align(16) = undefined;
            arch.thread.saveFpu(&state);

            sf.mcontext.fpregs.d = .{
                .f = state.f,
                .fcsr = @truncate(state.fcsr),
            };
        }

        /// Restore the state from the sigframe.
        ///
        /// Only D extension is supported.
        fn restore(sf: *const SigFrame) void {
            const d = &sf.mcontext.fpregs.d;
            var state: arch.thread.FpuState align(16) = .{
                .f = d.f,
                .fcsr = d.fcsr & 0xFF,
            };
            arch.thread.restoreFpu(&state);
        }
    },

    else => @compileError("Unsupported architecture."),
};

/// Check if signals can be delivered in the current context.
fn isDeliverable(_: SigInt, ctx: *const Context) bool {
    switch (builtin.cpu.arch) {
        .aarch64 => {
            return ctx.isFromUserMode(); // only deliver when returning to EL0
        },

        .x86_64 => {
            return ctx.isFromUserMode(); // only deliver when returning to Ring-3.
        },

        .riscv64 => {
            return ctx.sstatus.spp == .user; // only deliver when returning to U-mode.
        },

        else => @compileError("Unsupported architecture."),
    }
}

// =============================================================
// Internals
// =============================================================

/// Setup sigframe and modify the user context to execute the signal handler.
fn setupSigFrame(ctx: *Context, th: *Thread, signo: SigInt, action: Action) !void {
    const trampoline = if (th.sigstate.trampoline) |addr|
        addr
    else
        try allocateTrampoline(th);

    switch (builtin.cpu.arch) {
        .aarch64 => {
            var local: Frame = std.mem.zeroes(Frame);

            // Save user context into the sigframe.
            const regs: *const [31]u64 = @ptrCast(ctx);
            const sf = &local.sigframe;
            {
                sf.saved_mask = th.sigstate.blocked;
                sf.mcontext = .{
                    .fault_addr = th.sigstate.fault,
                    .regs = regs.*,
                    .sp = ctx.sp_el0,
                    .pc = ctx.pc,
                    .pstate = ctx.pstate,
                };
            }

            // Push signal information.
            const si = &local.siginfo;
            {
                si.signo = @intCast(signo);
                si.sigfield = switch (@as(Signal, @fromBackingInt(@intCast(signo)))) {
                    .segv, .ill, .fpe, .bus, .trap => .{ .fault = .{
                        .addr = th.sigstate.fault,
                    } },
                    else => .{ .zero = .{} },
                };
            }

            // Push the FP state skipping red-zone.
            const fp_sp = try FpContext.save(sf, ctx.sp_el0 - red_zone_size);
            const frame_uaddr = (fp_sp - @sizeOf(Frame)) & ~@as(u64, 0xF);

            // Copy constructed sigframe and siginfo to user space.
            try urd.uaccess.copyToUser(frame_uaddr, std.mem.asBytes(&local));

            // Modify user context to execute the signal handler.
            ctx.x0 = signo;
            ctx.x1 = frame_uaddr + @offsetOf(Frame, "siginfo");
            ctx.x2 = frame_uaddr + @offsetOf(Frame, "sigframe");
            ctx.pc = action.handler;
            ctx.sp_el0 = frame_uaddr;
            ctx.x30 = trampoline;
        },

        .x86_64 => {
            var local: Frame = std.mem.zeroes(Frame);

            // Save user context into the sigframe.
            const sf = &local.sigframe;
            {
                sf.saved_mask = th.sigstate.blocked;
                sf.mcontext = .{
                    .r8 = ctx.r8,
                    .r9 = ctx.r9,
                    .r10 = ctx.r10,
                    .r11 = ctx.r11,
                    .r12 = ctx.r12,
                    .r13 = ctx.r13,
                    .r14 = ctx.r14,
                    .r15 = ctx.r15,
                    .rdi = ctx.rdi,
                    .rsi = ctx.rsi,
                    .rbp = ctx.rbp,
                    .rbx = ctx.rbx,
                    .rdx = ctx.rdx,
                    .rax = ctx.rax,
                    .rcx = ctx.rcx,
                    .rsp = ctx.rsp,
                    .rip = ctx.rip,
                    .flags = ctx.rflags,
                    .cs = @truncate(ctx.cs),
                    .gs = 0, // TODO
                    .fs = 0, // TODO
                    .ss = @truncate(ctx.ss),
                    .err = 0, // TODO
                    .trapno = 0, // TODO
                    .oldmask = 0, // TODO
                    .cr2 = th.sigstate.fault,
                };
            }

            // Push signal information.
            const si = &local.siginfo;
            {
                si.signo = @intCast(signo);
                si.sigfield = switch (@as(Signal, @fromBackingInt(@intCast(signo)))) {
                    .segv, .ill, .fpe, .bus, .trap => .{ .fault = .{
                        .addr = th.sigstate.fault,
                    } },
                    else => .{ .zero = .{} },
                };
            }

            // Push the FP state skipping red-zone.
            const fp_sp = try FpContext.save(sf, ctx.rsp - red_zone_size);
            const frame_uaddr = (fp_sp - @sizeOf(Frame)) & ~@as(u64, 0xF);
            // Copy constructed sigframe to user space.
            try urd.uaccess.copyToUser(frame_uaddr, std.mem.asBytes(&local));

            // Push the trampoline address as the return address for the handler.
            const ret_uaddr = frame_uaddr - @sizeOf(u64);
            try urd.uaccess.putUser(u64, ret_uaddr, trampoline);

            // Modify user context to execute the signal handler.
            ctx.rdi = signo;
            ctx.rsi = frame_uaddr + @offsetOf(Frame, "siginfo");
            ctx.rdx = frame_uaddr + @offsetOf(Frame, "sigframe");
            ctx.rip = action.handler;
            ctx.rsp = ret_uaddr;
        },

        .riscv64 => {
            var local: Frame = std.mem.zeroes(Frame);

            // Save user context into the sigframe.
            const sf = &local.sigframe;
            {
                sf.saved_mask = th.sigstate.blocked;
                sf.mcontext.gregs = .{
                    ctx.sepc, ctx.ra, ctx.sp,  ctx.gp,  ctx.tp, ctx.t0, ctx.t1, ctx.t2,
                    ctx.s0,   ctx.s1, ctx.a0,  ctx.a1,  ctx.a2, ctx.a3, ctx.a4, ctx.a5,
                    ctx.a6,   ctx.a7, ctx.s2,  ctx.s3,  ctx.s4, ctx.s5, ctx.s6, ctx.s7,
                    ctx.s8,   ctx.s9, ctx.s10, ctx.s11, ctx.t3, ctx.t4, ctx.t5, ctx.t6,
                };
            }

            // Save FP state.
            FpContext.save(sf);

            // Push signal information.
            const si = &local.siginfo;
            {
                si.signo = @intCast(signo);
                si.sigfield = switch (@as(Signal, @fromBackingInt(@intCast(signo)))) {
                    .segv, .ill, .fpe, .bus, .trap => .{ .fault = .{
                        .addr = th.sigstate.fault,
                    } },
                    else => .{ .zero = .{} },
                };
            }

            // Copy constructed sigframe and siginfo to user space.
            const frame_uaddr = (ctx.sp - red_zone_size - @sizeOf(Frame)) & ~@as(u64, 0xF);
            try urd.uaccess.copyToUser(frame_uaddr, std.mem.asBytes(&local));

            // Modify user context to execute the signal handler.
            ctx.a0 = signo;
            ctx.a1 = frame_uaddr + @offsetOf(Frame, "siginfo");
            ctx.a2 = frame_uaddr + @offsetOf(Frame, "sigframe");
            ctx.sepc = action.handler;
            ctx.sp = frame_uaddr;
            ctx.ra = trampoline;
        },

        else => @compileError("Unsupported architecture."),
    }
}

/// Allocate a per-thread trampoline page.
fn allocateTrampoline(th: *Thread) !usize {
    // Map as user-RWX kernel-RWX.
    const uva = try th.vmm.mapAnon(mem.page_size, .{
        .ur = true,
        .uw = true,
        .ux = true,
        .kr = true,
        .kw = true,
        .kx = true,
    });

    // Place the trampoline code.
    const tramp = generateTrampoline();
    const src: [*]const u8 = @ptrFromInt(@intFromPtr(tramp.code));
    try urd.uaccess.copyToUser(uva, src[0..tramp.size]);

    // Remap as user-RX kernel-RX.
    try th.vmm.remap(uva, mem.page_size, .{
        .ur = true,
        .uw = false,
        .ux = true,
        .kr = true,
        .kw = false,
        .kx = true,
    });

    th.sigstate.trampoline = uva;
    return uva;
}

const Trampoline = struct {
    /// Trampoline code.
    code: *const fn () callconv(.naked) noreturn,
    /// Size in bytes of the trampoline code.
    size: usize,
};

/// Generate architecture-specific trampoline code for signal handlers.
fn generateTrampoline() Trampoline {
    return switch (builtin.cpu.arch) {
        .aarch64 => .{
            .size = 8,
            .code = struct {
                fn f() callconv(.naked) noreturn {
                    asm volatile (
                        \\movz x8, #139 // rt_sigreturn
                        \\svc  #0
                    );
                }
            }.f,
        },

        .x86_64 => .{
            .size = 7,
            .code = struct {
                fn f() callconv(.naked) noreturn {
                    asm volatile (
                        \\movl $15, %eax // rt_sigreturn
                        \\syscall
                    );
                }
            }.f,
        },

        .riscv64 => .{
            .size = 8,
            .code = struct {
                fn f() callconv(.naked) noreturn {
                    asm volatile (
                        \\li a7, 139 // rt_sigreturn
                        \\ecall
                    );
                }
            }.f,
        },

        else => @compileError("Unsupported architecture."),
    };
}

// =============================================================
// Default handlers
// =============================================================

/// Get a default handler for the given signal number.
fn getDefaultHandler(signo: Signal) *const fn (Signal) void {
    return switch (signo) {
        .child, .cont, .winch => defaultIgnore,
        .stop, .tstp, .ttin, .ttou => defaultStop,
        else => defaultAbort,
    };
}

/// Default signal handler to abort.
fn defaultAbort(signo: Signal) void {
    task.exitGroup(.{ .signal = signo });
}

/// Default signal handler to stop.
fn defaultStop(signo: Signal) void {
    const th = sched.getCurrent();
    const group = th.group;
    if (group.stop(th, signo)) {
        task.notifyJobChange(group);
    }
}

/// Default signal handler that does nothing.
fn defaultIgnore(_: Signal) void {}

// =============================================================
// Imports
// =============================================================

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.signal);
const common = @import("common");
const arch = @import("arch").impl;
const Context = arch.exception.Context;
const urd = @import("urthr");
const mem = urd.mem;
const sched = urd.sched;
const task = urd.task;
const Thread = task.thread.Thread;
const SpinLock = urd.sync.SpinLock;
const Event = urd.sync.Event;
