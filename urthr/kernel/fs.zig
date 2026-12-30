pub const Dentry = @import("fs/Dentry.zig");
pub const FdTable = @import("fs/FdTable.zig");
pub const File = @import("fs/File.zig");
pub const FileSystem = @import("fs/FileSystem.zig");
pub const Inode = @import("fs/Inode.zig");
pub const InodeCache = @import("fs/InodeCache.zig");
pub const Mount = @import("fs/Mount.zig");
pub const page_cache = @import("fs/page_cache.zig");

pub const DevFs = @import("fs/filesystems/DevFs.zig");
pub const DevPts = @import("fs/filesystems/DevPts.zig");
pub const Ext4 = @import("fs/filesystems/Ext4.zig");
pub const Fat32 = @import("fs/filesystems/Fat32.zig");
pub const PipeFs = @import("fs/filesystems/PipeFs.zig");
pub const ProcFs = @import("fs/filesystems/ProcFs.zig");
pub const RootFs = @import("fs/filesystems/RootFs.zig");
pub const SocketFs = @import("fs/filesystems/SocketFs.zig");
pub const TimerFs = @import("fs/filesystems/TimerFs.zig");
pub const TmpFs = @import("fs/filesystems/TmpFs.zig");

/// Filesystem-specific errors.
pub const Error = error{
    /// A file already exists.
    AlreadyExists,
    /// Attempting to mount on a directory that is already a mount point.
    AlreadyMounted,
    /// The filesystem type is not recognized or invalid.
    InvalidFilesystem,
    /// The path component is not a directory.
    NotDirectory,
    /// The entry is not a file.
    NotFile,
    /// The specified file or directory was not found.
    NotFound,
    /// The directory is not empty.
    NotEmpty,
    /// Cannot operate on the resource.
    Busy,
    /// Filesystem data is corrupted.
    CorruptedData,
    /// The operation is not supported by the filesystem.
    Unsupported,
    /// Write to a pipe with no readers.
    BrokenPipe,
    /// The filesystem is full and cannot accommodate more data.
    NoSpace,
    /// The file was not opened with the access mode required for the operation.
    BadAccess,
    /// The file does not support repositioning the file offset.
    IllegalSeek,
    /// The argument is invalid.
    InvalidArgument,
    /// Operation would block and the file is in non-blocking mode.
    WouldBlock,
    /// A blocking operation was interrupted, and can be restarted since no operation is performed.
    Interrupted,
    /// Connection refused.
    ///
    /// TODO: should be here?
    ConnectionRefused,
    /// The file descriptor does not refer to a socket.
    NotSocket,
    /// The socket is not connected.
    NotConnected,
    /// The socket is already connected.
    AlreadyConnected,
    /// The source and destination are on different filesystems.
    CrossDevice,
    /// Too many symbolic links were encountered while resolving a path.
    Loop,
    /// The network is down.
    NetworkDown,
    /// The message is too large to be sent at once.
    MessageTooLong,
    /// No such device.
    NoDevice,
    /// The filesystem is read-only.
    ReadOnly,
    /// Permission denied by file attributes.
    NoPermission,
    /// Operation not permitted.
    NotPermitted,
    /// Too many links to a file.
    TooManyLinks,
} || block.Error;

pub const max_fds: usize = FdTable.max_fds;

/// File type.
pub const FileType = enum {
    /// Regular file.
    regular,
    /// Directory.
    directory,
    /// Symbolic link.
    symlink,
    /// Socket.
    socket,
    /// Named pipe or FIFO.
    fifo,
};

/// Location in the filesystem tree.
///
/// A function that returns a `Path` transfers its reference to the caller.
/// The caller must `put()` it after use.
///
/// A function that takes a `Path` only borrows it,
/// and takes its own reference only if it keeps the path.
///
/// Note that some functions may take over the reference to the path and consume it.
pub const Path = struct {
    /// Directory entry.
    dentry: *Dentry,
    // Mount this path belongs to.
    mount: ?*Mount,

    /// Take an additional reference to the path.
    pub fn get(self: Path) Path {
        self.dentry.ref();
        return self;
    }

    /// Release the reference held by the path.
    pub fn put(self: Path) void {
        self.dentry.unref();
    }
};

/// Timestamp in nanoseconds since the UNIX epoch.
pub const Timestamp = struct {
    /// Nanoseconds since the epoch.
    ns: u64,

    /// The zero timestamp.
    pub const zero = Timestamp{ .ns = 0 };

    /// The current time.
    pub fn now() Timestamp {
        return .{ .ns = urd.time.getRealtime() };
    }

    /// Build a timestamp from the given time.
    pub fn from(sec: i64, nsec: i64) error{InvalidArgument}!Timestamp {
        if (sec < 0 or nsec < 0 or nsec >= std.time.ns_per_s) {
            return error.InvalidArgument;
        }
        const s: u64 = @intCast(sec);
        const n: u64 = @intCast(nsec);
        if (s > (std.math.maxInt(u64) - n) / std.time.ns_per_s) {
            // Overflow.
            return error.InvalidArgument;
        }
        return .{ .ns = s * std.time.ns_per_s + n };
    }

    /// Split into a pair of seconds and nanoseconds.
    pub fn to(self: Timestamp) struct { sec: i64, nsec: i64 } {
        return .{
            .sec = @intCast(self.ns / std.time.ns_per_s),
            .nsec = @intCast(self.ns % std.time.ns_per_s),
        };
    }

    pub fn none(self: Timestamp) bool {
        return std.meta.eql(self, .zero);
    }
};

/// Timestamps.
pub const Times = struct {
    /// Time of last access.
    atime: Timestamp = .zero,
    /// Time of last modification.
    mtime: Timestamp = .zero,
    /// Time of last status change.
    ctime: Timestamp = .zero,

    /// Create new timestamps with all fields set to the current time.
    pub fn now() Times {
        const t = Timestamp.now();
        return .{
            .atime = t,
            .mtime = t,
            .ctime = t,
        };
    }

    /// Check if all timestamps are zero.
    pub fn none(self: Times) bool {
        return self.ctime.none() and self.mtime.none() and self.atime.none();
    }
};

/// Access permission.
pub const Permission = struct {
    /// Readable.
    read: bool = false,
    /// Writable.
    write: bool = false,
    /// Executable.
    exec: bool = false,

    /// Not accessible.
    pub const none = Permission{};
    /// Execute-only permission.
    pub const xo = Permission{ .exec = true };
    /// Read-only permission.
    pub const ro = Permission{ .read = true };
    /// Write-only permission.
    pub const wo = Permission{ .write = true };
    /// Write-execute permission.
    pub const wx = Permission{ .write = true, .exec = true };
    /// Read-write permission.
    pub const rw = Permission{ .read = true, .write = true };
    /// Read-execute permission.
    pub const rx = Permission{ .read = true, .exec = true };
    /// Read-write-execute permission.
    pub const rwx = Permission{ .read = true, .write = true, .exec = true };

    /// Check if this permission includes all the requested permissions.
    pub fn has(self: Permission, want: Permission) bool {
        return (!want.read or self.read) and
            (!want.write or self.write) and
            (!want.exec or self.exec);
    }

    /// Clear the bits set in the given mask.
    pub fn clear(self: Permission, mask: Permission) Permission {
        return .{
            .read = self.read and !mask.read,
            .write = self.write and !mask.write,
            .exec = self.exec and !mask.exec,
        };
    }
};

/// Permission granted to a file's owner, group, and others.
pub const FileMode = struct {
    /// Permission for the file owner.
    user: Permission = .rwx,
    /// Permission for the file's group.
    group: Permission = .rwx,
    /// Permission for others.
    other: Permission = .rwx,
    /// Special mode flags.
    flags: Flags = .none,

    pub const default = FileMode{
        .user = .none,
        .group = .{ .write = true },
        .other = .{ .write = true },
    };

    /// Special file mode flags.
    pub const Flags = struct {
        /// Sticky bit.
        sticky: bool = false,
        /// Set-group-ID.
        sgid: bool = false,
        /// Set-user-ID.
        suid: bool = false,

        pub const none = Flags{};
    };

    /// Apply this mask to a requested file mode, clearing the masked-out bits.
    pub fn apply(self: FileMode, mode: FileMode) FileMode {
        return .{
            .other = mode.other.clear(self.other),
            .group = mode.group.clear(self.group),
            .user = mode.user.clear(self.user),
            .flags = mode.flags,
        };
    }
};

/// I/O readiness events.
pub const PollEvents = packed struct {
    /// Readable data is available.
    in: bool = false,
    /// Urgent data is available.
    urgent: bool = false,
    /// Writable data is available.
    out: bool = false,
    /// Hang up. Both directions are shut down.
    hup: bool = false,

    // No events are ready.
    pub const none = PollEvents{};
};

/// Result of a poll operation.
pub const PollResult = struct {
    /// Currently ready events.
    events: PollEvents,
    /// Event to wait on when not ready.
    wait: ?*Event = null,
};

/// Initialize the filesystem subsystem.
///
/// Current thread's root directory is set to the unmounted root.
pub fn init(allocator: Allocator) Error!void {
    // Initialize the empty root.
    const inode = try allocator.create(Inode);
    errdefer allocator.destroy(inode);
    const dentry = try allocator.create(Dentry);
    errdefer allocator.destroy(dentry);

    inode.* = .{
        .number = 0,
        .size = 0,
        .ftype = .directory,
        .iops = undefined,
        .fops = undefined,
    };
    dentry.* = .{
        .name = "",
        ._inode = inode,
        .parent = null,
        .allocator = allocator,
    };
    dentry.ref(); // + for the cwd

    const current = sched.getCurrent();
    current.fs = .{
        .info = try .new(
            allocator,
            .{ .dentry = dentry, .mount = null },
            .{ .dentry = dentry, .mount = null },
        ),
        .fdtbl = try .new(allocator),
    };

    // Initialize the dentry cache.
    dcache = Dentry.Cache.new(allocator);
    // Initialize the pipe filesystem.
    pipefs = try PipeFs.init(allocator);
    // Initialize the timerfd filesystem.
    timerfs = try TimerFs.init(allocator);
    // Initialize the socket filesystem.
    socketfs = try SocketFs.init(allocator);
}

/// Create a new pipe and return its read and write file objects.
pub fn createPipe() Error!PipeFs.PipePair {
    return pipefs.createPipe();
}

/// Create a new timerfd and return its file object.
pub fn createTimer(clock: urd.time.Clock) Error!*File {
    return timerfs.createTimer(clock);
}

/// Create a new socket file wrapping the given protocol-specific descriptor.
///
/// The created socket is backed by the given protocol backend.
/// The backend can identify the socket instance by the given opaque descriptor.
pub fn createSocket(backend: *const SocketFs.Backend, desc: usize) Error!*File {
    return socketfs.createSocket(backend, desc);
}

/// Create a socket node at the specified path and return its path.
///
/// The node is just a name in the filesystem and can't be opened.
/// This function only creates a node and it's not backed by any actual socket implementation.
pub fn createSocketNode(s: []const u8, mode: FileMode, allocator: Allocator) Error!Path {
    const cwd = getCwd();
    defer cwd.put();

    return createNodeAt(cwd, s, .socket, mode, allocator, false);
}

/// Mount a filesystem to the specified path.
///
/// `source` is duplicated if not null.
pub fn mount(path: Path, fs: FileSystem, source: ?[]const u8, allocator: Allocator) Error!void {
    return mounts.attach(path, fs, source, allocator);
}

/// Unmount the filesystem mounted at the specified path.
///
/// `path` must be the root of a mount.
/// The reference to `path` is not consumed.
pub fn umount(path: Path, allocator: Allocator) Error!void {
    // Flush all dirty pages before unmounting.
    try page_cache.flushAll();

    glock.lock();
    defer glock.unlock();

    const mnt = path.mount orelse {
        return Error.InvalidArgument;
    };
    if (path.dentry != mnt.root) {
        return Error.InvalidArgument;
    }
    if (mnt.parent == null) {
        return Error.Busy; // root filesystem cannot be unmounted.
    }

    // Drop cached dentries.
    try dcache.removeSubtree(mnt.root);

    return mounts.detach(mnt, allocator);
}

/// Call `f(ctx, mnt)` for each mount in the system.
///
/// The mount table is locked during the iteration.
pub fn forEachMount(ctx: anytype, comptime f: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    return mounts.forEach(ctx, f);
}

/// Write back all dirty data of all mounted filesystems.
pub fn syncAll() Error!void {
    try page_cache.flushAll();
    return mounts.syncAll();
}

/// Write back all dirty data of the filesystem the given path belongs to.
pub fn syncFsAt(path: Path) Error!void {
    const mnt = path.mount orelse return Error.InvalidArgument;
    try page_cache.flushAll(); // TODO: flush only pages of this filesystem.
    return mnt.filesystem.sync();
}

/// Check if the filesystem of the mount accepts modifications.
pub fn checkWritable(mnt: ?*Mount) Error!void {
    if (mnt) |m| {
        if (m.readonly) return Error.ReadOnly;
    }
}

/// Create a directory under the given directory with the given name.
pub fn mkdirAt(dir: Path, path: []const u8, mode: FileMode, allocator: Allocator) Error!void {
    const created = try createNodeAt(dir, path, .directory, mode, allocator, false);
    created.put();
}

/// Create a directory at the specified path.
pub fn mkdir(s: []const u8, mode: FileMode, allocator: Allocator) Error!void {
    const cwd = getCwd();
    defer cwd.put();

    return mkdirAt(cwd, s, mode, allocator);
}

/// Create a symbolic link under the given directory with the given name pointing to `target`.
pub fn symlinkAt(dir: Path, linkpath: []const u8, target: []const u8, allocator: Allocator) Error!void {
    glock.lock();
    defer glock.unlock();

    const parent, const basename = try resolveParent(
        dir,
        linkpath,
        allocator,
    );
    const cur = followDown(parent);
    defer cur.put();

    if (cur.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    try cur.dentry.checkAccess(credential(), .wx);
    try checkWritable(cur.mount);

    if (basename.len == 0) {
        return Error.AlreadyExists;
    }
    if (std.mem.eql(u8, ".", basename) or std.mem.eql(u8, "..", basename)) {
        return Error.AlreadyExists;
    }

    const inode = try cur.dentry.getInode().symlink(
        basename,
        target,
        allocator,
    );
    inode.setOwner(credential());

    const dentry = try insertDentry(cur, basename, inode, allocator);
    dentry.unref();
}

/// Create a symbolic link pointing to `target` at the specified path.
pub fn symlink(target: []const u8, linkpath: []const u8, allocator: Allocator) Error!void {
    const cwd = getCwd();
    defer cwd.put();

    return symlinkAt(
        cwd,
        linkpath,
        target,
        allocator,
    );
}

/// Create a hard link to under the given directory with the given name.
pub fn linkAt(old_dir: Path, old_name: []const u8, new_dir: Path, new_name: []const u8, follow: bool, allocator: Allocator) Error!void {
    glock.lock();
    defer glock.unlock();

    const old_path = try resolvePath(
        old_dir,
        old_name,
        allocator,
        follow,
    );
    defer old_path.put();

    const parent, const basename = try resolveParent(
        new_dir,
        new_name,
        allocator,
    );
    const cur = followDown(parent);
    defer cur.put();

    if (cur.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    // The destination must not exist.
    const dest_path: ?Path = resolvePath(
        cur,
        basename,
        allocator,
        false,
    ) catch |err| switch (err) {
        Error.NotFound => null,
        else => return err,
    };
    if (dest_path) |dest| {
        dest.put();
        return Error.AlreadyExists;
    }

    // Linking across mounts is not allowed.
    if (old_path.mount != cur.mount) {
        return Error.CrossDevice;
    }

    // Check writability of destination directory.
    try cur.dentry.checkAccess(credential(), .wx);
    try checkWritable(cur.mount);

    try cur.dentry.getInode().link(basename, old_path.dentry.getInode());

    // Drop the negative dentry of the destination.
    _ = dcache.mayRemove(cur.dentry, basename, isCaseInsensitive(cur.mount));
}

/// Create a new regular file under the specified directory and open it.
///
/// If `follow` is true and the final component is a symbolic link, the file is created at its target.
pub fn createAt(dir: Path, path: []const u8, mode: FileMode, access: File.AccessMode, allocator: Allocator, follow: bool) Error!*File {
    const created = try createNodeAt(dir, path, .regular, mode, allocator, follow);
    defer created.put();

    return File.open(created, access, allocator);
}

/// Create a new regular file at the specified path and open it.
///
/// If `follow` is true and the final component is a symbolic link, the file is created at its target.
pub fn create(s: []const u8, mode: FileMode, access: File.AccessMode, allocator: Allocator, follow: bool) Error!*File {
    const cwd = getCwd();
    defer cwd.put();

    return createAt(cwd, s, mode, access, allocator, follow);
}

/// Create a node of the given type under the given directory with the given name.
///
/// Caller owns the returned path.
fn createNodeAt(dir: Path, path: []const u8, ftype: FileType, mode: FileMode, allocator: Allocator, follow: bool) Error!Path {
    glock.lock();
    defer glock.unlock();

    return createNodeImpl(dir, path, ftype, mode, allocator, follow, 0);
}

fn createNodeImpl(dir: Path, path: []const u8, ftype: FileType, mode: FileMode, allocator: Allocator, follow: bool, depth: usize) Error!Path {
    rtt.expect(glock.isLocked());

    const parent, const basename = try resolveParent(
        dir,
        path,
        allocator,
    );
    const cur = followDown(parent);
    defer cur.put();

    if (cur.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    // Follow the symlink if the final component is a link.
    if (follow) blk: {
        const existing = resolvePath(
            cur,
            basename,
            allocator,
            false,
        ) catch |err| switch (err) {
            Error.NotFound => break :blk,
            else => return err,
        };
        defer existing.put();

        const link = existing.dentry.getInode();
        if (link.ftype != .symlink) {
            break :blk;
        }
        if (depth >= max_symlink_depth) {
            return Error.Loop;
        }

        const buf = try allocator.alloc(u8, symlink_max_len);
        defer allocator.free(buf);
        const n = try link.readlink(buf);

        return createNodeImpl(cur, buf[0..n], ftype, mode, allocator, follow, depth + 1);
    }

    // Permission is checked for the actual directory (symlink is already followed).
    try cur.dentry.checkAccess(credential(), .wx);
    try checkWritable(cur.mount);

    if (basename.len == 0) return switch (ftype) {
        .regular => Error.NotFile,
        else => Error.AlreadyExists,
    };
    if (std.mem.eql(u8, ".", basename) or std.mem.eql(u8, "..", basename)) {
        return Error.AlreadyExists;
    }

    const inode = try cur.dentry.getInode().create(
        basename,
        ftype,
        mode,
        allocator,
    );
    inode.setOwner(credential());

    const dentry = try insertDentry(cur, basename, inode, allocator);
    return .{ .dentry = dentry, .mount = cur.mount };
}

/// Resolve a path to a Path without opening a File.
///
/// If `follow` is true and the final component is a symbolic link, it is followed.
///
/// Caller must call `path.put()` after use.
pub fn resolve(s: []const u8, allocator: Allocator, follow: bool) Error!Path {
    const cwd = getCwd();
    defer cwd.put();

    return resolvePath(cwd, s, allocator, follow);
}

/// Read the target of a symbolic link at the specified path into the buffer.
///
/// If the buffer is too small, the content is implicitly truncated.
///
/// Returns the number of bytes written to the buffer.
pub fn readlink(s: []const u8, buf: []u8, allocator: Allocator) Error!usize {
    const path = try resolve(s, allocator, false);
    defer path.put();

    return path.dentry.getInode().readlink(buf);
}

/// Read the target of a symbolic link relative to the given directory into the buffer.
///
/// If the buffer is too small, the content is implicitly truncated.
///
/// Returns the number of bytes written to the buffer.
pub fn readlinkAt(dir: Path, s: []const u8, buf: []u8, allocator: Allocator) Error!usize {
    if (std.fs.path.isAbsolute(s)) {
        return Error.InvalidArgument;
    }
    if (dir.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    const path = try resolvePath(dir, s, allocator, false);
    defer path.put();

    return path.dentry.getInode().readlink(buf);
}

/// Build the absolute path string for a given Path.
///
/// Caller must free the returned slice after use.
pub fn getPath(path: Path, allocator: Allocator) Error![]u8 {
    var components: std.ArrayList([]const u8) = .empty;
    defer components.deinit(allocator);

    var cur_dentry = path.dentry;
    var cur_mount = path.mount;

    while (true) {
        try components.append(allocator, cur_dentry.name);

        if (cur_mount) |mnt| {
            if (cur_dentry == mnt.root) {
                if (mnt.parent) |parent_mnt| {
                    // Cross mount boundary upward.
                    cur_dentry = mnt.mntpoint;
                    cur_mount = parent_mnt;
                    continue;
                } else {
                    break;
                }
            }
        }

        cur_dentry = cur_dentry.parent orelse break;
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.append(allocator, '/');

    // Iterate conmponents in reverse.
    var i = components.items.len;
    while (i > 0) {
        i -= 1;
        const name = components.items[i];
        if (name.len == 0) continue;
        try buf.appendSlice(allocator, name);
        try buf.append(allocator, '/');
    }

    // Remove trailing slash unless the path is root.
    if (buf.items.len > 1) _ = buf.pop();

    return buf.toOwnedSlice(allocator);
}

/// Open a file at the specified path.
///
/// If `follow` is true and the final component is a symbolic link, it is followed.
pub fn open(s: []const u8, access: File.AccessMode, allocator: Allocator, follow: bool) Error!*File {
    const path = try resolve(s, allocator, follow);
    defer path.put();

    const inode = path.dentry.getInode();
    try inode.checkAccess(credential(), access.permission());

    return File.open(path, access, allocator);
}

/// Open a file relative to a directory.
///
/// If `follow` is true and the final component is a symbolic link, it is followed.
pub fn openAt(dir: Path, s: []const u8, access: File.AccessMode, allocator: Allocator, follow: bool) Error!*File {
    if (std.fs.path.isAbsolute(s)) {
        return Error.InvalidArgument;
    }
    if (dir.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    const path = try resolvePath(dir, s, allocator, follow);
    defer path.put();

    const inode = path.dentry.getInode();
    try inode.checkAccess(credential(), access.permission());

    return File.open(path, access, allocator);
}

/// Remove a regular file at the specified path.
///
/// The directory entry is removed immediately,
/// but the underlying storage is only reclaimed once the last open file referring to it is closed.
pub fn unlink(s: []const u8, allocator: Allocator) Error!void {
    glock.lock();
    defer glock.unlock();

    const path = try resolve(s, allocator, false);
    defer path.put();

    return unlinkImpl(path, s);
}

/// Remove a regular file relative to a directory.
///
/// The directory entry is removed immediately,
/// but the underlying storage is only reclaimed once the last open file referring to it is closed.
pub fn unlinkAt(dir: Path, s: []const u8, allocator: Allocator) Error!void {
    if (std.fs.path.isAbsolute(s)) {
        return Error.InvalidArgument;
    }
    if (dir.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    glock.lock();
    defer glock.unlock();

    const path = try resolvePath(dir, s, allocator, false);
    defer path.put();

    return unlinkImpl(path, s);
}

/// Detach the directory entry.
fn unlinkImpl(path: Path, s: []const u8) Error!void {
    try checkWritable(path.mount);

    if (path.dentry.getInode().ftype == .directory) {
        return Error.NotFile;
    }

    // A regular file always has a parent.
    const parent_dentry = path.dentry.parent.?;
    try parent_dentry.checkAccess(credential(), .wx);

    const basename = std.fs.path.basenamePosix(s);

    try parent_dentry.getInode().unlink(path.dentry);
    dcache.remove(parent_dentry, basename, isCaseInsensitive(path.mount));

    // Try discarding cached pages.
    if (path.dentry.getInode().cacheable) {
        page_cache.discardUnlinked(path.dentry);
    }
}

/// Remove an empty directory at the specified path.
pub fn rmdir(s: []const u8, allocator: Allocator) Error!void {
    glock.lock();
    defer glock.unlock();

    const path = try resolve(s, allocator, false);
    defer path.put();

    return rmdirImpl(path, s, allocator);
}

/// Remove an empty directory relative to a directory.
pub fn rmdirAt(dir: Path, s: []const u8, allocator: Allocator) Error!void {
    if (std.fs.path.isAbsolute(s)) {
        return Error.InvalidArgument;
    }
    if (dir.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    glock.lock();
    defer glock.unlock();

    const path = try resolvePath(dir, s, allocator, false);
    defer path.put();

    return rmdirImpl(path, s, allocator);
}

/// Detach the directory entry for an empty directory.
fn rmdirImpl(path: Path, s: []const u8, allocator: Allocator) Error!void {
    try checkWritable(path.mount);

    if (path.dentry.getInode().ftype != .directory) {
        return Error.NotDirectory;
    }

    const basename = std.fs.path.basenamePosix(s);
    if (std.mem.eql(u8, ".", basename) or std.mem.eql(u8, "..", basename)) {
        return Error.InvalidArgument;
    }

    // The root of a filesystem has no parent.
    const parent_dentry = path.dentry.parent orelse return Error.Busy;
    try parent_dentry.checkAccess(credential(), .wx);
    // Something else is mounted on top of this directory.
    if (path.dentry.mount != null) {
        return Error.Busy;
    }

    if (!try isEmptyDir(path, allocator)) {
        return Error.NotEmpty;
    }

    try parent_dentry.getInode().rmdir(path.dentry);
    dcache.removeDirectory(path.dentry, isCaseInsensitive(path.mount));
}

/// Check whether a directory has no entries.
fn isEmptyDir(path: Path, allocator: Allocator) Error!bool {
    const file = try File.open(path, .{
        .readable = true,
        .writable = false,
    }, allocator);
    defer file.unref();

    // Filesystems may or may not report "." and "..".
    var iter = try file.iterator();
    while (try iter.next(allocator)) |ent| {
        defer ent.deinit(allocator);
        if (std.mem.eql(u8, ".", ent.name) or std.mem.eql(u8, "..", ent.name)) {
            continue;
        }
        return false;
    }
    return true;
}

/// Move a directory entry to the specified directory with a new name.
///
/// If the new name already exists and `noreplace` is not set, it is replaced atomically.
pub fn renameAt(old_dir: Path, old_name: []const u8, new_dir: Path, new_name: []const u8, noreplace: bool, allocator: Allocator) Error!void {
    glock.lock();
    defer glock.unlock();

    const old_parent, const old_basename = try resolveParent(
        old_dir,
        old_name,
        allocator,
    );
    const old_cur = followDown(old_parent);
    defer old_cur.put();

    const new_parent, const new_basename = try resolveParent(
        new_dir,
        new_name,
        allocator,
    );
    const new_cur = followDown(new_parent);
    defer new_cur.put();

    if (old_basename.len == 0 or new_basename.len == 0 or
        std.mem.eql(u8, ".", old_basename) or std.mem.eql(u8, "..", old_basename) or
        std.mem.eql(u8, ".", new_basename) or std.mem.eql(u8, "..", new_basename))
    {
        return Error.InvalidArgument;
    }

    if (old_cur.dentry.getInode().ftype != .directory) return Error.NotDirectory;
    if (new_cur.dentry.getInode().ftype != .directory) return Error.NotDirectory;
    if (old_cur.mount != new_cur.mount) return Error.CrossDevice;

    try old_cur.dentry.checkAccess(credential(), .wx);
    try new_cur.dentry.checkAccess(credential(), .wx);
    try checkWritable(old_cur.mount);

    // The source must exist.
    const old_path = try resolvePath(
        old_cur,
        old_basename,
        allocator,
        false,
    );
    defer old_path.put();

    // Cannot rename mount points.
    if (old_path.dentry.parent == null) {
        return Error.Busy;
    }

    // The destination may or may not exist.
    const dst_path: ?Path = resolvePath(
        new_cur,
        new_basename,
        allocator,
        false,
    ) catch |err| switch (err) {
        Error.NotFound => null,
        else => return err,
    };
    defer if (dst_path) |d| d.put();

    if (noreplace and dst_path != null) {
        return Error.AlreadyExists;
    }
    // Renaming onto another name of the same file is a no-op.
    if (dst_path) |d| {
        if (d.dentry.getInode() == old_path.dentry.getInode()) return;
    }

    // Check file type consistency.
    const src_ftype = old_path.dentry.getInode().ftype;
    if (dst_path) |d| {
        const dst_ftype = d.dentry.getInode().ftype;
        if (src_ftype == .directory and dst_ftype != .directory) return Error.NotDirectory;
        if (src_ftype != .directory and dst_ftype == .directory) return Error.NotFile;
        // Replacing an existing directory would require removing it.
        if (dst_ftype == .directory) return Error.Unsupported;
    }

    // A directory cannot be moved into itself or one of its own descendants.
    if (src_ftype == .directory and isAncestorOrSelf(old_path.dentry, new_cur.dentry)) {
        return Error.InvalidArgument;
    }

    // Do the actual rename operation on the filesystem.
    try old_cur.dentry.getInode().rename(
        old_basename,
        old_path.dentry.getInode(),
        new_cur.dentry.getInode(),
        new_basename,
        if (dst_path) |d| d.dentry.getInode() else null,
    );

    // Remove the old and replaced dentry from the cache.
    dcache.remove(old_cur.dentry, old_basename, isCaseInsensitive(old_cur.mount));
    _ = dcache.mayRemove(new_cur.dentry, new_basename, isCaseInsensitive(new_cur.mount));

    const name_copy = try old_path.dentry.allocator.dupe(u8, new_basename);
    old_path.dentry.allocator.free(old_path.dentry.name);
    old_path.dentry.name = name_copy;
    new_cur.dentry.ref();
    const prev_parent = old_path.dentry.parent;
    old_path.dentry.parent = new_cur.dentry;
    if (prev_parent) |p| p.unref();

    dcache.insert(old_path.dentry, isCaseInsensitive(new_cur.mount)).unref();
}

/// Move a directory entry to the specified directory with a new name.
///
/// If the new name already exists, it is replaced atomically.
pub fn rename(oldpath: []const u8, newpath: []const u8, allocator: Allocator) Error!void {
    const old_basename = std.fs.path.basenamePosix(oldpath);
    const new_basename = std.fs.path.basenamePosix(newpath);
    if (old_basename.len == 0) return Error.InvalidArgument;
    if (new_basename.len == 0) return Error.InvalidArgument;

    const old_dir = if (std.fs.path.dirnamePosix(oldpath)) |dirname|
        try resolve(dirname, allocator, true)
    else
        getCwd();
    defer old_dir.put();

    const new_dir = if (std.fs.path.dirnamePosix(newpath)) |dirname|
        try resolve(dirname, allocator, true)
    else
        getCwd();
    defer new_dir.put();

    return renameAt(
        old_dir,
        old_basename,
        new_dir,
        new_basename,
        false,
        allocator,
    );
}

/// Check whether `self` is `candidate` itself or one of its ancestors.
fn isAncestorOrSelf(self: *Dentry, candidate: *Dentry) bool {
    var cur: ?*Dentry = candidate;
    while (cur) |d| : (cur = d.parent) {
        if (d == self) return true;
    } else return false;
}

/// Upper bound on the number of symlinks followed while resolving a single path.
const max_symlink_depth = 40;
/// Upper bound on the length of a symlink target.
const symlink_max_len = 4096;

/// Resolve a file path to a `Path`.
///
/// Symbolic links in non-final components are always followed.
/// The final component is followed only if `follow` is true.
///
/// Caller must call `put()` for the returned path after use.
fn resolvePath(base: Path, s: []const u8, allocator: Allocator, follow: bool) Error!Path {
    return resolvePathImpl(base, s, allocator, follow, 0);
}

fn resolvePathImpl(base: Path, s: []const u8, allocator: Allocator, follow: bool, depth: usize) Error!Path {
    var cur: Path = if (std.fs.path.isAbsolutePosix(s))
        sched.getCurrent().fs.info.getRoot()
    else
        base.get();

    cur = followDown(cur);
    errdefer cur.put();
    const cred = credential();

    var iter = ComponentIterator.init(s);
    while (iter.next()) |c| {
        // Check if the current dentry is a mount point.
        cur = followDown(cur);
        const ci = isCaseInsensitive(cur.mount);

        // Check search permission.
        if (cur.dentry.getInode().ftype != .directory) {
            return Error.NotDirectory;
        }
        try cur.dentry.checkAccess(cred, .xo);

        // Check special directory entries.
        if (std.mem.eql(u8, ".", c.name)) {
            continue;
        }
        if (std.mem.eql(u8, "..", c.name)) {
            cur = follow2dots(cur);
            continue;
        }

        // Resolve this component.
        var next: Path = undefined;
        const cached: ?*Dentry = blk: {
            // Check if the cached dentry is still valid.
            const d = dcache.lookup(cur.dentry, c.name, ci) orelse break :blk null;
            const child = if (d.isNegative()) null else d.getInode();
            if (cur.dentry.getInode().revalidate(c.name, child)) {
                break :blk d;
            }
            // Discard the cache.
            _ = dcache.mayRemove(cur.dentry, c.name, ci);
            d.unref();
            break :blk null;
        };

        if (cached) |d| {
            if (d.isNegative()) {
                d.unref();
                return Error.NotFound;
            } else {
                next = .{ .dentry = d, .mount = cur.mount };
            }
        } else {
            // Look up the child dentry.
            const child = try cur.dentry.getInode().lookup(c.name) orelse {
                // Put a negative dentry into the cache.
                const ndent = insertDentry(
                    cur,
                    c.name,
                    null,
                    allocator,
                ) catch return Error.NotFound;
                ndent.unref();

                return Error.NotFound;
            };

            // Create a new dentry and insert it into the cache.
            // If another thread has cached the same entry, use new one.
            const created = Dentry.create(
                c.name,
                child,
                cur.dentry,
                allocator,
            ) catch |err| {
                child.unref();
                return err;
            };
            defer created.unref();
            next = .{
                .dentry = dcache.insert(created, ci),
                .mount = cur.mount,
            };
        }

        // Follow a symlink.
        const is_last = iter.peekNext() == null;
        if (next.dentry.getInode().ftype == .symlink and (!is_last or follow)) {
            defer next.put();
            const resolved = try followSymlink(
                cur,
                next.dentry,
                allocator,
                depth,
            );
            cur.put();
            cur = resolved;
            continue;
        }

        cur.put();
        cur = next;
    }

    return followDown(cur);
}

/// Step into the mount attached to the path if any.
///
/// Decrements the reference to `path` and returns a new path with reference.
fn followDown(path: Path) Path {
    return mounts.followDown(path);
}

/// Step up to the parent directory, crossing the mount boundary if needed.
///
/// nop if the path is the root of the root filesystem.
/// Decrements the reference to `path` and returns a new path with reference.
fn follow2dots(path: Path) Path {
    var parent = Path{
        .dentry = path.dentry.parent orelse path.dentry,
        .mount = path.mount,
    };
    if (path.mount) |mnt| {
        if (path.dentry == mnt.root) {
            const parent_mnt = mnt.parent orelse return path;
            parent = .{
                .dentry = mnt.mntpoint.parent orelse mnt.mntpoint,
                .mount = parent_mnt,
            };
        }
    }

    // The parent is kept alive only by `path`, so take a reference to it first.
    const ret = parent.get();
    path.put();
    return ret;
}

/// Get the current thread's working directory.
///
/// Caller must call `put()` for the returned path after use.
fn getCwd() Path {
    return sched.getCurrent().fs.info.getCwd();
}

/// Split the given path into its parent directory and final component.
///
/// Caller must call `put()` for the returned directory after use.
fn resolveParent(base: Path, path: []const u8, allocator: Allocator) Error!struct { Path, []const u8 } {
    const basename = std.fs.path.basenamePosix(path);
    const parent = if (std.fs.path.dirnamePosix(path)) |dirname|
        try resolvePath(base, dirname, allocator, true)
    else
        base.get();

    return .{ parent, basename };
}

/// Follow the symbolic link to its target.
fn followSymlink(dir: Path, link: *Dentry, allocator: Allocator, depth: usize) Error!Path {
    if (depth >= max_symlink_depth) {
        return Error.Loop;
    }

    const buf = try allocator.alloc(u8, symlink_max_len);
    defer allocator.free(buf);
    const n = try link.getInode().readlink(buf);

    return resolvePathImpl(
        dir,
        buf[0..n],
        allocator,
        true,
        depth + 1,
    );
}

/// Create a dentry for the newly created inode and put it into the dentry cache.
/// Or insert a negative dentry if the inode is null.
///
/// Takes over the caller's reference to the inode.
/// Returns the cached dentry with a new reference owned by the caller.
///
/// Returns the cached dentry with a new reference owned by the caller.
///
/// If a dentry with the same key already exists, that one is returned and the new dentry is discarded.
fn insertDentry(dir: Path, name: []const u8, inode: ?*Inode, allocator: Allocator) Error!*Dentry {
    const dentry = Dentry.create(
        name,
        inode,
        dir.dentry,
        allocator,
    ) catch |err| {
        if (inode) |i| i.unref();
        return err;
    };
    defer dentry.unref();

    return dcache.insert(dentry, isCaseInsensitive(dir.mount));
}

/// Whether name lookups directly under the given mount should ignore case.
fn isCaseInsensitive(mnt: ?*Mount) bool {
    return if (mnt) |m| m.filesystem.case_insensitive else false;
}

/// Get a copy of the current task's credential.
inline fn credential() Credential {
    return urd.sched.getCurrent().group.getCredential();
}

// =============================================================
// Path resolution
// =============================================================

const ComponentIterator = std.fs.path.ComponentIterator(.posix, u8);

/// dentry cache instance.
var dcache: Dentry.Cache = undefined;
/// Serializes directory-namespace operations.
var glock: Mutex = .{};
/// Mounts of the filesystem tree.
var mounts: Mount.Table = .{};

// =============================================================
// Anonymous filesystems
// =============================================================

/// pipefs instance.
var pipefs: *PipeFs = undefined;

/// timerfs instance.
var timerfs: *TimerFs = undefined;

/// socketfs instance.
var socketfs: *SocketFs = undefined;

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.fs);
const Allocator = std.mem.Allocator;
const common = @import("common");
const block = common.block;
const rtt = common.rtt;
const urd = @import("urthr");
const sched = urd.sched;
const Credential = urd.task.Credential;
const Event = urd.sync.Event;
const Mutex = urd.sync.Mutex;
