/// syscall: clock_gettime
pub fn sysClockGetTime(clock: ClockType, tp: *Timespec) ReturnType {
    if (std.enums.tagName(@TypeOf(clock), clock) == null) {
        return .err(.inval);
    }

    const ns = urd.time.getTime(clock.to());
    const ts = Timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    uaccess.putUser(Timespec, tp, ts) catch return .err(.fault);

    return .success(0);
}

/// syscall: clock_settime
pub fn sysClockSetTime(clock: ClockType, tp: *align(1) const Timespec) ReturnType {
    if (std.enums.tagName(@TypeOf(clock), clock) == null) {
        return .err(.inval);
    }
    if (clock != .realtime) {
        return .err(.inval);
    }
    if (!sched.getCurrent().group.getCredential().isPrivileged()) {
        return .err(.perm);
    }

    const ts = uaccess.getUser(Timespec, tp) catch {
        return .err(.fault);
    };
    const ns = ts.toNs() orelse {
        return .err(.inval);
    };

    urd.time.setRealtime(ns) catch {
        return .err(.inval);
    };

    return .success(0);
}

/// syscall: gettimeofday
pub fn sysGetTimeOfDay(tv: ?*align(1) TimeVal, tz: ?*align(1) Timezone) ReturnType {
    if (tv) |out| {
        uaccess.putUser(TimeVal, out, .fromNs(urd.time.getRealtime())) catch {
            return .err(.fault);
        };
    }
    if (tz) |out| {
        uaccess.putUser(Timezone, out, .{}) catch {
            return .err(.fault);
        };
    }

    return .success(0);
}

/// syscall: clock_nanosleep
pub fn sysClockNanoSleep(clock: ClockType, flags: SleepFlags, rqtp: *const Timespec, rmtp: ?*Timespec) ReturnType {
    if (std.enums.tagName(@TypeOf(clock), clock) == null) {
        return .err(.inval);
    }
    const req = uaccess.getUser(
        Timespec,
        rqtp,
    ) catch return .err(.fault);
    const req_ns = req.toNs() orelse {
        return .err(.inval);
    };

    // Block until the absolute deadline.
    if (flags == .abstime) {
        const deadline_ns = req_ns;
        const now_ns = urd.time.getTime(clock.to());
        if (deadline_ns > now_ns) {
            const remaining_us = (deadline_ns - now_ns) / std.time.ns_per_us;
            if (sleep(remaining_us) != 0) {
                return .err(.intr);
            }
        }
        return .success(0);
    }

    // Block until the specified duration has passed.
    return sleepRelative(req_ns, rmtp);
}

/// syscall: nanosleep
pub fn sysNanoSleep(rqtp: *const Timespec, rmtp: ?*Timespec) ReturnType {
    const req = uaccess.getUser(
        Timespec,
        rqtp,
    ) catch return .err(.fault);
    const req_ns = req.toNs() orelse {
        return .err(.inval);
    };

    return sleepRelative(req_ns, rmtp);
}

/// Sleep for the given relative duration.
fn sleepRelative(duration_ns: u64, rmtp: ?*Timespec) ReturnType {
    const left_ns = sleep(duration_ns / std.time.ns_per_us);

    if (rmtp) |r| {
        uaccess.putUser(Timespec, r, .fromNs(left_ns)) catch return .err(.fault);
    }
    return if (left_ns == 0) .success(0) else .err(.intr);
}

/// Sleep for the given duration until interrupted.
///
/// Returns the time in nanoseconds left.
fn sleep(duration_us: u64) u64 {
    const end_ns = urd.time.getMonotonic() +| duration_us * std.time.ns_per_us;
    while (true) {
        urd.task.signal.stopPoint();

        const left_ns = end_ns -| urd.time.getMonotonic();
        const interrupted = urd.task.signal.shouldInterrupt(sched.getCurrent());
        if (left_ns == 0 or interrupted) {
            return left_ns;
        }
        const left_duration = std.math.divCeil(u64, left_ns, std.time.ns_per_us) catch unreachable;
        urd.time.sleepUs(left_duration, .interruptible);
    }
}

/// syscall: setitimer
pub fn sysSetItimer(which: ItimerWhich, new_value: *const ItimerVal, old_value: ?*ItimerVal) ReturnType {
    if (which != .real) {
        log.warn("Only ITIMER_REAL is supported.", .{});
        return .err(.nosys);
    }

    const knew_value = uaccess.getUser(ItimerVal, new_value) catch {
        return .err(.fault);
    };
    const value_ns = knew_value.it_value.toNs() orelse return .err(.inval);
    const interval_ns = knew_value.it_interval.toNs() orelse return .err(.inval);
    const th = sched.getCurrent();
    const old = th.itimer.set(value_ns, interval_ns);

    if (old_value) |out| {
        uaccess.putUser(ItimerVal, out, .{
            .it_value = .fromNs(old.value_ns),
            .it_interval = .fromNs(old.interval_ns),
        }) catch return .err(.fault);
    }

    return .success(0);
}

/// syscall: timerfd_create
pub fn sysTimerfdCreate(clock: ClockType, flags: posix.fs.OpenFlags) ReturnType {
    if (std.enums.tagName(@TypeOf(clock), clock) == null) {
        return .err(.inval);
    }
    if (!flags.isFit(.{ .nonblock = true, .cloexec = true })) {
        return .err(.inval);
    }

    // Create a new timer object.
    const file = fs.createTimer(clock.to()) catch {
        return .err(.nomem);
    };
    defer file.unref();
    file.status_flags.nonblock = flags.nonblock;

    // Put the object into the fdtable.
    const fd = sched.getCurrent().fs.fdtbl.allocAt(0, file, .{
        .cloexec = flags.cloexec,
    }) catch return .err(.mfile);

    return .success(@intCast(fd));
}

/// syscall: timerfd_settime
pub fn sysTimerfdSetTime(fd: usize, flags: TimerfdFlags, new_value: *align(1) const Itimerspec, old_value: ?*align(1) Itimerspec) ReturnType {
    if (flags._reserved != 0 or flags.cancel_on_set) {
        return .err(.inval);
    }

    const knew_value = uaccess.getUser(Itimerspec, new_value) catch {
        return .err(.fault);
    };
    const new: Itimer.Value = .{
        .value_ns = knew_value.value.toNs() orelse return .err(.inval),
        .interval_ns = knew_value.interval.toNs() orelse return .err(.inval),
    };

    const file = getFile(fd) orelse return .err(.badf);
    defer file.unref();
    const old = fs.TimerFs.setTime(file, new, flags.abstime) catch {
        return .err(.inval);
    };

    if (old_value) |out| {
        uaccess.putUser(Itimerspec, out, .fromSetting(old)) catch {
            return .err(.fault);
        };
    }

    return .success(0);
}

/// syscall: timerfd_gettime
pub fn sysTimerfdGetTime(fd: usize, value: *align(1) Itimerspec) ReturnType {
    const file = getFile(fd) orelse return .err(.badf);
    defer file.unref();
    const cur = fs.TimerFs.getTime(file) catch return .err(.inval);

    uaccess.putUser(Itimerspec, value, .fromSetting(cur)) catch {
        return .err(.fault);
    };

    return .success(0);
}

/// Kind of interval timer.
const ItimerWhich = enum(u32) {
    /// Decrements in real time, and delivers SIGALRM upon expiration.
    real = 0,
    /// Decrements only when the process is executing, and delivers SIGVTALRM upon expiration.
    virtual = 1,
    /// Decrements both when the process executes and when the system is executing on behalf of the process
    prof = 2,

    _,
};

/// Interval timer value representation.
const ItimerVal = extern struct {
    /// Next expiration time.
    it_interval: TimeVal,
    /// Current value.
    it_value: TimeVal,
};

/// Timer setting of timerfd.
const Itimerspec = extern struct {
    /// Reload interval.
    interval: Timespec,
    /// Time of the next expiration.
    value: Timespec,

    fn fromSetting(setting: Itimer.Value) Itimerspec {
        return .{
            .interval = .fromNs(setting.interval_ns),
            .value = .fromNs(setting.value_ns),
        };
    }
};

const ClockType = enum(u32) {
    /// A settable system-wire real-time clock.
    realtime = 0,
    /// A nonsettable, monotonically increasing clock that measures time since some unspecified point in the past.
    monotonic = 1,

    _,

    /// Convert POSIX clock type to kernel clock representation.
    fn to(self: ClockType) urd.time.Clock {
        return switch (self) {
            .realtime => .realtime,
            .monotonic => .monotonic,
            _ => unreachable,
        };
    }
};

/// Obsolete timezone information.
const Timezone = extern struct {
    /// Minutes west of Greenwich.
    minuteswest: i32 = 0,
    /// Type of DST correction.
    dsttime: i32 = 0,
};

const SleepFlags = enum(u32) {
    /// Interpret the value as an absolute time as measured by the specified clock.
    abstime = 1,

    _,
};

const TimerfdFlags = packed struct(u32) {
    /// Interpret the value as an absolute time.
    abstime: bool = false,
    /// Cancel the timer when the clock is set discontinuously.
    cancel_on_set: bool = false,
    /// Not used.
    _reserved: u30 = 0,
};

// =============================================================
// Helpers
// =============================================================

/// Get a file from the given file descriptor.
///
/// Caller must release the reference of the returned file.
fn getFile(fd: usize) ?*fs.File {
    return sched.getCurrent().fs.fdtbl.get(fd) catch null;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.ptime);
const urd = @import("urthr");
const sched = urd.sched;
const ReturnType = urd.syscall.ReturnType;
const posix = urd.posix;
const uaccess = urd.uaccess;
const fs = urd.fs;
const Itimer = urd.task.Itimer;
const Timespec = urd.posix.Timespec;
const TimeVal = urd.posix.Timeval;
