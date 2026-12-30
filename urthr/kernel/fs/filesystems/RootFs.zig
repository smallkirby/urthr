//! In-memory root filesystem.
//!
//! Implements `fs.FileSystem`.

const Self = @This();

/// Owned allocator for this filesystem.
allocator: Allocator,
/// Root inode of this filesystem.
root_inode: *InodeImpl,
/// Number of inodes created so far.
inode_count: usize = 0,

/// Maximum number of entries that can be created in a single directory.
const max_entries = 8;

/// Instantiate the root filesystem.
pub fn init(allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    const root = try allocator.create(InodeImpl);
    errdefer allocator.destroy(root);
    root.* = .{
        .common = .{
            .number = 1,
            .size = 0,
            .ftype = .directory,
            .iops = inode_vtable,
            .fops = file_vtable,
        },
        .rootfs = self,
    };

    self.* = .{
        .allocator = allocator,
        .root_inode = root,
        .inode_count = 1,
    };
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
fn fsStatfs(_: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    return .{ .fs_type = .rootfs };
}

const DirEntry = struct {
    /// Name of the directory entry.
    name: []const u8,
    /// Inode associated with this entry.
    inode: *InodeImpl,
};

// =============================================================
// Inode Interface
// =============================================================

const inode_vtable = fs.Inode.Ops{
    .lookup = &ilookup,
    .create = &icreate,
    .symlink = &isymlink,
    .readlink = &ireadlink,
    .deinit = &ideinit,
};

/// rootfs specific inode implementation.
pub const InodeImpl = struct {
    /// Common part of inode.
    common: fs.Inode,
    /// Pointer to the rootfs.
    rootfs: *Self,
    /// Target path this inode points to if this is a symlink.
    symlink_target: ?[]const u8 = null,
    /// Entries created in this directory.
    entries: [max_entries]?DirEntry = @splat(null),
    /// The number of entries currently created in this directory.
    entry_count: usize = 0,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }
};

/// create implementation.
fn icreate(dir: *fs.Inode, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, allocator: Allocator) fs.Error!*fs.Inode {
    const ctx = InodeImpl.from(dir);
    const self = ctx.rootfs;

    rtt.expectEqual(.directory, dir.ftype);
    if (ftype == .socket or ftype == .fifo) return fs.Error.Unsupported;
    if (ctx.entry_count >= max_entries) return fs.Error.NoSpace;

    const inode = try allocator.create(InodeImpl);
    errdefer allocator.destroy(inode);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);

    self.inode_count += 1;
    inode.* = .{
        .common = .{
            .number = self.inode_count,
            .size = 0,
            .ftype = ftype,
            .mode = mode,
            .iops = inode_vtable,
            .fops = file_vtable,
        },
        .rootfs = self,
    };

    ctx.entries[ctx.entry_count] = .{
        .name = name_copy,
        .inode = inode,
    };
    ctx.entry_count += 1;

    return &inode.common;
}

/// symlink implementation.
fn isymlink(dir: *fs.Inode, name: []const u8, target: []const u8, allocator: Allocator) fs.Error!*fs.Inode {
    const ctx = InodeImpl.from(dir);
    const self = ctx.rootfs;

    rtt.expectEqual(.directory, dir.ftype);
    if (ctx.entry_count >= max_entries) return fs.Error.NoSpace;

    const inode = try allocator.create(InodeImpl);
    errdefer allocator.destroy(inode);
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const target_copy = try allocator.dupe(u8, target);
    errdefer allocator.free(target_copy);

    self.inode_count += 1;
    inode.* = .{
        .common = .{
            .number = self.inode_count,
            .size = target_copy.len,
            .ftype = .symlink,
            .iops = inode_vtable,
            .fops = file_vtable,
        },
        .rootfs = self,
        .symlink_target = target_copy,
    };

    ctx.entries[ctx.entry_count] = .{
        .name = name_copy,
        .inode = inode,
    };
    ctx.entry_count += 1;

    return &inode.common;
}

/// readlink implementation.
fn ireadlink(inode: *fs.Inode, buf: []u8) fs.Error!usize {
    const ctx = InodeImpl.from(inode);
    const target = ctx.symlink_target orelse return fs.Error.InvalidArgument;

    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return n;
}

/// Lookup an inode by its name in the given directory.
fn ilookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    const ctx = InodeImpl.from(dir);

    for (ctx.entries[0..ctx.entry_count]) |entry| {
        const e = entry orelse continue;
        if (std.mem.eql(u8, e.name, name)) {
            e.inode.common.ref();
            return &e.inode.common;
        }
    } else return null;
}

/// Deinitialize an inode and release associated resources.
fn ideinit(inode: *fs.Inode) void {
    const ctx = InodeImpl.from(inode);
    if (ctx.symlink_target) |link| {
        ctx.rootfs.allocator.free(link);
    }
    ctx.rootfs.allocator.destroy(ctx);
}

// =============================================================
// File vtable
// =============================================================

const file_vtable = fs.File.Ops{
    .open = fopen,
    .iterate = fiterate,
    .read = fread,
    .close = fclose,
    .poll = fpoll,
};

/// rootfs specific file implementation.
const FileImpl = struct {
    inode: *InodeImpl,
};

fn fopen(inode: *fs.Inode, allocator: Allocator) fs.Error!*anyopaque {
    const file = try allocator.create(FileImpl);
    file.* = .{ .inode = InodeImpl.from(inode) };
    return @ptrCast(file);
}

fn fiterate(iter: *fs.File.Iterator, allocator: Allocator) fs.Error!?fs.File.IterResult {
    const ctx: *FileImpl = @ptrCast(@alignCast(iter.file.ctx));
    const dir = ctx.inode;

    if (iter.offset >= dir.entry_count) return null;

    const e = dir.entries[iter.offset] orelse return null;
    iter.offset += 1;
    return .{
        .name = try allocator.dupe(u8, e.name),
        .inum = e.inode.common.number,
        .type = e.inode.common.ftype,
    };
}

fn fread(_: *fs.File, _: []u8, _: usize) fs.Error!usize {
    return fs.Error.NotFile;
}

fn fclose(ctx: *anyopaque, allocator: Allocator) void {
    const file: *FileImpl = @ptrCast(@alignCast(ctx));
    allocator.destroy(file);
}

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
const urd = @import("urthr");
const fs = urd.fs;
