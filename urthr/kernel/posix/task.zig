/// syscall: exit
pub fn sysExit(code: i32) ReturnType {
    task.exit(.{ .code = code });
}

/// syscall: exit_group
pub fn sysExitGroup(code: i32) ReturnType {
    task.exitGroup(.{ .code = code });
}

/// syscall: wait4
pub fn sysWait4(pid: i32, wstatus: ?*i32, options: WaitOptions, rusage: usize) ReturnType {
    const result = task.waitChild(pid, .{
        .nowait = options.nohang,
        .stopped = options.untraced,
        .continued = options.continued,
    }) catch |err| switch (err) {
        error.NoChild => return .err(.child),
        error.Interrupted => return .err(.restartsys),
    } orelse return .success(0);

    if (wstatus) |ws| {
        const status: i32 = switch (result.status) {
            .exited => |e| switch (e) {
                .code => |c| (c & 0xFF) << 8,
                .signal => |s| @intCast(@backingInt(s) & 0x7F),
            },
            .stopped => |s| @intCast((@backingInt(s) << 8) | 0x7F),
            .continued => 0xFFFF,
        };
        urd.uaccess.putUser(
            i32,
            ws,
            status,
        ) catch return .err(.fault);
    }

    if (rusage != 0) {
        const usage = Rusage{
            .utime = .fromNs(urd.time.ticksToNs(result.cpu_times.user)),
            .stime = .fromNs(urd.time.ticksToNs(result.cpu_times.sys)),
        };
        urd.uaccess.copyToUser(rusage, std.mem.asBytes(&usage)) catch return .err(.fault);
    }

    return .success(@intCast(result.pid));
}

const WaitOptions = packed struct(u32) {
    /// Dont't block waiting.
    nohang: bool,
    /// Report stopped children.
    untraced: bool,
    /// Reserved.
    _2: u1 = 0,
    /// Report continued children.
    continued: bool,
    /// Reserved.
    _4: u28 = 0,
};

/// syscall: getrusage
pub fn sysGetRusage(who: Rusage.Who, usage: *align(1) Rusage) ReturnType {
    const cur = sched.getCurrent();
    const time = switch (who) {
        .self => cur.group.getCpuTimes(),
        .children => cur.group.getChildrenCpuTimes(),
        .thread => cur.cpu.times,
        _ => return .err(.inval),
    };

    const res = Rusage{
        .utime = .fromNs(urd.time.ticksToNs(time.user)),
        .stime = .fromNs(urd.time.ticksToNs(time.sys)),
    };
    urd.uaccess.copyToUser(usage, std.mem.asBytes(&res)) catch return .err(.fault);

    return .success(0);
}

/// Resource usage.
const Rusage = extern struct {
    /// User CPU time used.
    utime: urd.posix.Timeval,
    /// System CPU time used.
    stime: urd.posix.Timeval,
    /// Not implemented fields.
    _rest: [14]i64 = @splat(0),

    const Who = enum(i32) {
        /// Calling process, sum of resources used by all threads in the process.
        self = 0,
        /// All children of the calling process that have terminated and been waited for.
        children = -1,
        /// Calling thread.
        thread = 1,

        _,
    };
};

/// Convert raw timer ticks to userland clock ticks.
fn ticksToUserTicks(ticks: u64) i64 {
    return @intCast(urd.time.ticksToUserHz(ticks));
}

/// syscall: times
pub fn sysTimes(buf: ?*align(1) Tms) ReturnType {
    const group = sched.getCurrent().group;
    const own = group.getCpuTimes();
    const children = group.getChildrenCpuTimes();

    if (buf) |b| {
        urd.uaccess.putUser(Tms, b, .{
            .utime = ticksToUserTicks(own.user),
            .stime = ticksToUserTicks(own.sys),
            .cutime = ticksToUserTicks(children.user),
            .cstime = ticksToUserTicks(children.sys),
        }) catch return .err(.fault);
    }

    const ns_per_tick = std.time.ns_per_s / urd.time.user_hz;
    return .success(@intCast(urd.time.getMonotonic() / ns_per_tick));
}

/// Process times.
const Tms = extern struct {
    /// User time.
    utime: i64,
    /// System time.
    stime: i64,
    /// User time of children.
    cutime: i64,
    /// System time of children.
    cstime: i64,
};

/// syscall: clone
pub fn sysClone(flags: CloneFlags, stack: usize, parent_tidp: usize, arg4: usize, arg5: usize) ReturnType {
    // The order of the last two arguments depends on the architecture.
    const child_tidp, const tls = switch (builtin.cpu.arch) {
        .x86_64 => .{ arg4, arg5 },
        .aarch64, .riscv64 => .{ arg5, arg4 },
        else => @compileError("Unsupported architecture."),
    };

    if (flags.pidfd) urd.unimplemented("clone: pidfd");
    if (flags.ptrace) urd.unimplemented("clone: ptrace");
    if (flags.parent) urd.unimplemented("clone: share parent");

    if (flags.thread and !flags.sighand) return .err(.inval);
    if (flags.sighand and !flags.vm) return .err(.inval);

    if (flags.parent_settid and parent_tidp != 0 and !uaccess.accessOk(parent_tidp, @sizeOf(u32))) {
        return .err(.fault);
    }
    if (flags.child_clear_tid and child_tidp != 0 and !uaccess.accessOk(child_tidp, @sizeOf(u32))) {
        return .err(.fault);
    }

    const ch_flags = std.mem.zeroInit(task.CloneFlags, .{
        .vm = flags.vm,
        .suspend_parent = flags.vfork,
        .thread = flags.thread,
        .sighand = flags.sighand,
        .fs = flags.fs,
        .files = flags.files,
        .child_tidp = if (flags.child_clear_tid and child_tidp != 0)
            @as(*u32, @ptrFromInt(child_tidp))
        else
            null,
        .parent_tidp = if (flags.parent_settid and parent_tidp != 0)
            @as(*u32, @ptrFromInt(parent_tidp))
        else
            null,
        .tls = if (flags.settls) tls else null,
    });
    const child = task.clone(
        ch_flags,
        stack,
    ) catch return .err(.nomem);

    return .success(@bitCast(@as(u64, child.id)));
}

/// syscall: fork
pub fn sysFork() ReturnType {
    const child = task.clone(.{
        .vm = false,
        .suspend_parent = false,
        .thread = false,
        .sighand = false,
        .fs = false,
        .files = false,
    }, 0) catch return .err(.nomem);

    return .success(@bitCast(@as(u64, child.group.getTgid())));
}

/// syscall: vfork
pub fn sysVfork() ReturnType {
    const child = task.clone(.{
        .vm = true,
        .suspend_parent = true,
        .thread = false,
        .sighand = false,
        .fs = false,
        .files = false,
    }, 0) catch return .err(.nomem);

    return .success(@bitCast(@as(u64, child.group.getTgid())));
}

/// Linux compatible flags for clone syscall.
const CloneFlags = packed struct(u64) {
    /// Signal to send to the parent on child termination.
    csignal: u8,
    /// Share VM.
    vm: bool,
    /// Share FS info.
    fs: bool,
    /// Shares open files.
    files: bool,
    /// Share signal handlers and blocked signals.
    sighand: bool,
    /// A pidfd should be placed in parent.
    pidfd: bool,
    /// Continue tracing in the child.
    ptrace: bool,
    /// Suspend the parent until the child exits or calls execve.
    vfork: bool,
    /// Have the same parent as the cloner.
    parent: bool,
    /// Have the same thread group.
    thread: bool,
    /// Reserved.
    _17: u2 = 0,
    /// TLS descriptor is set to the given value.
    settls: bool,
    /// Store the child thread ID at the location pointed to the given value in the parent's memory.
    parent_settid: bool,
    /// Clear and futex-wake the word when the child exits.
    child_clear_tid: bool,
    /// Reserved.
    _22: u42 = 0,
};

/// syscall: execve
pub fn sysExecve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) ReturnType {
    const max_argv = 128;
    const max_envp = 128;
    const arg_max = 8 * 1024;

    // Copy the path every argv / envp string into a kernel-side buffer.
    var bump: [arg_max]u8 = undefined;
    var used: usize = 0;
    const S = struct {
        fn take(buf: []u8, off: *usize, uptr: usize) error{ Fault, TooBig }![]const u8 {
            const s = urd.uaccess.copyString(buf[off.*..], uptr) catch {
                return error.Fault;
            };
            const start = off.*;
            off.* += s.len + 1; // +1 for NULL
            if (off.* > buf.len) return error.TooBig;
            return buf[start .. start + s.len];
        }
    };

    // Copy path string to kernel.
    const kpath = S.take(
        &bump,
        &used,
        @intFromPtr(path),
    ) catch |e| return switch (e) {
        error.Fault => .err(.fault),
        error.TooBig => .err(.toobig),
    };

    // Copy arguments to kernel.
    var args: [max_argv][]const u8 = undefined;
    var argc: usize = 0;
    while (true) : (argc += 1) {
        if (argc == max_argv) return .err(.toobig);

        const p = urd.uaccess.getUser(
            usize,
            @intFromPtr(argv) + argc * @sizeOf(usize),
        ) catch return .err(.fault);
        if (p == 0) break;

        args[argc] = S.take(&bump, &used, p) catch |e| return switch (e) {
            error.Fault => .err(.fault),
            error.TooBig => .err(.toobig),
        };
    }

    // Copy environment variables to kernel.
    var envs: [max_envp][]const u8 = undefined;
    var envc: usize = 0;
    while (true) : (envc += 1) {
        if (envc == max_envp) return .err(.toobig);

        const p = urd.uaccess.getUser(
            usize,
            @intFromPtr(envp) + envc * @sizeOf(usize),
        ) catch return .err(.fault);
        if (p == 0) break;

        envs[envc] = S.take(&bump, &used, p) catch |e| return switch (e) {
            error.Fault => .err(.fault),
            error.TooBig => .err(.toobig),
        };
    }

    urd.task.execve(
        kpath,
        args[0..argc],
        envs[0..envc],
    ) catch |err| return switch (err) {
        error.InvalidArgument => .err(.inval),
        error.OutOfMemory => .err(.nomem),
        error.InvalidElf, error.NotSupported => .err(.noexec),
        error.NotFound => .err(.noent),
        error.NotDirectory => .err(.notdir),
        error.NoPermission => .err(.nacces),
        error.Busy => .err(.busy),
        else => .err(.inval),
    };

    unreachable;
}

/// syscall: set_tid_address
pub fn sysSetTidAddress(tidptr: usize) ReturnType {
    const cur = sched.getCurrent();
    cur.clear_child_tid = if (tidptr == 0)
        null
    else
        @ptrFromInt(tidptr);

    return .success(@intCast(cur.id));
}

/// syscall: arch_prctl
pub fn sysArchPrctl(op: ArchPrctlOp, addr: u64) ReturnType {
    switch (op) {
        .set_fs => {
            arch.thread.setThreadPointer(addr);
            return .success(0);
        },
        else => return .err(.inval),
    }
}

/// Operations for arch_prctl syscall.
const ArchPrctlOp = enum(u32) {
    /// Set the 64-bit base for the FS register.
    set_fs = 0x1002,

    _,
};

/// syscall: getpid
pub fn sysGetPid() ReturnType {
    const current = sched.getCurrent();
    return .success(@bitCast(@as(u64, current.group.getTgid())));
}

/// syscall: getppid
pub fn sysGetPpid() ReturnType {
    const current = sched.getCurrent();
    return .success(@bitCast(@as(u64, current.group.getPpid())));
}

/// syscall: gettid
pub fn sysGetTid() ReturnType {
    const current = sched.getCurrent();
    return .success(@bitCast(@as(u64, current.id)));
}

/// syscall: getuid
pub fn sysGetUid() ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    return .success(@intCast(cred.uid));
}

/// syscall: geteuid
pub fn sysGetEuid() ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    return .success(@intCast(cred.euid));
}

/// syscall: getgid
pub fn sysGetGid() ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    return .success(@intCast(cred.gid));
}

/// syscall: getegid
pub fn sysGetEgid() ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    return .success(@intCast(cred.egid));
}

/// syscall: getresuid
pub fn sysGetResUid(ruid: *u32, euid: *u32, suid: *u32) ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    urd.uaccess.putUser(u32, ruid, cred.uid) catch return .err(.fault);
    urd.uaccess.putUser(u32, euid, cred.euid) catch return .err(.fault);
    urd.uaccess.putUser(u32, suid, cred.suid) catch return .err(.fault);
    return .success(0);
}

/// syscall: getresgid
pub fn sysGetResGid(rgid: *u32, egid: *u32, sgid: *u32) ReturnType {
    const cred = sched.getCurrent().group.getCredential();
    urd.uaccess.putUser(u32, rgid, cred.gid) catch return .err(.fault);
    urd.uaccess.putUser(u32, egid, cred.egid) catch return .err(.fault);
    urd.uaccess.putUser(u32, sgid, cred.sgid) catch return .err(.fault);
    return .success(0);
}

/// Value indicating to leave this ID unchanged.
const id_nochange: u32 = std.math.maxInt(u32);

/// syscall: setuid
pub fn sysSetUid(uid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (cred.isPrivileged()) {
        cred.uid = uid;
        cred.euid = uid;
        cred.suid = uid;
    } else if (uid == cred.uid or uid == cred.suid) {
        cred.euid = uid;
    } else {
        return .err(.perm);
    }
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setgid
pub fn sysSetGid(gid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (cred.isPrivileged()) {
        cred.gid = gid;
        cred.egid = gid;
        cred.sgid = gid;
    } else if (gid == cred.gid or gid == cred.sgid) {
        cred.egid = gid;
    } else {
        return .err(.perm);
    }
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setreuid
pub fn sysSetReUid(ruid: u32, euid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (!cred.isPrivileged()) {
        if (ruid != id_nochange and ruid != cred.uid and ruid != cred.euid)
            return .err(.perm);
        if (euid != id_nochange and euid != cred.uid and euid != cred.euid and euid != cred.suid)
            return .err(.perm);
    }

    const old_uid = cred.uid;
    if (ruid != id_nochange) cred.uid = ruid;
    if (euid != id_nochange) cred.euid = euid;
    if (ruid != id_nochange or cred.euid != old_uid) cred.suid = cred.euid;
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setregid
pub fn sysSetReGid(rgid: u32, egid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (!cred.isPrivileged()) {
        if (rgid != id_nochange and rgid != cred.gid and rgid != cred.egid)
            return .err(.perm);
        if (egid != id_nochange and egid != cred.gid and egid != cred.egid and egid != cred.sgid)
            return .err(.perm);
    }

    const old_gid = cred.gid;
    if (rgid != id_nochange) cred.gid = rgid;
    if (egid != id_nochange) cred.egid = egid;
    if (rgid != id_nochange or cred.egid != old_gid) cred.sgid = cred.egid;
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setresuid
pub fn sysSetResUid(ruid: u32, euid: u32, suid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (!cred.isPrivileged()) {
        if (ruid != id_nochange and ruid != cred.uid and ruid != cred.euid and ruid != cred.suid)
            return .err(.perm);
        if (euid != id_nochange and euid != cred.uid and euid != cred.euid and euid != cred.suid)
            return .err(.perm);
        if (suid != id_nochange and suid != cred.uid and suid != cred.euid and suid != cred.suid)
            return .err(.perm);
    }

    if (ruid != id_nochange) cred.uid = ruid;
    if (euid != id_nochange) cred.euid = euid;
    if (suid != id_nochange) cred.suid = suid;
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setresgid
pub fn sysSetResGid(rgid: u32, egid: u32, sgid: u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (!cred.isPrivileged()) {
        if (rgid != id_nochange and rgid != cred.gid and rgid != cred.egid and rgid != cred.sgid)
            return .err(.perm);
        if (egid != id_nochange and egid != cred.gid and egid != cred.egid and egid != cred.sgid)
            return .err(.perm);
        if (sgid != id_nochange and sgid != cred.gid and sgid != cred.egid and sgid != cred.sgid)
            return .err(.perm);
    }

    if (rgid != id_nochange) cred.gid = rgid;
    if (egid != id_nochange) cred.egid = egid;
    if (sgid != id_nochange) cred.sgid = sgid;
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setpgid
pub fn sysSetPgid(pid: i32, pgid: i32) ReturnType {
    const cur = sched.getCurrent();
    if (pid != 0 and @as(u32, @bitCast(pid)) != cur.group.getTgid()) {
        return .err(.perm);
    }
    if (pgid < 0) {
        return .err(.inval);
    }
    // Session leaders cannot change their pgid.
    if (cur.group.getTgid() == cur.group.getSid()) {
        return .err(.perm);
    }
    cur.group.setPgid(if (pgid == 0) cur.group.getTgid() else @bitCast(pgid));

    return .success(0);
}

/// syscall: getpgid
pub fn sysGetPgid(pid: i32) ReturnType {
    const cur = sched.getCurrent();
    if (pid != 0 and @as(u32, @bitCast(pid)) != cur.group.getTgid()) {
        return .err(.perm);
    }
    return .success(@intCast(cur.group.getPgid()));
}

/// syscall: getgroups
pub fn sysGetGroups(size: i32, list: ?[*]u32) ReturnType {
    const cred = sched.getCurrent().group.getCredential();

    if (size < 0) {
        return .err(.inval);
    }
    if (size == 0) {
        return .success(@intCast(cred.ngroups));
    }
    if (size < cred.ngroups) {
        return .err(.inval);
    }

    if (cred.ngroups != 0) {
        const uaddr = list orelse return .err(.fault);
        urd.uaccess.copySliceToUser(
            u32,
            uaddr,
            cred.groups[0..cred.ngroups],
        ) catch return .err(.fault);
    }

    return .success(@intCast(cred.ngroups));
}

/// syscall: setgroups
pub fn sysSetGroups(size: usize, list: [*]const u32) ReturnType {
    const group = sched.getCurrent().group;
    var cred = group.getCredential();

    if (!cred.isPrivileged()) {
        return .err(.perm);
    }
    if (size > task.Credential.ngroups_max) {
        return .err(.inval);
    }

    urd.uaccess.copySliceFromUser(
        u32,
        cred.groups[0..size],
        list,
    ) catch return .err(.fault);
    cred.ngroups = @intCast(size);
    group.setCredential(cred);

    return .success(0);
}

/// syscall: setsid
pub fn sysSetsid() ReturnType {
    const cur = sched.getCurrent();
    if (cur.group.getTgid() == cur.group.getPgid()) {
        // Already a process group leader.
        return .err(.perm);
    }
    cur.group.setSid(cur.group.getTgid());

    return .success(@intCast(cur.group.getSid()));
}

/// syscall: getsid
pub fn sysGetsid(pid: i32) ReturnType {
    const cur = sched.getCurrent();
    if (pid != 0 and @as(u32, @bitCast(pid)) != cur.group.getTgid()) {
        return .err(.perm);
    }

    return .success(@intCast(cur.group.getSid()));
}

/// syscall: reboot
pub fn sysReboot(magic1: u32, magic2: RebootMagic2, cmd: RebootCmd, _: ?*anyopaque) ReturnType {
    if (magic1 != reboot_magic1) {
        return .err(.inval);
    }
    switch (magic2) {
        .a, .b, .c, .d => {},
        _ => return .err(.inval),
    }

    return switch (cmd) {
        .restart,
        .restart2,
        => {
            syncFilesystems();
            board.reset(0);
            while (true) arch.halt();
        },
        .power_off,
        .halt,
        => {
            syncFilesystems();
            board.powerOff();
        },

        .cad_off,
        .cad_on,
        => .success(0),

        _ => .err(.inval),
    };
}

/// Flush all filesystems.
fn syncFilesystems() void {
    urd.fs.syncAll() catch |err| {
        log.warn("Failed to sync filesystems: {t}", .{err});
    };
}

/// First magic value required by the `reboot` syscall.
const reboot_magic1: u32 = 0xfee1dead;
/// Second magic value required by the `reboot` syscall.
const RebootMagic2 = enum(u32) {
    a = 0x28121969,
    b = 0x05121996,
    c = 0x16041998,
    d = 0x20112000,

    _,
};

/// Commands for the `reboot` syscall.
const RebootCmd = enum(u32) {
    /// Disable CAD (Ctrl+Alt+Del) handling.
    cad_off = 0,
    /// Enable CAD (Ctrl+Alt+Del) handling.
    cad_on = 0x89ABCDEF,
    /// The message "Restarting system." is printed, and a default restart is performed immediately.
    restart = 0x01234567,
    /// The message "System halted" is printed, and the system is halted.
    halt = 0xCDEF0123,
    /// The message "Power down" is printed, and the system is powered down.
    power_off = 0x4321FEDC,
    /// The message "Restarting system with command '%s'" is printed, and a restart is performed immediately.
    restart2 = 0xA1B2C3D4,

    _,
};

/// syscall: prlimit64
pub fn sysPrlimit64(pid: i32, resource: i32, new_rlim: usize, old_rlim: usize) ReturnType {
    if (pid != 0) {
        return .err(.perm);
    }

    // TODO: implement
    _ = resource;
    _ = new_rlim;
    _ = old_rlim;

    return .success(0);
}

/// syscall: getpriority
pub fn sysGetPriority(which: PriorityWhich, who: u32) ReturnType {
    if (checkPrioError(which, who)) |err| {
        return err;
    }

    return .success(@as(i64, thread.nice_max) + 1 - sched.getCurrent().nice);
}

/// syscall: setpriority
pub fn sysSetPriority(which: PriorityWhich, who: u32, prio: i32) ReturnType {
    if (checkPrioError(which, who)) |err| {
        return err;
    }

    const cur = sched.getCurrent();
    const nice: thread.Nice = @intCast(std.math.clamp(prio, thread.nice_min, thread.nice_max));
    if (nice < cur.nice and !cur.group.getCredential().isPrivileged()) {
        return .err(.nacces);
    }
    cur.nice = nice;

    return .success(0);
}

/// Check the target of of priority operations.
fn checkPrioError(which: PriorityWhich, who: u32) ?ReturnType {
    switch (which) {
        .process => {},
        .pgrp, .user => {
            log.warn("Only PRIO_PROCESS is supported.", .{});
            return .err(.nosys);
        },
        _ => return .err(.inval),
    }

    const cur = sched.getCurrent();
    return if (who == 0 or who == cur.id or who == cur.group.getTgid())
        null
    else
        .err(.srch);
}

const PriorityWhich = enum(u32) {
    /// A process.
    process = 0,
    /// A process group.
    pgrp = 1,
    /// All processes of a user.
    user = 2,

    _,
};

// =============================================================
// Imports
// =============================================================

const builtin = @import("builtin");
const std = @import("std");
const log = std.log.scoped(.pxtask);
const common = @import("common");
const Permission = common.mem.Permission;
const board = @import("board").impl;
const urd = @import("urthr");
const sched = urd.sched;
const task = urd.task;
const uaccess = urd.uaccess;
const arch = @import("arch").impl;
const sig = urd.task.signal;
const ReturnType = urd.syscall.ReturnType;
const thread = urd.task.thread;
