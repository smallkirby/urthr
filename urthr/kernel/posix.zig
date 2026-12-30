pub const fs = @import("posix/fs.zig");
pub const mem = @import("posix/mem.zig");
pub const net = @import("posix/net.zig");
pub const sched = @import("posix/sched.zig");
pub const signal = @import("posix/signal.zig");
pub const sync = @import("posix/sync.zig");
pub const syslog = @import("posix/syslog.zig");
pub const system = @import("posix/system.zig");
pub const task = @import("posix/task.zig");
pub const time = @import("posix/time.zig");

/// POSIX-compliant timespec structure.
pub const Timespec = extern struct {
    /// Seconds.
    sec: i64,
    /// Nanoseconds.
    nsec: i64,

    /// Convert to nanoseconds.
    ///
    /// Returns null if the value is invalid.
    pub fn toNs(self: Timespec) ?u64 {
        if (self.sec < 0 or self.nsec < 0 or self.nsec >= std.time.ns_per_s) {
            return null;
        }
        const mul = std.math.mul(u64, @intCast(self.sec), std.time.ns_per_s) catch {
            return null;
        };
        return std.math.add(u64, mul, @intCast(self.nsec)) catch null;
    }

    /// Convert nanoseconds to a Timespec.
    pub fn fromNs(ns: u64) Timespec {
        return .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .nsec = @intCast(ns % std.time.ns_per_s),
        };
    }
};

/// POSIX-compliant timeval structure.
pub const Timeval = extern struct {
    /// Seconds.
    sec: i64,
    /// Microseconds.
    usec: i64,

    /// Convert to nanoseconds.
    ///
    /// Returns null if the value is invalid.
    pub fn toNs(self: Timeval) ?u64 {
        if (self.usec < 0 or self.usec >= std.time.us_per_s) {
            return null;
        }
        const ts = Timespec{
            .sec = self.sec,
            .nsec = self.usec * std.time.ns_per_us,
        };
        return ts.toNs();
    }

    pub fn fromNs(ns: u64) Timeval {
        return .{
            .sec = @intCast(ns / std.time.ns_per_s),
            .usec = @intCast((ns % std.time.ns_per_s) / std.time.ns_per_us),
        };
    }
};

pub const ErrorEnum = enum(i64) {
    /// Operation not permitted.
    perm = -1,
    /// No such file or directory.
    noent = -2,
    /// No such process.
    srch = -3,
    /// Interrupted.
    intr = -4,
    /// I/O error.
    io = -5,
    /// No such device or address.
    nxio = -6,
    /// Too large.
    toobig = -7,
    /// Exec format error.
    noexec = -8,
    /// Bad file descriptor.
    badf = -9,
    /// No child processes.
    child = -10,
    /// Resource temporarily unavailable.
    again = -11,
    /// Cannot allocate memory.
    nomem = -12,
    /// Permission denied.
    nacces = -13,
    /// Bad address.
    fault = -14,
    /// Device or resource busy.
    busy = -16,
    /// File exists.
    exist = -17,
    /// Cross-device.
    xdev = -18,
    /// No such device.
    nodev = -19,
    /// Not a directory.
    notdir = -20,
    /// Is a directory.
    isdir = -21,
    /// Invalid argument.
    inval = -22,
    /// Too many open files.
    mfile = -24,
    /// Not a TTY.
    notty = -25,
    /// No space left on device.
    nospace = -28,
    /// Is socket or pipe.
    spipe = -29,
    /// Read-only filesystem.
    rofs = -30,
    /// Too many links.
    mlink = -31,
    /// Broken pipe.
    pipe = -32,
    /// Result too large.
    range = -34,
    /// Function not implemented.
    nosys = -38,
    /// Directory not empty.
    notempty = -39,
    /// Too many symbolic links encountered.
    loop = -40,
    /// Socket operation on non-socket.
    notsock = -88,
    /// Message too long.
    msgsize = -90,
    /// Protocol not available.
    noprotoopt = -92,
    /// Protocol not supported.
    protonosupport = -93,
    /// Socket type not supported.
    socktnosupport = -94,
    /// Operation not supported.
    opnotsupp = -95,
    /// Address family not supported.
    eafnosupport = -97,
    /// Address already in use.
    addrinuse = -98,
    /// Address not available.
    addrnotavail = -99,
    /// Network is down.
    netdown = -100,
    /// Network unreachable.
    netunreach = -101,
    /// No buffer space available.
    nobufs = -105,
    /// Socket is already connected.
    isconn = -106,
    /// Socket is not connected.
    notconn = -107,
    /// Operation timed out.
    timedout = -110,
    /// Connection refused.
    econnrefused = -111,

    /// Interrupted and the system call can be restarted.
    ///
    /// This errno is not exposed to userland.
    restartsys = -512,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
