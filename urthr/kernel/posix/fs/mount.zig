// =============================================================
// mount
// =============================================================

/// syscall: mount
pub fn sysMount(source: ?[*:0]const u8, target: [*:0]const u8, fstype: ?[*:0]const u8, flags: MountFlags, data: ?[*:0]const u8) ReturnType {
    const allocator = urd.mem.bin;

    // Copy target string from user memory.
    var upath: helper.UserPath = .{};
    const path = upath.copyFrom(target) orelse {
        return .err(.fault);
    };

    // For remount, only the read-only flag is updated.
    if (flags.remount) {
        const resolved = fs.resolve(path, allocator, true) catch |err| {
            return maperror(err);
        };
        defer resolved.put();

        const mnt = resolved.mount orelse {
            return .err(.inval);
        };
        mnt.readonly = flags.rdonly;

        return .success(0);
    }

    // Copy the mount options from user memory.
    var dupath: helper.UserPath = .{};
    const options = dupath.tryCopyFrom(data, "") orelse {
        return .err(.fault);
    };

    // Copy source string from user memory.
    var supath: helper.UserPath = .{};
    const src: ?[]const u8 = if (source) |s| supath.copyFrom(s) orelse {
        return .err(.fault);
    } else null;

    // Create a new filesystem instance based on the specified filesystem type.
    const fst = getFsType(fstype) catch |err| return switch (err) {
        error.Fault => .err(.fault),
        error.Invalid => .err(.inval),
    };
    const newfs = switch (fst) {
        .proc => blk: {
            const proc = fs.ProcFs.init(allocator) catch {
                return .err(.nomem);
            };
            break :blk proc.filesystem();
        },
        .tmpfs => blk: {
            const opt = parseTmpfsOptions(options) catch {
                return .err(.inval);
            };
            const tmpfs = fs.TmpFs.init(allocator, opt) catch {
                return .err(.nomem);
            };
            break :blk tmpfs.filesystem();
        },
        .devpts => blk: {
            const devpts = fs.DevPts.init(allocator) catch {
                return .err(.nomem);
            };
            break :blk devpts.filesystem();
        },
        .unknown => {
            return .err(.nodev);
        },
    };

    // Mount the new filesystem at the specified target path.
    const resolved = fs.resolve(path, allocator, true) catch |err| return maperror(err);
    defer resolved.put();

    fs.mount(resolved, newfs, src, allocator) catch |err| return maperror(err);
    if (flags.rdonly) {
        // The new mount is on top of the mount point.
        if (resolved.dentry.mount) |mnt| mnt.readonly = true;
    }

    return .success(0);
}

/// Filesystem types supported by mount syscall.
const FsType = enum {
    /// procfs.
    proc,
    /// tmpfs.
    tmpfs,
    /// devpts.
    devpts,

    /// Unknown FS.
    unknown,
};

/// Get the filesystem type from the user buffer.
fn getFsType(fstype: ?[*:0]const u8) error{ Fault, Invalid }!FsType {
    var upath: helper.UserPath = .{};

    const ptr = fstype orelse {
        return error.Invalid;
    };
    const string = upath.copyFrom(ptr) orelse {
        return error.Fault;
    };

    if (std.mem.eql(u8, string, "proc")) {
        return .proc;
    } else if (std.mem.eql(u8, string, "tmpfs")) {
        return .tmpfs;
    } else if (std.mem.eql(u8, string, "devpts")) {
        return .devpts;
    } else {
        return .unknown;
    }
}

// =============================================================
// Parsers
// =============================================================

/// Parse options for tmpfs.
///
/// Returns error if the string contains an unknown or malformed option.
fn parseTmpfsOptions(data: []const u8) !fs.TmpFs.Options {
    var ret = fs.TmpFs.Options{};

    var it = std.mem.tokenizeScalar(u8, data, ',');
    while (it.next()) |opt| {
        const eqpos = std.mem.indexOfScalar(u8, opt, '=') orelse {
            return error.Invalid;
        };
        const key = opt[0..eqpos];
        const val = opt[eqpos + 1 ..];

        if (std.mem.eql(u8, key, "size")) {
            ret.max_bytes = try parseSize(val);
        } else if (std.mem.eql(u8, key, "mode")) {
            const bits = try std.fmt.parseInt(u16, val, 8);
            ret.mode = try parseMode(bits);
        } else if (std.mem.eql(u8, key, "uid")) {
            ret.uid = try std.fmt.parseInt(u32, val, 10);
        } else if (std.mem.eql(u8, key, "gid")) {
            ret.gid = try std.fmt.parseInt(u32, val, 10);
        } else {
            return error.Invalid;
        }
    }

    return ret;
}

// =============================================================
// Generic parsers

/// Parse a size string into bytes rounded up to the page size.
fn parseSize(s: []const u8) !usize {
    if (s.len == 0) {
        return error.Invalid;
    }

    // Parse the last character.
    const last = std.ascii.toLower(s[s.len - 1]);
    const mult: u64, const digits = switch (last) {
        'k' => .{ units.kib, s[0 .. s.len - 1] },
        'm' => .{ units.mib, s[0 .. s.len - 1] },
        'g' => .{ units.gib, s[0 .. s.len - 1] },
        '%' => .{ 0, s[0 .. s.len - 1] },
        else => .{ 1, s },
    };
    const num = try std.fmt.parseInt(u64, digits, 10);

    // Parse digits part.
    const bytes = if (last == '%') blk: {
        if (num > 100) return error.Invalid;
        break :blk urd.mem.getStats().total_bytes / 100 * num;
    } else blk: {
        break :blk try std.math.mul(u64, num, mult);
    };

    // 0 means no limit.
    if (bytes == 0) {
        return std.math.maxInt(usize);
    }
    // Size is rounded up to page size.
    const rounded = try std.math.add(u64, bytes, urd.mem.page_size - 1);
    return std.math.cast(usize, rounded & ~@as(u64, urd.mem.page_size - 1)) orelse error.Invalid;
}

/// Convert the permission bits to the file mode.
fn parseMode(bits: u16) !fs.FileMode {
    if (bits > 0o7777) {
        return error.Invalid;
    }

    return .{
        .user = fsperm(bits >> 6),
        .group = fsperm(bits >> 3),
        .other = fsperm(bits >> 0),
        .flags = .{
            .suid = bits & 0o4000 != 0,
            .sgid = bits & 0o2000 != 0,
            .sticky = bits & 0o1000 != 0,
        },
    };
}

/// Convert permission bits to FS permission representation.
fn fsperm(bits: u16) fs.Permission {
    return .{
        .read = bits & 0o4 != 0,
        .write = bits & 0o2 != 0,
        .exec = bits & 0o1 != 0,
    };
}

// =============================================================
// umount
// =============================================================

/// syscall: umount2
pub fn sysUmount2(target: [*:0]const u8, flags: UmountFlags) ReturnType {
    const allocator = urd.mem.bin;
    var tbuf: helper.UserPath = .{};
    const s_target = tbuf.copyFrom(target) orelse return .err(.fault);

    if (flags.detach or flags.expire) {
        return .err(.inval);
    }

    const path = fs.resolve(s_target, allocator, !flags.nofollow) catch |err| return maperror(err);
    defer path.put();

    fs.umount(path, allocator) catch |err| return maperror(err);

    return .success(0);
}

// =============================================================
// POSIX compliant types
// =============================================================

const MountFlags = packed struct(u64) {
    /// Mount filesystem read-only.
    rdonly: bool = false,
    /// Do not honor set-user-ID and set-group-ID bits or file capabilities when executing programs from this filesystem.
    nosuid: bool = false,
    /// Do not allow access to devices on this filesystem.
    nodev: bool = false,
    /// Do not allow programs to be executed from this filesystem.
    noexec: bool = false,
    /// Writes are synced immediately.
    synchronous: bool = false,
    /// Remount an existing mount.
    remount: bool = false,
    /// Reserved.
    _6: u2 = 0,
    /// Do not update access times.
    noatime: bool = false,
    /// Do not update directory access times.
    nodiratime: bool = false,
    /// Bind mount.
    bind: bool = false,
    /// Move a subtree.
    move: bool = false,
    /// Reserved.
    _13: u52 = 0,
};

/// Flags for umount2.
const UmountFlags = packed struct(u64) {
    /// Ask the filesystem to abort pending requests before attempting the unmount.
    force: bool = false,
    /// Lazy unmount.
    detach: bool = false,
    /// Mark the mount as expired.
    expire: bool = false,
    /// Do not follow symbolic links.
    nofollow: bool = false,
    /// Reserved.
    _4: u60 = 0,
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const units = common.units;
const urd = @import("urthr");
const fs = urd.fs;
const ReturnType = urd.syscall.ReturnType;

const helper = @import("helper.zig");
const maperror = helper.maperror;
