//! Mount information.
//!
//! This struct represents a mounted filesystem and its associated information.

const Self = @This();
const Mount = Self;
const Error = fs.Error;

/// Filesystem this mount belongs to.
filesystem: FileSystem,
/// Root dentry of the mounted tree.
root: *Dentry,
/// Parent mount.
///
/// null if this mount is the root mount.
parent: ?*Mount,
/// Dentry of a directory to which this mount is attached.
mntpoint: *Dentry,
/// Whether this mount is read-only.
readonly: bool = false,
/// Source of the mount. Owned by this mount.
///
/// null if not specified.
source: ?[]const u8,

/// List of mounts in the system.
pub const Table = struct {
    /// Maximum number of mounts in the system.
    const max_mounts = 32;

    /// Protects the attachment of mounts to mount point dentries.
    lock: SharedLock = .{},
    /// All the mounts in the system.
    all: [max_mounts]?*Mount = @splat(null),

    /// Mount a filesystem to the specified path.
    ///
    /// `source` is duplicated if not null.
    pub fn attach(self: *Table, path: Path, filesystem: FileSystem, source: ?[]const u8, allocator: Allocator) Error!void {
        self.lock.lock(.exclusive, .uninterruptible);
        defer self.lock.unlock(.exclusive);

        if (path.dentry.getInode().ftype != .directory) {
            return Error.NotDirectory;
        }
        if (path.dentry.mount != null) {
            return Error.AlreadyMounted;
        }

        const slot = for (&self.all) |*s| {
            if (s.* == null) break s;
        } else return Error.NoSpace;

        // Create a new dentry for the root of the mounted filesystem.
        // The dentry takes over the inode reference only on success.
        filesystem.root.ref();
        const root = Dentry.create("", filesystem.root, null, allocator) catch |err| {
            filesystem.root.unref();
            return err;
        };
        errdefer root.unref();

        // Attach the new mount to the mount point.
        const mnt = try allocator.create(Mount);
        errdefer allocator.destroy(mnt);
        const source_copy = if (source) |s| try allocator.dupe(u8, s) else null;
        errdefer if (source_copy) |s| allocator.free(s);
        mnt.* = .{
            .filesystem = filesystem,
            .root = root,
            .parent = path.mount,
            .mntpoint = path.dentry,
            .source = source_copy,
        };
        path.dentry.ref(); // + for the mount point
        path.dentry.mount = mnt;
        slot.* = mnt;
    }

    /// Detach the mount from its mount point.
    ///
    /// The caller must hold a reference to the root of the mount.
    pub fn detach(self: *Table, mnt: *Mount, allocator: Allocator) Error!void {
        self.lock.lock(.exclusive, .uninterruptible);
        defer self.lock.unlock(.exclusive);

        // The mount itself and the caller must be the only references.
        if (mnt.root.refcnt.load(.acquire) != 2) {
            return Error.Busy;
        }

        try mnt.filesystem.sync();

        for (&self.all) |*s| {
            if (s.* == mnt) s.* = null;
        }
        mnt.mntpoint.mount = null;
        mnt.mntpoint.unref();
        mnt.root.unref();
        if (mnt.source) |s| allocator.free(s);
        allocator.destroy(mnt);
    }

    /// Sync all the mounted filesystems.
    pub fn syncAll(self: *Table) Error!void {
        self.lock.lock(.shared, .uninterruptible);
        defer self.lock.unlock(.shared);

        var result: Error!void = {};
        for (self.all) |m| {
            const mnt = m orelse continue;
            mnt.filesystem.sync() catch |err| {
                if (result) |_| result = err else |_| {}
            };
        }
        return result;
    }

    /// Step into the mount attached to the path if any.
    ///
    /// Decrements the reference to `path` and returns a new path with reference.
    /// nop if the path is not a mount point.
    pub fn followDown(self: *Table, path: Path) Path {
        self.lock.lock(.shared, .uninterruptible);
        const mnt = path.dentry.mount orelse {
            self.lock.unlock(.shared);
            return path;
        };
        const root = Path{
            .dentry = mnt.root,
            .mount = mnt,
        };
        const ret = root.get();
        self.lock.unlock(.shared);

        path.put();
        return ret;
    }

    /// Call `f(ctx, mnt)` for each mount in the system while holding the table lock.
    ///
    /// Stops at the first error returned by `f`.
    pub fn forEach(self: *Table, ctx: anytype, comptime f: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
        self.lock.lock(.shared, .uninterruptible);
        defer self.lock.unlock(.shared);

        for (self.all) |nm| {
            if (nm) |m| {
                const mnt: *const Mount = @constCast(m);
                try f(ctx, mnt);
            }
        }
    }
};

// =============================================================
// Helpers

/// Create a dummy mount for an anonymous filesystem.
///
/// `ptr` is a pointer to the filesystem implementation.
/// `vtable` is the vtable for the filesystem interface.
///
/// The mount is not attached to the VFS tree nor registered to the mount table.
/// The root of the filesystem is a placeholder that cannot be opened nor looked up.
pub fn createAnon(ptr: *anyopaque, vtable: *const FileSystem.Vtable, allocator: Allocator) Error!*Self {
    const root_inode = try allocator.create(Inode);
    errdefer allocator.destroy(root_inode);
    root_inode.* = .{
        .number = 0,
        .size = 0,
        .ftype = .directory,
        .iops = anon_root_iops,
        .fops = anon_root_fops,
    };

    const filesystem = FileSystem{
        .ptr = ptr,
        .vtable = vtable,
        .root = root_inode,
        .anonymous = true,
    };

    // The dentry takes over the inode reference only on success.
    const root = try Dentry.create("", root_inode, null, allocator);
    errdefer root.unref();

    const mnt = try allocator.create(Mount);
    mnt.* = .{
        .filesystem = filesystem,
        .root = root,
        .parent = null,
        .mntpoint = root,
        .source = null,
    };
    return mnt;
}

const anon_root_iops = Inode.Ops{
    .lookup = &iAnonLookup,
    .deinit = &iAnonDeinit,
};

const anon_root_fops = File.Ops{
    .open = &fAnonOpen,
    .iterate = &fAnonIterate,
    .read = &fAnonRead,
    .close = &fAnonClose,
    .poll = &fAnonPoll,
};

fn iAnonLookup(_: *Inode, _: []const u8) Error!?*Inode {
    return null;
}

fn iAnonDeinit(_: *Inode) void {
    unreachable;
}

fn fAnonOpen(_: *Inode, _: Allocator) Error!*anyopaque {
    unreachable;
}

fn fAnonIterate(_: *File.Iterator, _: Allocator) Error!?File.IterResult {
    unreachable;
}

fn fAnonRead(_: *File, _: []u8, _: usize) Error!usize {
    unreachable;
}

fn fAnonClose(_: *anyopaque, _: Allocator) void {
    unreachable;
}

fn fAnonPoll(_: *File) Error!fs.PollResult {
    unreachable;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const fs = urd.fs;
const Path = fs.Path;
const SharedLock = urd.sync.SharedLock;
const FileSystem = @import("FileSystem.zig");
const Dentry = @import("Dentry.zig");
const File = @import("File.zig");
const Inode = @import("Inode.zig");
