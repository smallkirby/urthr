//! PTS filesystem.
//!
//! Implements `fs.FileSystem`.

const Self = @This();

/// Inode number of the root directory.
const root_inum: fs.Inode.Number = 1;
/// Inode number of the slave of PTY `N` is `N + slave_inum_base`.
const slave_inum_base: fs.Inode.Number = 2;

/// Permission of the root directory.
const root_mode: fs.FileMode = .{
    .user = .rwx,
    .group = .rx,
    .other = .rx,
};
/// Permission of slaves.
const slave_mode: fs.FileMode = .{
    .user = .rw,
    .group = .wo,
    .other = .none,
};

/// Owned allocator for this filesystem.
allocator: Allocator,
/// Root inode of this filesystem.
root_inode: *InodeImpl,

/// Instantiate the PTY slave filesystem.
pub fn init(allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .root_inode = undefined,
    };
    self.root_inode = try self.createInode(null);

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

/// Get the number of the PTY the inode represents.
///
/// Returns null if the inode is the root directory.
pub fn indexOf(inode: *fs.Inode) ?u32 {
    return InodeImpl.from(inode).index;
}

// =============================================================
// Filesystem vtable
// =============================================================

const fs_vtable = fs.FileSystem.Vtable{
    .statfs = &fsStatfs,
};

/// statfs implementation.
fn fsStatfs(_: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    return .{ .fs_type = .devpts };
}

// =============================================================
// Inode vtable
// =============================================================

const InodeImpl = struct {
    /// Common part of inode.
    common: fs.Inode,
    /// Pointer to the filesystem instance.
    devpts: *Self,
    /// Number of the PTY this inode represents.
    ///
    /// null if the inode is the root directory.
    index: ?u32,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }

    /// Check if the inode represents the devpts root directory.
    pub fn isRoot(self: *InodeImpl) bool {
        return self.index == null;
    }

    /// Check if the inode represents a PTY slave.
    pub fn isSlave(self: *InodeImpl) bool {
        return self.index != null;
    }
};

const inode_vtable = fs.Inode.Ops{
    .lookup = &iLookup,
    .revalidate = &iRevalidate,
    .deinit = &iDeinit,
};

/// Create an inode of the root directory or a PTY slave.
///
/// Caller owns the returned reference.
fn createInode(self: *Self, index: ?u32) fs.Error!*InodeImpl {
    const inode = try self.allocator.create(InodeImpl);
    inode.* = .{
        .common = .{
            .number = if (index) |i| slave_inum_base + i else root_inum,
            .size = 0,
            .ftype = if (index != null) .regular else .directory,
            .mode = if (index != null) slave_mode else root_mode,
            .iops = inode_vtable,
            .fops = if (index != null) pty.slave_fops else dir_file_vtable,
        },
        .devpts = self,
        .index = index,
    };

    return inode;
}

/// Look up the slave of the PTY by its number.
fn iLookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    const ctx = InodeImpl.from(dir);
    if (ctx.isSlave()) {
        return null;
    }

    const index = parseIndex(name) orelse {
        return null;
    };
    if (!pty.exists(index)) {
        return null;
    }

    const inode = try ctx.devpts.createInode(index);
    return &inode.common;
}

/// Check if the cached inode is valid for the given name.
///
/// Positive entry of a PTY that does not exist anymore is invalid.
/// Negative entry of a PTY that is newly created is invalid.
fn iRevalidate(_: *fs.Inode, name: []const u8, child: ?*fs.Inode) bool {
    const index = parseIndex(name) orelse {
        return true;
    };
    return pty.exists(index) == (child != null);
}

/// Deinitialize the inode and release its resources.
fn iDeinit(inode: *fs.Inode) void {
    const ctx = InodeImpl.from(inode);
    ctx.devpts.allocator.destroy(ctx);
}

/// Parse the name of a slave.
///
/// Returns null if the name is not a valid PTY number.
fn parseIndex(name: []const u8) ?u32 {
    if (name.len == 0 or (name.len > 1 and name[0] == '0')) {
        return null;
    }
    for (name) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u32, name, 10) catch null;
}

// =============================================================
// Root directory file vtable
// =============================================================

const dir_file_vtable = File.Ops{
    .open = fDirOpen,
    .iterate = fDirIterate,
    .read = fDirRead,
    .close = fDirClose,
    .poll = fDirPoll,
};

/// No context is needed, so returns undefined.
fn fDirOpen(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    return undefined;
}

/// Iterate over the slaves of existing PTYs.
fn fDirIterate(iter: *File.Iterator, allocator: Allocator) fs.Error!?File.IterResult {
    const min = std.math.cast(u32, iter.offset) orelse {
        return null;
    };
    const index = pty.nextIndex(min) orelse {
        return null;
    };
    iter.offset = @as(usize, index) + 1;

    return .{
        .name = try std.fmt.allocPrint(allocator, "{d}", .{index}),
        .inum = slave_inum_base + index,
        .type = .regular,
    };
}

/// Directory does not support read operation.
fn fDirRead(_: *File, _: []u8, _: usize) fs.Error!usize {
    return fs.Error.NotFile;
}

/// Directory does not have any resources to release.
fn fDirClose(_: *anyopaque, _: Allocator) void {}

/// Polling a directory always returns no events.
fn fDirPoll(_: *File) fs.Error!fs.PollResult {
    return .{ .events = .none };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const fs = urd.fs;
const File = fs.File;
const pty = urd.dev.pty;
