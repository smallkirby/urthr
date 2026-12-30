//! In-memory filesystem.
//!
//! File data is held page by page in each inode.
//! Missing pages are read as zeros.
//!
//! Implements `fs.FileSystem`.

const Self = @This();

/// Default upper limit of the total bytes of file data.
pub const default_max_bytes = 64 * units.mib;

/// Options to instantiate the filesystem.
pub const Options = struct {
    /// Upper limit of the total bytes of file data.
    max_bytes: usize = default_max_bytes,
    /// Mode of the root directory.
    mode: fs.FileMode = .{},
    /// Owner user ID of the root directory.
    uid: u32 = 0,
    /// Owner group ID of the root directory.
    gid: u32 = 0,
};

/// Root inode of this filesystem.
root_inode: *InodeImpl,
/// Inode number to be assigned to the next inode.
next_inum: fs.Inode.Number = 1,
/// Upper limit of the total bytes of file data.
max_bytes: usize,
/// Total bytes of allocated file data.
used_bytes: std.atomic.Value(usize) = .init(0),

/// Owned allocator for this filesystem.
allocator: Allocator,
/// Lock protecting the whole filesystem.
lock: Mutex = .{},

/// Instantiate the filesystem.
pub fn init(allocator: Allocator, options: Options) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .root_inode = undefined,
        .max_bytes = options.max_bytes,
    };
    self.root_inode = try self.newInode(.{
        .directory = .{},
    }, options.mode);
    self.root_inode.common.uid = options.uid;
    self.root_inode.common.gid = options.gid;

    return self;
}

/// Get the filesystem interface.
pub fn filesystem(self: *Self) fs.FileSystem {
    return .{
        .ptr = self,
        .vtable = &fs_vtable,
        .root = &self.root_inode.common,
    };
}

// =============================================================
// Filesystem vtable
// =============================================================

const fs_vtable = fs.FileSystem.Vtable{
    .statfs = &fsStatfs,
};

/// statfs implementation.
fn fsStatfs(ctx: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    const self: *const Self = @ptrCast(@alignCast(ctx));
    const used = self.used_bytes.load(.monotonic);

    return .{
        .fs_type = .tmpfs,
        .block_size = page_size,
        .blocks = self.max_bytes / page_size,
        .blocks_free = (self.max_bytes - used) / page_size,
    };
}

// =============================================================
// Inode Interface
// =============================================================

/// One 4KiB page instance.
const Page = [page_size]u8;

/// Directory entry.
///
/// Associates a name of file within a directory with an inode.
const DirEntry = struct {
    /// Name of the directory entry.
    name: []const u8,
    /// Inode associated with this entry.
    inode: *InodeImpl,
    /// Monotonically increasing sequence number in the directory.
    seq: usize,
};

/// Type-specific content of an inode.
const Content = union(enum) {
    /// File data pages. A null page is a hole.
    regular: std.ArrayList(?*Page),
    /// Directory holding children.
    directory: Dir,
    /// Target path of the symbolic link.
    symlink: []const u8,
    /// Socket node. Holds no data.
    socket,
};

/// Content of a directory.
const Dir = struct {
    /// Entries in this directory.
    entries: std.ArrayList(DirEntry) = .empty,
    /// Sequence number to be assigned to the next entry.
    next_seq: usize = 0,

    /// Find the index of the entry named `name`.
    fn find(self: *const Dir, name: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return i;
        } else return null;
    }
};

/// tmpfs specific inode implementation.
const InodeImpl = struct {
    /// Common part of inode.
    common: fs.Inode,
    /// Pointer to the filesystem.
    tmpfs: *Self,
    /// Type-specific content.
    content: Content,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }

    /// Get the page at `idx`, allocating it if it is a hole.
    fn getOrAllocPage(self: *InodeImpl, idx: usize) fs.Error!*Page {
        const tmpfs = self.tmpfs;
        if (idx < self.pages().items.len) {
            if (self.pages().items[idx]) |p| return p;
        } else {
            try self.pages().appendNTimes(tmpfs.allocator, null, idx + 1 - self.pages().items.len);
        }

        if (tmpfs.used_bytes.load(.monotonic) + page_size > tmpfs.max_bytes) {
            return fs.Error.NoSpace;
        }

        const page = try tmpfs.allocator.create(Page);
        @memset(page, 0);
        self.pages().items[idx] = page;
        _ = tmpfs.used_bytes.fetchAdd(page_size, .monotonic);
        return page;
    }

    /// Free all pages at and after `idx`.
    fn freePagesFrom(self: *InodeImpl, idx: usize) void {
        const tmpfs = self.tmpfs;
        if (idx >= self.pages().items.len) {
            return;
        }
        for (self.pages().items[idx..]) |p| {
            const page = p orelse continue;
            tmpfs.allocator.destroy(page);
            _ = tmpfs.used_bytes.fetchSub(page_size, .monotonic);
        }
        self.pages().shrinkRetainingCapacity(idx);
    }

    /// Get the content of this directory.
    inline fn dir(self: *InodeImpl) *Dir {
        return &self.content.directory;
    }

    /// Get the pages of this regular file.
    inline fn pages(self: *InodeImpl) *std.ArrayList(?*Page) {
        return &self.content.regular;
    }
};

/// Allocate a new inode that is not linked to any directory.
///
/// Caller owns the reference to the returned inode.
fn newInode(self: *Self, content: Content, mode: fs.FileMode) fs.Error!*InodeImpl {
    const ftype: fs.FileType = switch (content) {
        .regular => .regular,
        .directory => .directory,
        .symlink => .symlink,
        .socket => .socket,
    };

    const inode = try self.allocator.create(InodeImpl);
    inode.* = .{
        .common = .{
            .number = self.next_inum,
            .size = 0,
            .ftype = ftype,
            .mode = mode,
            .iops = inode_vtable,
            .fops = file_vtable,
        },
        .tmpfs = self,
        .content = content,
    };
    self.next_inum += 1;

    return inode;
}

/// Attach the file `inode` to the directory as `name`.
///
/// Consumes one reference of `inode`.
/// The name string is duplicated.
fn attach(parent: *InodeImpl, name: []const u8, inode: *InodeImpl) fs.Error!void {
    const allocator = parent.tmpfs.allocator;
    const dir = parent.dir();
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);

    try dir.entries.append(allocator, .{
        .name = name_copy,
        .inode = inode,
        .seq = dir.next_seq,
    });
    dir.next_seq += 1;
}

/// inode operations.
const inode_vtable = fs.Inode.Ops{
    .lookup = &ilookup,
    .create = &icreate,
    .unlink = &iunlink,
    .symlink = &isymlink,
    .readlink = &ireadlink,
    .rename = &irename,
    .rmdir = &irmdir,
    .deinit = &ideinit,
};

/// Create a new inode within the given directory.
fn icreate(dir: *fs.Inode, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, _: Allocator) fs.Error!*fs.Inode {
    rtt.expectEqual(.directory, dir.ftype);

    const dctx = InodeImpl.from(dir);
    const self = dctx.tmpfs;
    self.lock.lock();
    defer self.lock.unlock();

    const content: Content = switch (ftype) {
        .regular => .{ .regular = .empty },
        .directory => .{ .directory = .{} },
        .socket => .socket,
        else => return fs.Error.Unsupported,
    };
    const inode = try self.newInode(content, mode);
    errdefer self.allocator.destroy(inode);
    try attach(dctx, name, inode);

    inode.common.ref(); // +1 for the parent directory
    return &inode.common;
}

/// symlink implementation.
fn isymlink(dir: *fs.Inode, name: []const u8, target: []const u8, _: Allocator) fs.Error!*fs.Inode {
    rtt.expectEqual(.directory, dir.ftype);

    const dctx = InodeImpl.from(dir);
    const self = dctx.tmpfs;
    self.lock.lock();
    defer self.lock.unlock();

    const target_copy = try self.allocator.dupe(u8, target);
    errdefer self.allocator.free(target_copy);

    const inode = try self.newInode(.{
        .symlink = target_copy,
    }, .{});
    errdefer self.allocator.destroy(inode);

    inode.common.size = target.len;
    try attach(dctx, name, inode);

    inode.common.ref(); // +1 for the parent directory
    return &inode.common;
}

/// readlink implementation.
fn ireadlink(inode: *fs.Inode, buf: []u8) fs.Error!usize {
    const ctx = InodeImpl.from(inode);
    const target = switch (ctx.content) {
        .symlink => |t| t,
        else => return fs.Error.InvalidArgument,
    };

    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return n;
}

/// Lookup an inode by its name in the given directory.
///
/// Caller owns the reference to the returned inode.
fn ilookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    const dctx = InodeImpl.from(dir);
    dctx.tmpfs.lock.lock();
    defer dctx.tmpfs.lock.unlock();

    const idx = dctx.dir().find(name) orelse return null;
    const inode = dctx.dir().entries.items[idx].inode;
    inode.common.ref(); // +1 for the caller
    return &inode.common;
}

/// unlink implementation.
fn iunlink(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    const dctx = InodeImpl.from(dir);
    dctx.tmpfs.lock.lock();
    defer dctx.tmpfs.lock.unlock();

    const idx = dctx.dir().find(dchild.name) orelse {
        return fs.Error.NotFound;
    };
    const ent = dctx.dir().entries.orderedRemove(idx);
    dctx.tmpfs.allocator.free(ent.name);
    ent.inode.common.unref();
}

/// rmdir implementation.
fn irmdir(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    return iunlink(dir, dchild);
}

/// rename implementation.
fn irename(dir: *fs.Inode, old_name: []const u8, child: *fs.Inode, new_dir: *fs.Inode, new_name: []const u8, replaced: ?*fs.Inode) fs.Error!void {
    const src = InodeImpl.from(dir);
    const dst = InodeImpl.from(new_dir);
    const self = src.tmpfs;
    self.lock.lock();
    defer self.lock.unlock();

    const src_idx = src.dir().find(old_name) orelse {
        return fs.Error.NotFound;
    };
    rtt.expectEqual(InodeImpl.from(child), src.dir().entries.items[src_idx].inode);

    const name_copy = try self.allocator.dupe(u8, new_name);
    errdefer self.allocator.free(name_copy);
    try dst.dir().entries.ensureUnusedCapacity(self.allocator, 1);

    // Remove the destination.
    if (replaced) |r| {
        const idx = dst.dir().find(new_name) orelse {
            return fs.Error.NotFound;
        };
        rtt.expectEqual(InodeImpl.from(r), dst.dir().entries.items[idx].inode);

        const ent = dst.dir().entries.orderedRemove(idx);
        self.allocator.free(ent.name);
        ent.inode.common.unref();
    }

    // Remove the old entry from the source directory.
    const rmidx = if (replaced != null and src == dst)
        src.dir().find(old_name).? // index has changed by removal of destination
    else
        src_idx;
    const old = src.dir().entries.orderedRemove(rmidx);
    self.allocator.free(old.name);

    // Add the old entry to the destination directory.
    dst.dir().entries.appendAssumeCapacity(.{
        .name = name_copy,
        .inode = old.inode,
        .seq = dst.dir().next_seq,
    });
    dst.dir().next_seq += 1;
}

/// Deinitialize an inode and release associated resources.
fn ideinit(inode: *fs.Inode) void {
    const ctx = InodeImpl.from(inode);
    const self = ctx.tmpfs;

    switch (ctx.content) {
        .regular => |*pages| {
            ctx.freePagesFrom(0);
            pages.deinit(self.allocator);
        },
        .directory => |*d| {
            rtt.expectEqual(0, d.entries.items.len);
            d.entries.deinit(self.allocator);
        },
        .symlink => |target| {
            self.allocator.free(target);
        },
        .socket => {},
    }
    self.allocator.destroy(ctx);
}

// =============================================================
// File vtable
// =============================================================

const file_vtable = fs.File.Ops{
    .open = fopen,
    .iterate = fiterate,
    .read = fread,
    .write = fwrite,
    .truncate = ftruncate,
    .close = fclose,
    .poll = fpoll,
};

/// tmpfs specific file implementation.
const FileImpl = struct {
    inode: *InodeImpl,
};

/// open implementation.
fn fopen(inode: *fs.Inode, allocator: Allocator) fs.Error!*anyopaque {
    const file = try allocator.create(FileImpl);
    file.* = .{ .inode = .from(inode) };
    return @ptrCast(file);
}

/// iterate implementation.
fn fiterate(iter: *fs.File.Iterator, allocator: Allocator) fs.Error!?fs.File.IterResult {
    const ctx: *FileImpl = @ptrCast(@alignCast(iter.file.ctx));
    const dir = ctx.inode;
    dir.tmpfs.lock.lock();
    defer dir.tmpfs.lock.unlock();

    // Entries are sorted by `seq`.
    const ent = for (dir.dir().entries.items) |e| {
        if (e.seq >= iter.offset) break e;
    } else return null;

    const name = try allocator.dupe(u8, ent.name);
    iter.offset = ent.seq + 1;
    return .{
        .name = name,
        .inum = ent.inode.common.number,
        .type = ent.inode.common.ftype,
    };
}

/// read implementation.
fn fread(file: *fs.File, buf: []u8, pos: usize) fs.Error!usize {
    const ctx: *FileImpl = @ptrCast(@alignCast(file.ctx));
    const inode = ctx.inode;
    inode.tmpfs.lock.lock();
    defer inode.tmpfs.lock.unlock();

    if (inode.common.ftype != .regular) {
        return fs.Error.NotFile;
    }
    if (pos >= inode.common.size) {
        return 0;
    }

    const n = @min(buf.len, inode.common.size - pos);
    var done: usize = 0;
    while (done < n) {
        const cur = pos + done;
        const idx = cur / page_size;
        const off = cur % page_size;
        const len = @min(n - done, page_size - off);

        const page = if (idx < inode.pages().items.len) inode.pages().items[idx] else null;
        if (page) |p| {
            @memcpy(buf[done..][0..len], p[off..][0..len]);
        } else {
            @memset(buf[done..][0..len], 0);
        }
        done += len;
    }
    return n;
}

/// write implementation.
fn fwrite(file: *fs.File, buf: []const u8, pos: usize) fs.Error!usize {
    const ctx: *FileImpl = @ptrCast(@alignCast(file.ctx));
    const inode = ctx.inode;
    inode.tmpfs.lock.lock();
    defer inode.tmpfs.lock.unlock();

    if (inode.common.ftype != .regular) {
        return fs.Error.NotFile;
    }
    if (buf.len == 0) {
        return 0;
    }

    const end = std.math.add(usize, pos, buf.len) catch {
        return fs.Error.InvalidArgument;
    };
    if (end > inode.tmpfs.max_bytes) {
        return fs.Error.NoSpace;
    }

    var done: usize = 0;
    while (done < buf.len) {
        const cur = pos + done;
        const idx = cur / page_size;
        const off = cur % page_size;
        const len = @min(buf.len - done, page_size - off);

        const page = inode.getOrAllocPage(idx) catch |err| {
            if (done == 0) return err else break;
        };
        @memcpy(page[off..][0..len], buf[done..][0..len]);
        done += len;
    }
    inode.common.size = @max(inode.common.size, pos + done);

    return done;
}

/// truncate implementation.
fn ftruncate(file: *fs.File, new_size: usize) fs.Error!void {
    const ctx: *FileImpl = @ptrCast(@alignCast(file.ctx));
    const inode = ctx.inode;
    inode.tmpfs.lock.lock();
    defer inode.tmpfs.lock.unlock();

    if (inode.common.ftype != .regular) {
        return fs.Error.NotFile;
    }
    if (new_size > inode.tmpfs.max_bytes) {
        return fs.Error.NoSpace;
    }

    if (new_size < inode.common.size) {
        // Release whole pages beyond the new size.
        const idx_drop = @divCeil(new_size, page_size);
        inode.freePagesFrom(idx_drop);

        // Zero clear the remaining part of the last page.
        const idx = new_size / page_size;
        const off = new_size % page_size;
        if (off != 0 and idx < inode.pages().items.len) {
            if (inode.pages().items[idx]) |p| {
                @memset(p[off..], 0);
            }
        }
    } else {
        // No operation needed when the file is being grown,
        // since non-existing pages are implicitly read as zero.
    }
    inode.common.size = new_size;
}

/// close implementation.
fn fclose(ctx: *anyopaque, allocator: Allocator) void {
    const file: *FileImpl = @ptrCast(@alignCast(ctx));
    allocator.destroy(file);
}

/// poll implementation.
fn fpoll(file: *fs.File) fs.Error!fs.PollResult {
    return switch (file.getType()) {
        .regular => .{ .events = .{
            .in = true,
            .out = true,
        } },
        .directory, .symlink => .{ .events = .none },
        .socket, .fifo => unreachable,
    };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const units = common.units;
const urd = @import("urthr");
const fs = urd.fs;
const Mutex = urd.sync.Mutex;
const page_size = urd.mem.page_size;
