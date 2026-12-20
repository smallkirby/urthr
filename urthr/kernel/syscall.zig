// zig fmt: off

/// List of system calls.
///
/// NOTE that this table is referenced only at comptime to construct runtime constants.
const entries = switch (builtin.cpu.arch) {

// =============================================================
// Aarch64 and RISC-V
// =============================================================
.aarch64, .riscv64 => [_]Descriptor{
    // =============================================================
    // POSIX system calls.

    .new("getcwd",              17,     posix.fs.sysGetCwd),
    .new("dup",                 23,     posix.fs.sysDup),
    .new("dup3",                24,     posix.fs.sysDup3),
    .new("fcntl",               25,     posix.fs.sysFcntl),
    .new("ioctl",               29,     posix.fs.sysIoctl),
    .new("flock",               32,     posix.fs.sysFlock),
    .new("mkdirat",             34,     posix.fs.sysMkdirAt),
    .new("unlinkat",            35,     posix.fs.sysUnlinkAt),
    .new("symlinkat",           36,     posix.fs.sysSymlinkAt),
    .new("linkat",              37,     posix.fs.sysLinkAt),
    .new("renameat",            38,     posix.fs.sysRenameAt),
    .new("umount2",             39,     posix.fs.sysUmount2),
    .new("mount",               40,     posix.fs.sysMount),
    .new("statfs",              43,     posix.fs.sysStatfs),
    .new("fstatfs",             44,     posix.fs.sysFstatfs),
    .new("ftruncate",           46,     posix.fs.sysFtruncate),
    .new("sync",                81,     posix.fs.sysSync),
    .new("fsync",               82,     posix.fs.sysFsync),
    .new("fdatasync",           83,     posix.fs.sysFdataSync),
    .new("syncfs",              267,    posix.fs.sysSyncFs),
    .new("faccessat",           48,     posix.fs.sysFaccessAt),
    .new("chdir",               49,     posix.fs.sysChdir),
    .new("fchdir",              50,     posix.fs.sysFchdir),
    .new("fchmod",              52,     posix.fs.sysFchmod),
    .new("fchmodat",            53,     posix.fs.sysFchmodAt),
    .new("fchownat",            54,     posix.fs.sysFchownAt),
    .new("fchown",              55,     posix.fs.sysFchown),
    .new("openat",              56,     posix.fs.sysOpenAt),
    .new("close",               57,     posix.fs.sysClose),
    .new("pipe2",               59,     posix.fs.sysPipe2),
    .new("getdents64",          61,     posix.fs.sysGetDents64),
    .new("lseek",               62,     posix.fs.sysLseek),
    .new("read",                63,     posix.fs.sysRead),
    .new("write",               64,     posix.fs.sysWrite),
    .new("readv",               65,     posix.fs.sysReadv),
    .new("writev",              66,     posix.fs.sysWritev),
    .new("pread64",             67,     posix.fs.sysPread64),
    .new("pwrite64",            68,     posix.fs.sysPwrite64),
    .new("preadv",              69,     posix.fs.sysPreadv),
    .new("pwritev",             70,     posix.fs.sysPwritev),
    .new("sendfile",            71,     posix.fs.sysSendfile),
    .new("pselect6",            72,     posix.fs.sysPselect6),
    .new("ppoll",               73,     posix.fs.sysPpoll),
    .new("readlinkat",          78,     posix.fs.sysReadLinkAt),
    .new("newfstatat",          79,     posix.fs.sysNewFstatAt),
    .new("fstat",               80,     posix.fs.sysFstat),
    .new("timerfd_create",      85,     posix.time.sysTimerfdCreate),
    .new("timerfd_settime",     86,     posix.time.sysTimerfdSetTime),
    .new("timerfd_gettime",     87,     posix.time.sysTimerfdGetTime),
    .new("utimensat",           88,     posix.fs.sysUtimensAt),
    .new("exit",                93,     posix.task.sysExit),
    .new("exit_group",          94,     posix.task.sysExitGroup),
    .new("set_tid_address",     96,     posix.task.sysSetTidAddress),
    .new("futex",               98,     posix.sync.sysFutex),
    .new("nanosleep",           101,    posix.time.sysNanoSleep),
    .new("setitimer",           103,    posix.time.sysSetItimer),
    .new("clock_settime",       112,    posix.time.sysClockSetTime),
    .new("clock_gettime",       113,    posix.time.sysClockGetTime),
    .new("clock_nanosleep",     115,    posix.time.sysClockNanoSleep),
    .new("syslog",              116,    posix.syslog.sysSyslog),
    .new("sched_setaffinity",   122,    posix.sched.sysSchedSetAffinity),
    .new("sched_getaffinity",   123,    posix.sched.sysSchedGetAffinity),
    .new("sched_yield",         124,    posix.sched.sysSchedYield),
    .new("kill",                129,    posix.signal.sysKill),
    .new("tkill",               130,    posix.signal.sysTKill),
    .new("tgkill",              131,    posix.signal.sysTgKill),
    .new("sigaltstack",         132,    posix.signal.sysSigAltStack),
    .new("rt_sigsuspend",       133,    posix.signal.sysRtSigSuspend),
    .new("rt_sigaction",        134,    posix.signal.sysRtSigAction),
    .new("rt_sigprocmask",      135,    posix.signal.sysRtSigProcMask),
    .new("rt_sigtimedwait",     137,    posix.signal.sysRtSigTimedWait),
    .new("rt_sigreturn",        139,    posix.signal.sysRtSigReturn),
    .new("setpriority",         140,    posix.task.sysSetPriority),
    .new("getpriority",         141,    posix.task.sysGetPriority),
    .new("reboot",              142,    posix.task.sysReboot),
    .new("setregid",            143,    posix.task.sysSetReGid),
    .new("setgid",              144,    posix.task.sysSetGid),
    .new("setreuid",            145,    posix.task.sysSetReUid),
    .new("setuid",              146,    posix.task.sysSetUid),
    .new("setresuid",           147,    posix.task.sysSetResUid),
    .new("getresuid",           148,    posix.task.sysGetResUid),
    .new("setresgid",           149,    posix.task.sysSetResGid),
    .new("getresgid",           150,    posix.task.sysGetResGid),
    .new("times",               153,    posix.task.sysTimes),
    .new("setpgid",             154,    posix.task.sysSetPgid),
    .new("getpgid",             155,    posix.task.sysGetPgid),
    .new("getsid",              156,    posix.task.sysGetsid),
    .new("setsid",              157,    posix.task.sysSetsid),
    .new("getgroups",           158,    posix.task.sysGetGroups),
    .new("setgroups",           159,    posix.task.sysSetGroups),
    .new("uname",               160,    posix.system.sysUname),
    .new("sethostname",         161,    posix.system.sysSetHostname),
    .new("getrusage",           165,    posix.task.sysGetRusage),
    .new("umask",               166,    posix.fs.sysUmask),
    .new("getcpu",              168,    posix.sched.sysGetCpu),
    .new("gettimeofday",        169,    posix.time.sysGetTimeOfDay),
    .new("getpid",              172,    posix.task.sysGetPid),
    .new("getppid",             173,    posix.task.sysGetPpid),
    .new("getuid",              174,    posix.task.sysGetUid),
    .new("geteuid",             175,    posix.task.sysGetEuid),
    .new("getgid",              176,    posix.task.sysGetGid),
    .new("getegid",             177,    posix.task.sysGetEgid),
    .new("gettid",              178,    posix.task.sysGetTid),
    .new("socket",              198,    posix.net.sysSocket),
    .new("socketpair",          199,    posix.net.sysSocketPair),
    .new("bind",                200,    posix.net.sysBind),
    .new("listen",              201,    posix.net.sysListen),
    .new("accept",              202,    posix.net.sysAccept),
    .new("connect",             203,    posix.net.sysConnect),
    .new("getsockname",         204,    posix.net.sysGetSockName),
    .new("getpeername",         205,    posix.net.sysGetPeerName),
    .new("sendto",              206,    posix.net.sysSendTo),
    .new("recvfrom",            207,    posix.net.sysRecvFrom),
    .new("setsockopt",          208,    posix.net.sysSetSockOpt),
    .new("getsockopt",          209,    posix.net.sysGetSockOpt),
    .new("shutdown",            210,    posix.net.sysShutdown),
    .new("sendmsg",             211,    posix.net.sysSendMsg),
    .new("recvmsg",             212,    posix.net.sysRecvMsg),
    .new("brk",                 214,    posix.mem.sysBrk),
    .new("munmap",              215,    posix.mem.sysMunmap),
    .new("mremap",              216,    posix.mem.sysMremap),
    .new("clone",               220,    posix.task.sysClone),
    .new("execve",              221,    posix.task.sysExecve),
    .new("mmap",                222,    posix.mem.sysMmap),
    .new("fadvise64",           223,    posix.fs.sysFadvise64),
    .new("mprotect",            226,    posix.mem.sysMprotect),
    .new("accept4",             242,    posix.net.sysAccept4),
    .new("wait4",               260,    posix.task.sysWait4),
    .new("prlimit64",           261,    posix.task.sysPrlimit64),
    .new("renameat2",           276,    posix.fs.sysRenameAt2),
    .new("getrandom",           278,    posix.system.sysGetRandom),
    .new("copy_file_range",     285,    posix.fs.sysCopyFileRange),
    .new("statx",               291,    posix.fs.sysStatx),

    // =============================================================
    // Debug system calls.

    .new("ping",        512,    sysPing),
    .new("perf_dump",   513,    sysPerfDump),
    .new("aperf",       514,    aperf.sysAperf),
},

// =============================================================
// x64
// =============================================================
.x86_64 => [_]Descriptor{
    // =============================================================
    // POSIX system calls.

    .new("read",                  0,    posix.fs.sysRead),
    .new("write",                 1,    posix.fs.sysWrite),
    .new("open",                  2,    posix.fs.sysOpen),
    .new("close",                 3,    posix.fs.sysClose),
    .new("stat",                  4,    posix.fs.sysStat),
    .new("fstat",                 5,    posix.fs.sysFstat),
    .new("lstat",                 6,    posix.fs.sysLstat),
    .new("poll",                  7,    posix.fs.sysPoll),
    .new("lseek",                 8,    posix.fs.sysLseek),
    .new("mmap",                  9,    posix.mem.sysMmap),
    .new("mprotect",             10,    posix.mem.sysMprotect),
    .new("munmap",               11,    posix.mem.sysMunmap),
    .new("brk",                  12,    posix.mem.sysBrk),
    .new("rt_sigaction",         13,    posix.signal.sysRtSigAction),
    .new("rt_sigprocmask",       14,    posix.signal.sysRtSigProcMask),
    .new("rt_sigreturn",         15,    posix.signal.sysRtSigReturn),
    .new("ioctl",                16,    posix.fs.sysIoctl),
    .new("pread64",              17,    posix.fs.sysPread64),
    .new("pwrite64",             18,    posix.fs.sysPwrite64),
    .new("readv",                19,    posix.fs.sysReadv),
    .new("writev",               20,    posix.fs.sysWritev),
    .new("access",               21,    posix.fs.sysAccess),
    .new("pipe",                 22,    posix.fs.sysPipe),
    .new("select",               23,    posix.fs.sysSelect),
    .new("sched_yield",          24,    posix.sched.sysSchedYield),
    .new("mremap",               25,    posix.mem.sysMremap),
    .new("dup",                  32,    posix.fs.sysDup),
    .new("dup2",                 33,    posix.fs.sysDup2),
    .new("nanosleep",            35,    posix.time.sysNanoSleep),
    .new("setitimer",            38,    posix.time.sysSetItimer),
    .new("getpid",               39,    posix.task.sysGetPid),
    .new("sendfile",             40,    posix.fs.sysSendfile),
    .new("socket",               41,    posix.net.sysSocket),
    .new("connect",              42,    posix.net.sysConnect),
    .new("accept",               43,    posix.net.sysAccept),
    .new("sendto",               44,    posix.net.sysSendTo),
    .new("recvfrom",             45,    posix.net.sysRecvFrom),
    .new("sendmsg",              46,    posix.net.sysSendMsg),
    .new("recvmsg",              47,    posix.net.sysRecvMsg),
    .new("shutdown",             48,    posix.net.sysShutdown),
    .new("bind",                 49,    posix.net.sysBind),
    .new("listen",               50,    posix.net.sysListen),
    .new("getsockname",          51,    posix.net.sysGetSockName),
    .new("getpeername",          52,    posix.net.sysGetPeerName),
    .new("socketpair",           53,    posix.net.sysSocketPair),
    .new("setsockopt",           54,    posix.net.sysSetSockOpt),
    .new("getsockopt",           55,    posix.net.sysGetSockOpt),
    .new("clone",                56,    posix.task.sysClone),
    .new("fork",                 57,    posix.task.sysFork),
    .new("vfork",                58,    posix.task.sysVfork),
    .new("execve",               59,    posix.task.sysExecve),
    .new("exit",                 60,    posix.task.sysExit),
    .new("wait4",                61,    posix.task.sysWait4),
    .new("kill",                 62,    posix.signal.sysKill),
    .new("uname",                63,    posix.system.sysUname),
    .new("fcntl",                72,    posix.fs.sysFcntl),
    .new("flock",                73,    posix.fs.sysFlock),
    .new("ftruncate",            77,    posix.fs.sysFtruncate),
    .new("fsync",                74,    posix.fs.sysFsync),
    .new("fdatasync",            75,    posix.fs.sysFdataSync),
    .new("getcwd",               79,    posix.fs.sysGetCwd),
    .new("chdir",                80,    posix.fs.sysChdir),
    .new("fchdir",               81,    posix.fs.sysFchdir),
    .new("rename",               82,    posix.fs.sysRename),
    .new("mkdir",                83,    posix.fs.sysMkdir),
    .new("rmdir",                84,    posix.fs.sysRmdir),
    .new("unlink",               87,    posix.fs.sysUnlink),
    .new("link",                 86,    posix.fs.sysLink),
    .new("symlink",              88,    posix.fs.sysSymlink),
    .new("readlink",             89,    posix.fs.sysReadLink),
    .new("chmod",                90,    posix.fs.sysChmod),
    .new("fchmod",               91,    posix.fs.sysFchmod),
    .new("chown",                92,    posix.fs.sysChown),
    .new("fchown",               93,    posix.fs.sysFchown),
    .new("lchown",               94,    posix.fs.sysLchown),
    .new("umask",                95,    posix.fs.sysUmask),
    .new("gettimeofday",         96,    posix.time.sysGetTimeOfDay),
    .new("getrusage",            98,    posix.task.sysGetRusage),
    .new("times",                100,   posix.task.sysTimes),
    .new("getuid",               102,   posix.task.sysGetUid),
    .new("syslog",               103,   posix.syslog.sysSyslog),
    .new("getgid",               104,   posix.task.sysGetGid),
    .new("setuid",               105,   posix.task.sysSetUid),
    .new("setgid",               106,   posix.task.sysSetGid),
    .new("geteuid",              107,   posix.task.sysGetEuid),
    .new("getegid",              108,   posix.task.sysGetEgid),
    .new("setpgid",              109,   posix.task.sysSetPgid),
    .new("getppid",              110,   posix.task.sysGetPpid),
    .new("setsid",               112,   posix.task.sysSetsid),
    .new("setreuid",             113,   posix.task.sysSetReUid),
    .new("setregid",             114,   posix.task.sysSetReGid),
    .new("getgroups",            115,   posix.task.sysGetGroups),
    .new("setgroups",            116,   posix.task.sysSetGroups),
    .new("setresuid",            117,   posix.task.sysSetResUid),
    .new("getresuid",            118,   posix.task.sysGetResUid),
    .new("setresgid",            119,   posix.task.sysSetResGid),
    .new("getresgid",            120,   posix.task.sysGetResGid),
    .new("getpgid",              121,   posix.task.sysGetPgid),
    .new("getsid",               124,   posix.task.sysGetsid),
    .new("rt_sigtimedwait",      128,   posix.signal.sysRtSigTimedWait),
    .new("rt_sigsuspend",        130,   posix.signal.sysRtSigSuspend),
    .new("sigaltstack",          131,   posix.signal.sysSigAltStack),
    .new("statfs",               137,   posix.fs.sysStatfs),
    .new("fstatfs",              138,   posix.fs.sysFstatfs),
    .new("getpriority",          140,   posix.task.sysGetPriority),
    .new("setpriority",          141,   posix.task.sysSetPriority),
    .new("arch_prctl",           158,   posix.task.sysArchPrctl),
    .new("sync",                 162,   posix.fs.sysSync),
    .new("mount",                165,   posix.fs.sysMount),
    .new("umount2",              166,   posix.fs.sysUmount2),
    .new("reboot",               169,   posix.task.sysReboot),
    .new("sethostname",          170,   posix.system.sysSetHostname),
    .new("gettid",               186,   posix.task.sysGetTid),
    .new("tkill",                200,   posix.signal.sysTKill),
    .new("futex",                202,   posix.sync.sysFutex),
    .new("sched_setaffinity",    203,   posix.sched.sysSchedSetAffinity),
    .new("sched_getaffinity",    204,   posix.sched.sysSchedGetAffinity),
    .new("set_tid_address",      218,   posix.task.sysSetTidAddress),
    .new("getdents64",           217,   posix.fs.sysGetDents64),
    .new("fadvise64",            221,   posix.fs.sysFadvise64),
    .new("clock_settime",        227,   posix.time.sysClockSetTime),
    .new("clock_gettime",        228,   posix.time.sysClockGetTime),
    .new("clock_nanosleep",      230,   posix.time.sysClockNanoSleep),
    .new("exit_group",           231,   posix.task.sysExitGroup),
    .new("tgkill",               234,   posix.signal.sysTgKill),
    .new("openat",               257,   posix.fs.sysOpenAt),
    .new("mkdirat",              258,   posix.fs.sysMkdirAt),
    .new("fchownat",             260,   posix.fs.sysFchownAt),
    .new("newfstatat",           262,   posix.fs.sysNewFstatAt),
    .new("unlinkat",             263,   posix.fs.sysUnlinkAt),
    .new("renameat",             264,   posix.fs.sysRenameAt),
    .new("linkat",               265,   posix.fs.sysLinkAt),
    .new("symlinkat",            266,   posix.fs.sysSymlinkAt),
    .new("readlinkat",           267,   posix.fs.sysReadLinkAt),
    .new("fchmodat",             268,   posix.fs.sysFchmodAt),
    .new("faccessat",            269,   posix.fs.sysFaccessAt),
    .new("pselect6",             270,   posix.fs.sysPselect6),
    .new("ppoll",                271,   posix.fs.sysPpoll),
    .new("utimensat",            280,   posix.fs.sysUtimensAt),
    .new("timerfd_create",       283,   posix.time.sysTimerfdCreate),
    .new("timerfd_settime",      286,   posix.time.sysTimerfdSetTime),
    .new("timerfd_gettime",      287,   posix.time.sysTimerfdGetTime),
    .new("accept4",              288,   posix.net.sysAccept4),
    .new("dup3",                 292,   posix.fs.sysDup3),
    .new("pipe2",                293,   posix.fs.sysPipe2),
    .new("preadv",               295,   posix.fs.sysPreadv),
    .new("pwritev",              296,   posix.fs.sysPwritev),
    .new("prlimit64",            302,   posix.task.sysPrlimit64),
    .new("syncfs",               306,   posix.fs.sysSyncFs),
    .new("getcpu",               309,   posix.sched.sysGetCpu),
    .new("renameat2",            316,   posix.fs.sysRenameAt2),
    .new("getrandom",            318,   posix.system.sysGetRandom),
    .new("copy_file_range",      326,   posix.fs.sysCopyFileRange),
    .new("statx",                332,   posix.fs.sysStatx),

    // =============================================================
    // Debug system calls.

    .new("ping",                 512,   sysPing),
    .new("perf_dump",            513,   sysPerfDump),
    .new("aperf",                514,   aperf.sysAperf),
},

else => [_]Descriptor{},
};

// zig fmt: on

/// The number of system calls.
const num_syscall = 1024;

/// System call handler function type.
const HandlerFn = *const fn (u64, u64, u64, u64, u64, u64) ReturnType;

/// Return type of system calls.
pub const ReturnType = union(enum) {
    /// Success value.
    _s: i64,
    /// Error value.
    _e: ErrorEnum,
    /// Arch-specific syscall handler should use the value in the saved context as return value.
    _nop: void,

    pub fn success(value: i64) ReturnType {
        return .{ ._s = value };
    }

    pub fn err(e: ErrorEnum) ReturnType {
        return .{ ._e = e };
    }

    pub fn nop() ReturnType {
        return .{ ._nop = {} };
    }

    pub fn int(self: ReturnType) ?i64 {
        return switch (self) {
            ._s => |v| v,
            ._e => |e| @backingInt(e),
            ._nop => null,
        };
    }

    pub fn isSuccess(self: ReturnType) bool {
        return switch (self) {
            ._s => true,
            ._e => false,
            ._nop => false,
        };
    }
};

/// Initialize syscall subsystem.
pub fn init() void {
    arch.setSystemCallHandler(invoke);
    arch.setEreturnHook(urd.task.signal.deliver);
    arch.initSyscall();
}

/// Call a system call handler corresponding to the given syscall number.
fn invoke(nr: u64, arg1: u64, arg2: u64, arg3: u64, arg4: u64, arg5: u64, arg6: u64) ?i64 {
    if (nr >= num_syscall) {
        return @backingInt(ErrorEnum.nosys);
    }

    trace("call: {d} ({s})", .{ nr, std.enums.tagName(SyscallEnum, @fromBackingInt(@intCast(nr))) orelse "unknown" });

    sperf.record(.init(.syscall_enter, .{ .nr = nr }));
    defer sperf.record(.init(.syscall_exit, .{ .nr = nr }));

    urd.sched.enterKernel();
    defer urd.sched.leaveKernel();

    const ret = if (syscall_table[nr]) |handler| handler.f(
        arg1,
        arg2,
        arg3,
        arg4,
        arg5,
        arg6,
    ) else {
        log.warn("Unhandled syscall: {d}", .{nr});
        return @backingInt(ErrorEnum.nosys);
    };

    const value = ret.int();
    if (value == @backingInt(ErrorEnum.restartsys)) {
        urd.task.signal.setRestart(nr, arg1);
    }

    return value;
}

/// syscall: ping
fn sysPing() ReturnType {
    log.debug("pong", .{});

    return .success(0);
}

/// syscall: perf_dump
///
/// Dumps the recorded performance trace events to a file on the root filesystem.
fn sysPerfDump() ReturnType {
    urd.sperf.dump() catch |err| {
        log.warn("perf_dump: failed to dump trace events: {}", .{err});
        return .err(.inval);
    };

    return .success(0);
}

// =============================================================
// Constants
// =============================================================

/// Table of system calls.
///
/// This table is referenced at runtime to dispatch a system call handler.
/// A key corresponds to a syscall number.
const syscall_table: [num_syscall]?SyscallHandler = blk: {
    @setEvalBranchQuota(num_syscall * 2);

    var table: [num_syscall]?SyscallHandler = undefined;

    // Init all handlers as unhandled.
    for (0..num_syscall) |i| {
        table[i] = null;
    }

    // Iterate over syscall enum and assign a corresponding handler.
    for (entries) |entry| {
        const nr = entry.nr;
        table[nr] = entry.handler;
    }

    break :blk table;
};

/// System call enum.
///
/// This enum is constructed at compile time referring to the syscall entries.
const SyscallEnum = blk: {
    @setEvalBranchQuota(num_syscall * 4);

    var names: [entries.len][]const u8 = undefined;
    var values: [entries.len]u64 = undefined;

    for (entries, 0..) |entry, i| {
        names[i] = entry.name;
        values[i] = entry.nr;
    }

    break :blk @Enum(
        u64,
        .nonexhaustive,
        &names,
        &values,
    );
};

// =============================================================
// Internals
// =============================================================

/// System call descriptor.
const Descriptor = struct {
    /// Syscall name.
    name: [:0]const u8,
    /// System call number.
    nr: u64,
    /// System call handler.
    handler: SyscallHandler,

    /// Create a new system call descriptor.
    fn new(comptime name: [:0]const u8, comptime nr: u64, comptime handler: anytype) Descriptor {
        return Descriptor{
            .name = name,
            .nr = nr,
            .handler = .new(handler),
        };
    }
};

/// System call handler union.
const SyscallHandler = struct {
    f: HandlerFn,

    /// Create a syscall handler.
    fn new(comptime handler: anytype) SyscallHandler {
        return SyscallHandler{ .f = sys(handler) };
    }

    /// Generate a wrapper function for the syscall handler.
    ///
    /// This function converts an syscall handler function to the fixed signature `NormalHandler`.
    fn sys(comptime handler: anytype) HandlerFn {
        const func = @typeInfo(@TypeOf(handler)).@"fn";

        const S = struct {
            inline fn ArgType(comptime i: usize) type {
                return func.param_types[i] orelse @compileError("sys(): Invalid parameter type");
            }

            fn f0(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) ReturnType {
                return handler();
            }
            fn f1(arg1: u64, _: u64, _: u64, _: u64, _: u64, _: u64) ReturnType {
                return handler(convert(ArgType(0), arg1) catch |e| return .err(emap(e)));
            }
            fn f2(arg1: u64, arg2: u64, _: u64, _: u64, _: u64, _: u64) ReturnType {
                return handler(
                    convert(ArgType(0), arg1) catch |e| return .err(emap(e)),
                    convert(ArgType(1), arg2) catch |e| return .err(emap(e)),
                );
            }
            fn f3(arg1: u64, arg2: u64, arg3: u64, _: u64, _: u64, _: u64) ReturnType {
                return handler(
                    convert(ArgType(0), arg1) catch |e| return .err(emap(e)),
                    convert(ArgType(1), arg2) catch |e| return .err(emap(e)),
                    convert(ArgType(2), arg3) catch |e| return .err(emap(e)),
                );
            }
            fn f4(arg1: u64, arg2: u64, arg3: u64, arg4: u64, _: u64, _: u64) ReturnType {
                return handler(
                    convert(ArgType(0), arg1) catch |e| return .err(emap(e)),
                    convert(ArgType(1), arg2) catch |e| return .err(emap(e)),
                    convert(ArgType(2), arg3) catch |e| return .err(emap(e)),
                    convert(ArgType(3), arg4) catch |e| return .err(emap(e)),
                );
            }
            fn f5(arg1: u64, arg2: u64, arg3: u64, arg4: u64, arg5: u64, _: u64) ReturnType {
                return handler(
                    convert(ArgType(0), arg1) catch |e| return .err(emap(e)),
                    convert(ArgType(1), arg2) catch |e| return .err(emap(e)),
                    convert(ArgType(2), arg3) catch |e| return .err(emap(e)),
                    convert(ArgType(3), arg4) catch |e| return .err(emap(e)),
                    convert(ArgType(4), arg5) catch |e| return .err(emap(e)),
                );
            }
            fn f6(arg1: u64, arg2: u64, arg3: u64, arg4: u64, arg5: u64, arg6: u64) ReturnType {
                return handler(
                    convert(ArgType(0), arg1) catch |e| return .err(emap(e)),
                    convert(ArgType(1), arg2) catch |e| return .err(emap(e)),
                    convert(ArgType(2), arg3) catch |e| return .err(emap(e)),
                    convert(ArgType(3), arg4) catch |e| return .err(emap(e)),
                    convert(ArgType(4), arg5) catch |e| return .err(emap(e)),
                    convert(ArgType(5), arg6) catch |e| return .err(emap(e)),
                );
            }
        };

        return switch (func.param_types.len) {
            0 => return S.f0,
            1 => return S.f1,
            2 => return S.f2,
            3 => return S.f3,
            4 => return S.f4,
            5 => return S.f5,
            6 => return S.f6,
            else => @compileError("Wrapper: Invalid number of parameters"),
        };
    }

    const ConvertError = error{
        /// Pointer argument is outside the user's address space.
        Fault,
    };

    /// Maps a `ConvertError` to an `ErrorEnum`.
    fn emap(err: ConvertError) ErrorEnum {
        return switch (err) {
            error.Fault => .fault,
        };
    }

    /// Convert a syscall argument to the expected type.
    fn convert(comptime T: type, arg: u64) ConvertError!T {
        return switch (@typeInfo(T)) {
            .pointer => if (arg == 0) error.Fault else @ptrFromInt(arg),
            .int => switch (@bitSizeOf(T)) {
                8 => @bitCast(@as(u8, @truncate(arg))),
                16 => @bitCast(@as(u16, @truncate(arg))),
                32 => @bitCast(@as(u32, @truncate(arg))),
                64 => @bitCast(@as(u64, @truncate(arg))),
                else => @compileError("convert(): Invalid integer size"),
            },
            .@"enum" => |t| switch (@bitSizeOf(t.tag_type)) {
                8 => @fromBackingInt(@intCast(@as(t.tag_type, @bitCast(@as(u8, @truncate(arg)))))),
                16 => @fromBackingInt(@intCast(@as(t.tag_type, @bitCast(@as(u16, @truncate(arg)))))),
                32 => @fromBackingInt(@intCast(@as(t.tag_type, @bitCast(@as(u32, @truncate(arg)))))),
                64 => @fromBackingInt(@intCast(@as(t.tag_type, @bitCast(@as(u64, @truncate(arg)))))),
                else => @compileError("convert(): Invalid enum size"),
            },
            .@"struct" => switch (@bitSizeOf(T)) {
                8 => @bitCast(@as(u8, @truncate(arg))),
                16 => @bitCast(@as(u16, @truncate(arg))),
                32 => @bitCast(@as(u32, @truncate(arg))),
                64 => @bitCast(@as(u64, @truncate(arg))),
                else => @compileError("convert(): Invalid struct size"),
            },
            .optional => |opt| switch (@typeInfo(opt.child)) {
                .pointer => if (arg == 0) null else @ptrFromInt(arg),
                else => @compileError(std.fmt.comptimePrint("convert(): Invalid optional type: {s}", .{@typeName(T)})),
            },
            else => @compileError(std.fmt.comptimePrint("convert(): Invalid type: {s}", .{@typeName(T)})),
        };
    }
};

// =============================================================
// Imports
// =============================================================

const builtin = @import("builtin");
const std = @import("std");
const log = std.log.scoped(.syscall);
const arch = @import("arch").impl;
const urd = @import("urthr");
const aperf = urd.aperf;
const sperf = urd.sperf;
const trace = urd.trace.scoped(.syscall, .syscall);
const posix = urd.posix;
const ErrorEnum = posix.ErrorEnum;
