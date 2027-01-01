//! inode.
//!
//! Represents a file instance other than its name.

const Self = @This();
const Inode = Self;
const Error = fs.Error;

/// inode operations.
pub const Ops = struct {
    /// Lookup an inode by its name.
    ///
    /// - `dir`: Directory inode to look up.
    /// - `name`: Name of the file to look up.
    ///
    /// Returns an inode that is associated with the found file.
    lookup: *const fn (dir: *Inode, name: []const u8) Error!?*Inode,

    /// Check whether a cached dentry under `dir` is still valid.
    ///
    /// Called every time the dentry cache hits an entry named `name` under `dir`.
    /// If this returns false, the cached entry is discarded.
    ///
    /// null if cached entries are always valid.
    revalidate: ?*const fn (dir: *Inode, name: []const u8, child: ?*Inode) bool = null,

    /// Deinitialize the inode and release associated resources.
    ///
    /// Called when the reference count of the inode reaches zero.
    deinit: *const fn (inode: *Inode) void,

    /// Create a new file under `dir` with the given name.
    ///
    /// null if the filesystem does not support file creation.
    create: ?*const fn (dir: *Inode, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, allocator: Allocator) Error!*Inode = null,

    /// Remove the directory entry of `child` under `dir`.
    ///
    /// Implementation must not release the underlying storage of the inode of `child`
    /// until the inode is `deinit()`-ed when there's not references to it anymore.
    ///
    /// Implementation has to properly modify `child`'s link count as needed.
    ///
    /// null if the filesystem does not support file removal.
    unlink: ?*const fn (dir: *Inode, child: *Dentry) Error!void = null,

    /// Create a symbolic link under `dir` with the given name pointing to `target`.
    ///
    /// null if the filesystem does not support symbolic links.
    symlink: ?*const fn (dir: *Inode, name: []const u8, target: []const u8, allocator: Allocator) Error!*Inode = null,

    /// Create a hard link to `target` under `dir` with the given name.
    ///
    /// null if the filesystem does not support hard links.
    link: ?*const fn (dir: *Inode, name: []const u8, target: *Inode) Error!void = null,

    /// Read the target of a symbolic link into the buffer.
    /// If the buffer is too small to hold the entire content, the content is implicitly truncated.
    ///
    /// Returns the number of bytes written to the buffer.
    ///
    /// null if the filesystem does not support symbolic links.
    readlink: ?*const fn (inode: *Inode, buf: []u8) Error!usize = null,

    /// Change a permission of the file.
    ///
    /// null if the filesystem does not support changing permission.
    chmod: ?*const fn (inode: *Inode, mode: fs.FileMode) Error!void = null,

    /// Change the owner user and/or group of the file.
    ///
    /// A null UID and GID should leave the corresponding ID unchanged.
    ///
    /// null if the filesystem does not support changing ownership.
    chown: ?*const fn (inode: *Inode, uid: ?u32, gid: ?u32) Error!void = null,

    /// Persist the inode's current timestamps to the backing storage.
    ///
    /// null if the filesystem does not persist timestamps.
    utimes: ?*const fn (inode: *Inode) Error!void = null,

    /// Move `child` named `old_name` under `dir` to `new_name` under `new_dir`.
    ///
    /// `replaced` is an existing inode at the destination that must be atomically replaced.
    ///
    /// null if the filesystem does not support renaming entries.
    rename: ?*const fn (dir: *Inode, old_name: []const u8, child: *Inode, new_dir: *Inode, new_name: []const u8, replaced: ?*Inode) Error!void = null,

    /// Remove the empty subdirectory of `dentry` under `dir`.
    ///
    /// Caller must ensure that `child` is empty.
    /// Implementation must not release the underlying storage of the inode of `child`
    /// until the inode is `deinit()`-ed when there's no references to it anymore.
    ///
    /// null if the filesystem does not support directory removal.
    rmdir: ?*const fn (dir: *Inode, child: *Dentry) Error!void = null,
};

/// inode number type.
pub const Number = u64;

/// Inode number.
///
/// Unique in a filesystem.
number: Number,
/// File size in bytes.
///
/// This is an in-memory file size and may differ from the on-disk size.
/// FS implementation must NOT rely on this value and manage their own on-disk size separately.
size: usize,
/// File type.
ftype: fs.FileType,
/// Permission granted to this file's owner, group, and others.
mode: fs.FileMode = .{},
/// User ID of the owner.
uid: u32 = 0,
/// Group ID of the owner.
gid: u32 = 0,
/// Access, modification, and status-change timestamps.
times: fs.Times = .{},
/// Number of hard links to this inode.
nlinks: u32 = 1,

/// Inode operations.
iops: Ops,
/// File operations.
fops: File.Ops,
/// Reference count.
refcnt: std.atomic.Value(usize) = .init(1),
/// Inode cache this inode belongs.
///
/// null if the filesystem does not cache its inodes.
icache: ?*fs.InodeCache = null,
/// Advisory lock for user-level synchronization shared by all open files of this inode.
///
/// This lock is completely for advisory purposes for users.
user_lock: SharedLock = .{},

/// Whether the file data can be cached in the page cache.
cacheable: bool = false,
/// Cached pages for this inode.
cache: fs.page_cache.InodeCache = .{},

/// Lookup an inode by its name.
pub fn lookup(self: *Self, name: []const u8) Error!?*Inode {
    if (self.ftype != .directory) return Error.NotDirectory;

    return self.iops.lookup(self, name);
}

/// Check whether a cached dentry under this directory is still valid.
pub fn revalidate(self: *Self, name: []const u8, child: ?*Inode) bool {
    rtt.expectEqual(.directory, self.ftype);

    if (self.iops.revalidate) |f| {
        return f(self, name, child);
    } else {
        return true;
    }
}

/// Increment the reference count of this inode.
pub fn ref(self: *Self) void {
    _ = self.refcnt.fetchAdd(1, .acq_rel);
}

/// Increment the reference count of this inode.
///
/// If the reference count is already zero, just returns false.
pub fn tryref(self: *Self) bool {
    var cur = self.refcnt.load(.acquire);
    while (cur != 0) {
        cur = self.refcnt.cmpxchgWeak(
            cur,
            cur + 1,
            .acq_rel,
            .acquire,
        ) orelse return true;
    }
    return false;
}

/// Decrement the reference count of this inode.
///
/// If the count reaches zero, the inode is deallocated and its resources are released.
pub fn unref(self: *Self) void {
    const prev = self.refcnt.fetchSub(1, .acq_rel);
    rtt.expect(prev != 0);
    if (prev == 1) {
        if (self.icache) |c| c.remove(self);
        if (self.cacheable) fs.page_cache.dropInode(self);
        self.iops.deinit(self);
    }
}

/// Create a file of the given type under this inode with the given name.
pub fn create(self: *Self, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, allocator: Allocator) Error!*Inode {
    if (self.ftype != .directory) {
        return Error.NotDirectory;
    }

    if (try self.lookup(name)) |existing| {
        existing.unref();
        return Error.AlreadyExists;
    }

    if (self.iops.create) |f| {
        const inode = try f(
            self,
            name,
            ftype,
            mode,
            allocator,
        );
        errdefer inode.unref();
        try self.completeCreation(inode);
        return inode;
    } else {
        return Error.Unsupported;
    }
}

/// Change the permission granted to this file.
pub fn chmod(self: *Self, mode: fs.FileMode) Error!void {
    if (self.iops.chmod) |f| {
        try f(self, mode);
    }
    // Update in-memory state.
    self.mode = mode;
    self.times.ctime = .now();
    // Update on-disk timestamps.
    try self.persistTimes();
}

/// Change the owner user and/or group of this file.
///
/// A null argument leaves the corresponding ID unchanged.
pub fn chown(self: *Self, uid: ?u32, gid: ?u32) Error!void {
    if (self.iops.chown) |f| {
        try f(self, uid, gid);
    }
    // Update in-memory state.
    if (uid) |v| self.uid = v;
    if (gid) |v| self.gid = v;
    self.times.ctime = .now();
    // Update on-disk timestamps.
    try self.persistTimes();
}

/// Update the file's timestamps.
///
/// Timestamp specified as null does not change.
pub fn utimes(self: *Self, atime: ?fs.Timestamp, mtime: ?fs.Timestamp) Error!void {
    if (atime) |v| self.times.atime = v;
    if (mtime) |v| self.times.mtime = v;
    // Update in-memory state.
    self.times.ctime = .now();
    // Update on-disk timestamps.
    try self.persistTimes();
}

/// Create a symbolic link under this inode with the given name, pointing to `target`.
pub fn symlink(self: *Self, name: []const u8, target: []const u8, allocator: Allocator) Error!*Inode {
    if (self.ftype != .directory) {
        return Error.NotDirectory;
    }

    if (try self.lookup(name)) |existing| {
        existing.unref();
        return Error.AlreadyExists;
    }

    if (self.iops.symlink) |f| {
        const inode = try f(
            self,
            name,
            target,
            allocator,
        );
        errdefer inode.unref();
        try self.completeCreation(inode);
        return inode;
    } else {
        return Error.Unsupported;
    }
}

/// Create a hard link to `target` under this directory with the given name.
pub fn link(self: *Self, name: []const u8, target: *Inode) Error!void {
    if (self.ftype != .directory) {
        return Error.NotDirectory;
    }
    if (target.ftype == .directory) {
        return Error.NotPermitted;
    }

    if (self.iops.link) |f| {
        try f(self, name, target);
        // Update in-memory state.
        target.times.ctime = .now();
        // Update on-disk timestamps.
        try target.persistTimes();
        try self.touchDir();
    } else {
        return Error.Unsupported;
    }
}

/// Read the target of this symbolic link into the buffer.
/// If the buffer is too small to hold the entire content, the content is implicitly truncated.
///
/// Returns the number of bytes written to the buffer.
pub fn readlink(self: *Self, buf: []u8) Error!usize {
    if (self.ftype != .symlink) return Error.InvalidArgument;

    if (self.iops.readlink) |f| {
        return f(self, buf);
    } else {
        return Error.Unsupported;
    }
}

/// Move `child` named `old_name` under `dir` to `new_name` under `new_dir`.
pub fn rename(self: *Self, old_name: []const u8, child: *Inode, new_dir: *Inode, new_name: []const u8, replaced: ?*Inode) Error!void {
    if (self.ftype != .directory) return Error.NotDirectory;
    if (new_dir.ftype != .directory) return Error.NotDirectory;

    if (self.iops.rename) |f| {
        try f(
            self,
            old_name,
            child,
            new_dir,
            new_name,
            replaced,
        );
        // Update in-memory state.
        child.times.ctime = .now();
        // Update on-disk timestamps.
        try child.persistTimes();
        try self.touchDir();
        if (new_dir != self) {
            try new_dir.touchDir();
        }
    } else {
        return Error.Unsupported;
    }
}

/// Remove a file entry of `child` under this directory.
pub fn unlink(self: *Self, child: *Dentry) Error!void {
    if (self.ftype != .directory) return Error.NotDirectory;

    if (self.iops.unlink) |f| {
        try f(self, child);
        try self.touchDir();
    } else {
        return Error.Unsupported;
    }
}

/// Remove the empty subdirectory from this directory.
///
/// Caller must ensure that the inode of `child` is empty.
pub fn rmdir(self: *Self, child: *Dentry) Error!void {
    if (self.ftype != .directory) return Error.NotDirectory;

    if (self.iops.rmdir) |f| {
        try f(self, child);
        try self.touchDir();
    } else {
        return Error.Unsupported;
    }
}

/// Set the owner of a newly created inode to the given credential.
pub fn setOwner(self: *Self, cred: Credential) void {
    self.uid = cred.euid;
    self.gid = cred.egid;
}

/// Check if the given credential has access to this inode.
pub fn checkAccess(self: *const Self, cred: Credential, want: fs.Permission) error{NoPermission}!void {
    if (cred.isPrivileged()) {
        if (!want.exec) {
            return;
        }
        // Even super-user can't execute it if the inode does not have execute permission.
        if (self.ftype == .directory) {
            return;
        }
        if (self.mode.user.exec or self.mode.group.exec or self.mode.other.exec) {
            return;
        }
        return error.NoPermission;
    }

    if (cred.euid == self.uid) {
        return if (self.mode.user.has(want)) {} else error.NoPermission;
    } else if (cred.isInGroup(self.gid)) {
        return if (self.mode.group.has(want)) {} else error.NoPermission;
    } else {
        return if (self.mode.other.has(want)) {} else error.NoPermission;
    }
}

/// Check if the given credential can change the mode of this inode.
pub fn checkModeChangeable(self: *const Self, cred: Credential) error{NotPermitted}!void {
    if (cred.isPrivileged() or cred.euid == self.uid) {
        return;
    }
    return error.NotPermitted;
}

/// Check if the given credential can change the owner or group of this inode.
pub fn checkOwnerChangeable(self: *const Self, cred: Credential, uid: ?u32, gid: ?u32) error{NotPermitted}!void {
    if (cred.isPrivileged()) {
        return;
    }

    const is_owner = cred.euid == self.uid;
    if (uid) |v| {
        if (!is_owner or v != self.uid) return error.NotPermitted;
    }
    if (gid) |v| {
        if (!is_owner or !(v == self.gid or cred.isInGroup(v))) return error.NotPermitted;
    }
}

// =============================================================
// Helpers
// =============================================================

/// Finish the creation of the inode under this directory.
fn completeCreation(self: *Self, child: *Self) Error!void {
    const now = fs.Timestamp.now();

    if (child.times.none()) child.times = .{
        .atime = now,
        .mtime = now,
        .ctime = now,
    };
    try child.persistTimes();

    self.times.mtime = now;
    self.times.ctime = now;
    try self.persistTimes();
}

/// Record that the entries of this directory have been modified.
fn touchDir(self: *Self) Error!void {
    const now = fs.Timestamp.now();
    self.times.mtime = now;
    self.times.ctime = now;
    try self.persistTimes();
}

/// Persist the inode's current timestamps.
fn persistTimes(self: *Self) Error!void {
    if (self.iops.utimes) |f| {
        try f(self);
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const Credential = urd.task.Credential;
const SharedLock = urd.sync.SharedLock;
const fs = urd.fs;
const Dentry = @import("Dentry.zig");
const File = @import("File.zig");
