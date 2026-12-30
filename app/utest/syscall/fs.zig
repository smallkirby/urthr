comptime {
    _ = @import("fs/access.zig");
    _ = @import("fs/chmod.zig");
    _ = @import("fs/chown.zig");
    _ = @import("fs/close.zig");
    _ = @import("fs/cwd.zig");
    _ = @import("fs/dup.zig");
    _ = @import("fs/fcntl.zig");
    _ = @import("fs/flock.zig");
    _ = @import("fs/ioctl.zig");
    _ = @import("fs/link.zig");
    _ = @import("fs/lseek.zig");
    _ = @import("fs/mkdir.zig");
    _ = @import("fs/mode.zig");
    _ = @import("fs/mount.zig");
    _ = @import("fs/open.zig");
    _ = @import("fs/permission.zig");
    _ = @import("fs/pipe.zig");
    _ = @import("fs/pty.zig");
    _ = @import("fs/ppoll.zig");
    _ = @import("fs/preadv.zig");
    _ = @import("fs/pwritev.zig");
    _ = @import("fs/read.zig");
    _ = @import("fs/readv.zig");
    _ = @import("fs/rename.zig");
    _ = @import("fs/rmdir.zig");
    _ = @import("fs/select.zig");
    _ = @import("fs/sendfile.zig");
    _ = @import("fs/stat.zig");
    _ = @import("fs/statfs.zig");
    _ = @import("fs/symlink.zig");
    _ = @import("fs/sync.zig");
    _ = @import("fs/tmpfs.zig");
    _ = @import("fs/truncate.zig");
    _ = @import("fs/umask.zig");
    _ = @import("fs/unlink.zig");
    _ = @import("fs/utimensat.zig");
    _ = @import("fs/write.zig");
    _ = @import("fs/writev.zig");
}

pub const Test = struct {
    const Self = @This();

    /// Base directory name.
    pub const base_dir = "/";
    /// Name of the test file.
    pub const file_name = "test.txt";

    pub fn init() Self {
        return .{};
    }

    pub fn createFile(_: *const Self) !std.Io.File {
        const ini = utest.getInit();

        const dir = try std.Io.Dir.openDirAbsolute(
            ini.io,
            base_dir,
            .{},
        );
        defer dir.close(ini.io);

        return try dir.createFile(ini.io, file_name, .{});
    }

    pub fn deleteFile(_: *const Self) void {
        const ini = utest.getInit();

        const dir = std.Io.Dir.openDirAbsolute(
            ini.io,
            base_dir,
            .{},
        ) catch |err| {
            std.log.err("Failed to open base directory: {t}", .{err});
            std.process.exit(1);
        };
        defer dir.close(ini.io);

        dir.deleteFile(ini.io, file_name) catch |err| {
            std.log.err("Failed to delete test file: {t}", .{err});
            std.process.exit(1);
        };
    }
};

/// Get the status of the file.
pub fn statx(path: [*:0]const u8, flags: u32) !linux.Statx {
    var stx: linux.Statx align(8) = undefined;
    try utest.expectSuccess(linux.statx(
        linux.AT.FDCWD,
        path,
        flags,
        linux.STATX.BASIC_STATS,
        &stx,
    ));
    return stx;
}

/// Get the status of an open file descriptor via `AT_EMPTY_PATH`.
pub fn statxfd(fd: i32) !linux.Statx {
    var stx: linux.Statx align(8) = undefined;
    try utest.expectSuccess(linux.statx(
        fd,
        "",
        linux.AT.EMPTY_PATH,
        linux.STATX.BASIC_STATS,
        &stx,
    ));
    return stx;
}

/// Open the file with mode 0o644 and return its file descriptor.
pub fn openfd(path: [*:0]const u8, flags: linux.O) !i32 {
    const ret = linux.open(path, flags, 0o644);
    try utest.expectSuccess(ret);
    return @intCast(ret);
}

/// Create a readable and writable file and return its file descriptor.
pub fn createfd(path: [*:0]const u8) !i32 {
    return openfd(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .TRUNC = true,
    });
}

/// Reset the modification time of the directory and return its status.
///
/// Waits a while so that a later status change gets a different time.
pub fn resetDirTimes(path: [*:0]const u8) !linux.Statx {
    const epoch: [2]linux.timespec = @splat(.{ .sec = 0, .nsec = 0 });
    try utest.expectSuccess(linux.utimensat(linux.AT.FDCWD, path, &epoch, 0));
    const stx = try statx(path, 0);
    utest.sleepMs(10);
    return stx;
}

/// Expect that the modification and status change times of the directory are updated since `before`.
pub fn expectDirTimesUpdated(path: [*:0]const u8, before: linux.Statx) !void {
    const after = try statx(path, 0);
    try testing.expect(after.mtime.sec != before.mtime.sec);
    try testing.expect(!std.meta.eql(after.ctime, before.ctime));
}

/// Helper to mount a fresh tmpfs for a test.
pub const Tmpfs = struct {
    /// Mount point for the tmpfs.
    pub const mnt = "/mytmpfs";

    /// Mount a fresh tmpfs.
    pub fn setup() !void {
        try utest.expectSuccess(linux.mkdir(mnt, 0o755));
        errdefer _ = linux.rmdir(mnt);
        try utest.expectSuccess(linux.mount("tmpfs", mnt, "tmpfs", 0, 0));
    }

    /// Unmount the tmpfs and remove the mount point.
    pub fn deinit() void {
        _ = linux.umount2(mnt, 0);
        _ = linux.rmdir(mnt);
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
