//! Represents a open file entry.

const Self = @This();
const File = Self;
const Error = fs.Error;

pub const Ops = struct {
    /// Allocate and return the per-open context for this file.
    ///
    /// Called once when the file is opened. The returned pointer is stored in
    /// `File.ctx` and forwarded to all other ops and to `close`.
    open: *const fn (inode: *Inode, allocator: Allocator) Error!*anyopaque,
    /// Iterate over all files in this directory inode.
    ///
    /// This function allocates a memory using the given allocator,
    /// then stores file entries in the allocated buffer.
    /// Caller must free the allocated buffer.
    iterate: *const fn (iter: *Iterator, allocator: Allocator) Error!?IterResult,
    /// Read data from the file at position `pos` to `buf`.
    ///
    /// Return the number of bytes read.
    read: *const fn (self: *File, buf: []u8, pos: usize) Error!usize,
    /// Write data from `buf` to the file at position `pos`.
    ///
    /// Return the number of bytes written.
    write: ?*const fn (self: *File, buf: []const u8, pos: usize) Error!usize = null,
    /// Change the size of the file, zero-filling on growth and freeing storage on shrink.
    ///
    /// Returns Error.Unsupported if the file does not support resizing.
    truncate: ?*const fn (self: *File, new_size: usize) Error!void = null,
    /// Perform a device-specific control operation.
    ///
    /// Returns Error.Unsupported if the file does not support ioctl.
    ioctl: ?*const fn (self: *File, request: u64, arg: usize) Error!usize = null,
    /// Release filesystem-specific resources associated with the file context.
    ///
    /// Called when the file's reference count reaches zero.
    close: *const fn (ctx: *anyopaque, allocator: Allocator) void,
    /// Return I/O readiness and the event to wait on if not ready.
    poll: *const fn (self: *File) Error!PollResult,
};

/// Access mode a file was opened with.
pub const AccessMode = struct {
    /// The file is readable.
    readable: bool = true,
    /// The file is writable.
    writable: bool = true,

    pub const none = AccessMode{
        .readable = false,
        .writable = false,
    };

    pub const write_only = AccessMode{
        .readable = false,
        .writable = true,
    };

    pub const read_only = AccessMode{
        .readable = true,
        .writable = false,
    };

    /// Convert to a corresponding permission.
    pub fn permission(self: AccessMode) fs.Permission {
        return .{
            .read = self.readable,
            .write = self.writable,
            .exec = false,
        };
    }
};

/// Reference point for repositioning a file offset.
pub const Whence = enum {
    /// Offset is set to the given value.
    set,
    /// Offset is set to its current location plus the given value.
    cur,
    /// Offset is set to the size of the file plus the given value.
    end,
};

/// Context used in `iterate` operation.
pub const IterResult = struct {
    /// Name of the dentry.
    name: []const u8,
    /// inode number.
    inum: Inode.Number,
    /// File type.
    type: fs.FileType,

    pub fn deinit(self: *const IterResult, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

/// Iterator instance.
pub const Iterator = struct {
    /// File this iterator is associated with.
    file: *File,
    /// Current offset in the directory.
    offset: usize,

    /// Get the next file entry in the directory.
    ///
    /// Caller must call `deinit` on the returned result after use.
    pub fn next(self: *Iterator, allocator: Allocator) Error!?IterResult {
        const ret = self.file.ops.iterate(self, allocator);
        self.file.offset = self.offset;
        return ret;
    }
};

/// File status flags.
pub const StatusFlags = struct {
    /// I/O on this file should not block.
    nonblock: bool = false,
    /// Before each writes, the file offset is positioned at the end of the file.
    append: bool = false,

    pub fn set(self: *StatusFlags, values: anytype) void {
        inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |name| {
            @field(self, name) = @field(values, name);
        }
    }
};

/// Path this file is associated with.
path: Path,
/// File offset.
offset: usize,
/// File status flags.
status_flags: StatusFlags = .{},
/// Access mode this file was opened with.
access: AccessMode = .{},
/// Whether this file supports repositioning the file offset.
seekable: bool = true,
/// File operations.
ops: Ops,
/// Reference count.
refcnt: std.atomic.Value(usize) = .init(1),
/// Type-erased pointer to the file instance.
ctx: *anyopaque,
/// Memory allocator.
allocator: Allocator,
/// Holder of inode's advisory lock for this open file.
flock: SharedLock.Holder = .{},

/// Open a file at the specified path.
///
/// Increments the reference to the given path.
/// Caller owns the returned file.
pub fn open(path: fs.Path, access: AccessMode, allocator: Allocator) Error!*File {
    _ = path.get();
    errdefer path.put();

    rtt.expect(path.mount != null);

    // Named socket file cannot be opened for RW.
    const node = path.dentry.getInode();
    if (node.ftype == .socket and (access.readable or access.writable)) {
        return Error.NoDevice;
    }

    const file = try allocator.create(File);
    errdefer allocator.destroy(file);

    if (access.writable and node.ftype == .regular) {
        try fs.checkWritable(path.mount);
    }

    const ctx = try node.fops.open(node, allocator);
    file.* = .{
        .path = path,
        .offset = 0,
        .access = access,
        .ops = node.fops,
        .allocator = allocator,
        .ctx = ctx,
    };

    return file;
}

/// Read data from the file into the buffer.
pub fn read(self: *Self, buf: []u8) Error![]u8 {
    if (self.inode().ftype == .directory) return Error.NotFile;
    if (!self.access.readable) return Error.BadAccess;

    const num_read = try self.readAt(buf, self.offset);
    self.offset += @intCast(num_read);
    self.inode().times.atime = .now();

    return buf[0..num_read];
}

/// Read data from the file into the buffer at the given position, without advancing File's offset.
pub fn pread(self: *Self, buf: []u8, pos: usize) Error![]u8 {
    if (self.inode().ftype == .directory) return Error.NotFile;
    if (!self.access.readable) return Error.BadAccess;
    if (!self.seekable) return Error.IllegalSeek;

    const num_read = try self.readAt(buf, pos);
    self.inode().times.atime = .now();
    return buf[0..num_read];
}

/// Write data from the buffer into the file.
pub fn write(self: *Self, buf: []const u8) Error!usize {
    if (self.inode().ftype == .directory) return Error.NotFile;
    if (!self.access.writable) return Error.BadAccess;
    if (self.ops.write == null) return Error.Unsupported;
    if (self.inode().ftype == .regular) try fs.checkWritable(self.path.mount);

    if (self.status_flags.append) {
        self.offset = self.size();
    }
    self.utimeUpdate();
    const num_written = try self.writeAt(buf, self.offset);
    self.offset += @intCast(num_written);
    return num_written;
}

/// Write data from the buffer into the file at the given position, without advancing File's offset.
pub fn pwrite(self: *Self, buf: []const u8, pos: usize) Error!usize {
    if (self.inode().ftype == .directory) return Error.NotFile;
    if (!self.access.writable) return Error.BadAccess;
    if (!self.seekable) return Error.IllegalSeek;
    if (self.ops.write == null) return Error.Unsupported;
    if (self.inode().ftype == .regular) try fs.checkWritable(self.path.mount);

    self.utimeUpdate();
    return self.writeAt(buf, pos);
}

/// Change the size of the file.
///
/// Returns Error.Unsupported if the file does not support resizing.
pub fn truncate(self: *Self, new_size: usize) Error!void {
    if (self.inode().ftype == .directory) return Error.NotFile;
    if (!self.access.writable) return Error.BadAccess;
    try fs.checkWritable(self.path.mount);

    if (self.ops.truncate) |f| {
        self.utimeUpdate();

        if (self.inode().cacheable) {
            try fs.page_cache.truncate(self, new_size);
        } else {
            try f(self, new_size);
        }
    } else {
        return Error.Unsupported;
    }
}

/// Reposition the file offset.
///
/// Returns error if the file does not support seeking.
pub fn seek(self: *Self, offset: i64, whence: Whence) Error!usize {
    if (!self.seekable) return Error.IllegalSeek;

    const new_offset: i64 = switch (whence) {
        .set => offset,
        .cur => try addChecked(self.offset, offset),
        .end => try addChecked(self.size(), offset),
    };
    if (new_offset < 0) return Error.InvalidArgument;

    self.offset = @intCast(new_offset);
    return self.offset;
}

/// Drop the cached data in the byte range from the page cache.
///
/// Zero-length means until the end of the file.
pub fn dropCache(self: *Self, offset: usize, len: usize) Error!void {
    const node = self.inode();
    if (node.cacheable and node.ftype == .regular) {
        try fs.page_cache.invalidate(node, offset, len);
    }
}

/// Perform a device-specific control operation.
///
/// Returns Error.Unsupported if the file does not support ioctl.
pub fn ioctl(self: *Self, request: u64, arg: usize) Error!usize {
    if (self.ops.ioctl) |f| {
        return f(self, request, arg);
    } else {
        return Error.Unsupported;
    }
}

/// Create an iterator for this file.
pub fn iterator(self: *Self) Error!Iterator {
    if (self.inode().ftype != .directory) return Error.NotDirectory;

    return .{
        .file = self,
        .offset = self.offset,
    };
}

/// Get the size of this file.
pub fn size(self: *Self) usize {
    return self.inode().size;
}

/// Increment the reference count of this file.
pub fn ref(self: *Self) void {
    _ = self.refcnt.fetchAdd(1, .acq_rel);
}

/// Decrement the reference count of this file.
///
/// If the count reaches zero, the file is deallocated and its resources are released.
pub fn unref(self: *Self) void {
    const prev = self.refcnt.fetchSub(1, .acq_rel);
    rtt.expect(prev != 0);
    if (prev == 1) {
        self.flock.release(&self.inode().user_lock);
        self.ops.close(self.ctx, self.allocator);
        self.path.dentry.unref();
        self.allocator.destroy(self);
    }
}

/// Return I/O readiness and the event to wait on if not ready.
pub fn poll(self: *Self) Error!PollResult {
    return self.ops.poll(self);
}

/// Change the permission granted to this file.
pub fn chmod(self: *Self, mode: fs.FileMode) Error!void {
    const cred = credential();
    const node = self.inode();

    try fs.checkWritable(self.path.mount);
    try node.checkModeChangeable(cred);
    return node.chmod(mode);
}

/// Change the owner user and/or group of this file.
///
/// A null argument leaves the corresponding ID unchanged.
pub fn chown(self: *Self, uid: ?u32, gid: ?u32) Error!void {
    const cred = credential();
    const node = self.inode();

    try fs.checkWritable(self.path.mount);
    try node.checkOwnerChangeable(cred, uid, gid);
    return node.chown(uid, gid);
}

/// Get the type of this file.
pub fn getType(self: *const Self) fs.FileType {
    return self.inode().ftype;
}

/// Get the permission mode of this file.
pub fn getMode(self: *const Self) fs.FileMode {
    return self.inode().mode;
}

/// Get the access, modification, and status-change timestamps of this file.
pub fn getTimes(self: *const Self) fs.Times {
    return self.inode().times;
}

/// Get the user ID of the owner.
pub fn getUid(self: *const Self) u32 {
    return self.inode().uid;
}

/// Get the group ID of theowner.
pub fn getGid(self: *const Self) u32 {
    return self.inode().gid;
}

/// Helper function to get the inode associated with this file.
fn inode(self: *const Self) *Inode {
    return self.path.dentry.getInode();
}

/// Read data from the file at the given position through the page cache.
///
/// None of access mode, timestamps, or file offset is checked or updated.
fn readAt(self: *Self, buf: []u8, pos: usize) Error!usize {
    const node = self.inode();
    return if (node.cacheable and node.ftype == .regular)
        fs.page_cache.read(self, buf, pos)
    else
        self.ops.read(self, buf, pos);
}

/// Write data to the file at the given position through the page cache if the file is cacheable.
///
/// None of access mode, timestamps, or file offset is checked or updated.
fn writeAt(self: *Self, buf: []const u8, pos: usize) Error!usize {
    const node = self.inode();
    if (node.cacheable and node.ftype == .regular) {
        return fs.page_cache.write(self, buf, pos);
    } else if (self.ops.write) |f| {
        return f(self, buf, pos);
    } else {
        return Error.Unsupported;
    }
}

/// Set the modification and status-change timestamps to the current time.
fn utimeUpdate(self: *Self) void {
    const now = fs.Timestamp.now();
    const times = &self.inode().times;
    times.mtime = now;
    times.ctime = now;
}

/// Add a signed offset to an unsigned base with overflow checking.
fn addChecked(base: usize, offset: i64) Error!i64 {
    const base_i64 = std.math.cast(i64, base) orelse {
        return Error.InvalidArgument;
    };
    return std.math.add(i64, base_i64, offset) catch Error.InvalidArgument;
}

/// Get a copy of the current task's credential.
inline fn credential() Credential {
    return urd.sched.getCurrent().group.getCredential();
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const Credential = urd.task.Credential;
const Inode = @import("Inode.zig");
const Path = fs.Path;
const PollEvents = fs.PollEvents;
const PollResult = fs.PollResult;
const SharedLock = urd.sync.SharedLock;
