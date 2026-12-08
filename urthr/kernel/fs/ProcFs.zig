//! Process Filesystem.
//!
//! Implements `fs.FileSystem`.

const Self = @This();

/// Tree of the process file system.
const root_node: Node = .unnamed(&.{
    .file("meminfo", &meminfo.fops),
    .symlink("self", procself.read),
});

/// Tree under each PID directory.
const pid_node: Node = .unnamed(&.{
    .symlink("exe", pid.readExe),
});

/// Inode number of the root directory.
const root_inum: fs.Inode.Number = 1;

/// Owned allocator for this filesystem.
allocator: Allocator,
/// Root inode of this filesystem.
root_inode: *InodeImpl,

/// Instantiate the process filesystem.
pub fn init(allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .root_inode = undefined,
    };
    self.root_inode = try self.createInode(&root_node, root_inum, null);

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

/// Get the TGID of the PID directory the inode belongs to.
pub fn tgidOf(inode: *fs.Inode) ?Tgid {
    return InodeImpl.from(inode).tgid;
}

// =============================================================
// Tree structure
// =============================================================

/// Function to read the target of a symbolic link.
const ReadlinkFn = *const fn (tgid: ?Tgid, buf: []u8) fs.Error!usize;

/// Process filesystem node descriptor.
const Node = struct {
    /// Node name.
    name: []const u8,
    /// Node kind.
    kind: Kind,

    const Kind = union(enum) {
        /// Regular file backed by file operations.
        file: *const File.Ops,
        /// Symbolic link backed by a readlink function.
        symlink: ReadlinkFn,
        /// Subdirectory holding more nodes.
        dir: []const Node,
    };

    pub fn file(name: []const u8, fops: *const File.Ops) Node {
        return .{ .name = name, .kind = .{ .file = fops } };
    }

    pub fn symlink(name: []const u8, readlink_fn: ReadlinkFn) Node {
        return .{ .name = name, .kind = .{ .symlink = readlink_fn } };
    }

    pub fn dir(name: []const u8, children: []const Node) Node {
        return .{ .name = name, .kind = .{ .dir = children } };
    }

    /// Directory whose name is not determined by the node.
    pub fn unnamed(children: []const Node) Node {
        return .dir("", children);
    }

    pub fn fileType(self: *const Node) fs.FileType {
        return switch (self.kind) {
            .file => .regular,
            .symlink => .symlink,
            .dir => .directory,
        };
    }
};

// =============================================================
// Filesystem vtable
// =============================================================

const fs_vtable = fs.FileSystem.Vtable{};

// =============================================================
// Inode interface
// =============================================================

const InodeImpl = struct {
    /// Common part of inode.
    common: fs.Inode,
    /// Pointer to procfs instance.
    procfs: *Self,
    /// Node this inode represents.
    node: *const Node,
    /// TGID of the PID directory this inode belongs to.
    ///
    /// null if the inode is outside PID directories.
    tgid: ?Tgid,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }
};

const inode_vtable = fs.Inode.Ops{
    .lookup = &iLookup,
    .revalidate = &iRevalidate,
    .deinit = &iDeinit,
    .readlink = &iReadlink,
};

/// Get the inode number of the entry under the directory.
fn childInum(dir: fs.Inode.Number, name: []const u8) fs.Inode.Number {
    return std.hash.Wyhash.hash(dir, name);
}

/// Create an inode for the node.
///
/// Caller owns the returned reference.
fn createInode(self: *Self, node: *const Node, number: fs.Inode.Number, tgid: ?Tgid) fs.Error!*InodeImpl {
    const inode = try self.allocator.create(InodeImpl);
    inode.* = .{
        .common = .{
            .number = number,
            .size = 0,
            .ftype = node.fileType(),
            .iops = inode_vtable,
            .fops = switch (node.kind) {
                .file => |fops| fops.*,
                .symlink => symlink_file_vtable,
                .dir => dir_file_vtable,
            },
        },
        .procfs = self,
        .node = node,
        .tgid = tgid,
    };

    return inode;
}

/// Look up a child inode by its name under the directory.
fn iLookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    if (dir.ftype != .directory) {
        return null;
    }

    const ctx = InodeImpl.from(dir);
    const self = ctx.procfs;
    const inum = childInum(dir.number, name);

    // Search static directory.
    for (ctx.node.kind.dir) |*child| {
        if (std.mem.eql(u8, child.name, name)) {
            const inode = try self.createInode(child, inum, ctx.tgid);
            return &inode.common;
        }
    }

    // Search dynamic directory.
    if (ctx.node == &root_node) {
        const tgid = parseTgid(name) orelse {
            return null;
        };
        if (task.findProcess(tgid) == null) {
            return null;
        }

        const inode = try self.createInode(&pid_node, inum, tgid);
        return &inode.common;
    }

    return null;
}

/// Check if the cached inode is valid for the given name.
///
/// Positive entry of a dead process is invalid.
/// Negative entry of a new process is invalid.
/// Other entries are always valid.
fn iRevalidate(dir: *fs.Inode, name: []const u8, child: ?*fs.Inode) bool {
    if (InodeImpl.from(dir).node != &root_node) {
        return true;
    }
    const tgid = parseTgid(name) orelse {
        return true;
    };
    return (task.findProcess(tgid) != null) == (child != null);
}

/// Parse the name of a PID directory.
///
/// Returns null if the name is not a valid TGID.
fn parseTgid(name: []const u8) ?Tgid {
    if (name.len == 0 or name[0] == '0') {
        return null;
    }
    for (name) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(Tgid, name, 10) catch null;
}

/// Read the target of a symbolic link.
fn iReadlink(inode: *fs.Inode, buf: []u8) fs.Error!usize {
    const ctx = InodeImpl.from(inode);
    return ctx.node.kind.symlink(ctx.tgid, buf);
}

/// Deinitialize the inode and release its resources.
fn iDeinit(inode: *fs.Inode) void {
    const ctx = InodeImpl.from(inode);
    ctx.procfs.allocator.destroy(ctx);
}

// =============================================================
// Directory file vtable
// =============================================================

const dir_file_vtable = File.Ops{
    .open = fDirOpen,
    .iterate = fDirIterate,
    .read = fDirRead,
    .close = fDirClose,
    .poll = fDirPoll,
};

/// Open a directory file.
///
/// No context is needed, so returns undefined.
fn fDirOpen(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    return undefined;
}

/// Iterate over the entries of a directory file.
fn fDirIterate(iter: *File.Iterator, allocator: Allocator) fs.Error!?File.IterResult {
    const dir = iter.file.path.dentry.getInode();
    const node = InodeImpl.from(dir).node;
    const children = node.kind.dir;

    // Get a static child entry.
    if (iter.offset < children.len) {
        const child = &children[iter.offset];
        iter.offset += 1;

        return .{
            .name = try allocator.dupe(u8, child.name),
            .inum = childInum(dir.number, child.name),
            .type = child.fileType(),
        };
    }
    // Only the root directory can have dynamic entries.
    if (node != &root_node) {
        return null;
    }

    // Get a dynamic PID child entry.
    const min = std.math.cast(Tgid, iter.offset - children.len) orelse {
        return null;
    };
    const tgid = task.findNextTgid(min) orelse {
        return null;
    };
    iter.offset = children.len + @as(usize, tgid) + 1;

    const name = try std.fmt.allocPrint(allocator, "{d}", .{tgid});
    return .{
        .name = name,
        .inum = childInum(dir.number, name),
        .type = .directory,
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
// Symbolic link file vtable
// =============================================================

const symlink_file_vtable = File.Ops{
    .open = fLinkOpen,
    .iterate = fLinkIterate,
    .read = fLinkRead,
    .close = fLinkClose,
    .poll = fLinkPoll,
};

/// No context is needed, so returns undefined.
fn fLinkOpen(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    return undefined;
}

/// Symbolic link does not support iteration.
fn fLinkIterate(_: *File.Iterator, _: Allocator) fs.Error!?File.IterResult {
    return fs.Error.NotDirectory;
}

/// Symbolic link does not support read operation.
fn fLinkRead(_: *File, _: []u8, _: usize) fs.Error!usize {
    return fs.Error.InvalidArgument;
}

/// Symbolic link does not have any resources to release.
fn fLinkClose(_: *anyopaque, _: Allocator) void {}

/// Polling a symbolic link always returns no events.
fn fLinkPoll(_: *File) fs.Error!fs.PollResult {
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
const task = urd.task;
const Tgid = task.thread.Tgid;
const meminfo = @import("procfs/meminfo.zig");
const pid = @import("procfs/pid.zig");
const procself = @import("procfs/self.zig");
