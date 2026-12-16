//! Process Filesystem.
//!
//! Implements `fs.FileSystem`.

const Self = @This();

/// Tree of the process file system.
const root_node: Node = .dyndir("", &.{
    @import("procfs/loadavg.zig").node,
    @import("procfs/meminfo.zig").node,
    @import("procfs/mounts.zig").node,
    @import("procfs/self.zig").node,
    @import("procfs/stat.zig").node,
    @import("procfs/uptime.zig").node,
}, .{
    .child = &@import("procfs/pid.zig").node,
    .next = dPidNext,
    .scope = dPidScope,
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
    self.root_inode = try self.createInode(&root_node, root_inum, .root);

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
    return InodeImpl.from(inode).scope.tgid();
}

/// Position of an inode in the tree.
pub const Scope = union(enum) {
    /// Root directory of procfs.
    root,
    /// /proc/<pid> entries, other than /proc/<pid>/fd/N.
    pid: Tgid,
    /// /proc/<pid>/fd/N entries.
    fd: Fd,

    pub const Fd = struct {
        /// TGID of the process.
        tgid: Tgid,
        /// File descriptor number.
        fd: usize,
    };

    /// Get the TGID of the PID directory the scope belongs to.
    pub fn tgid(self: Scope) ?Tgid {
        return switch (self) {
            .root => null,
            .pid => |t| t,
            .fd => |f| f.tgid,
        };
    }
};

// =============================================================
// Tree structure
// =============================================================

/// Function to read the target of a symbolic link.
const ReadlinkFn = *const fn (scope: Scope, buf: []u8) fs.Error!usize;

/// Process filesystem node descriptor.
pub const Node = struct {
    /// Node name.
    name: []const u8,
    /// Node kind.
    kind: Kind,

    const Kind = union(enum) {
        /// Regular file backed by file operations.
        file: *const File.Ops,
        /// Symbolic link backed by a readlink function.
        symlink: ReadlinkFn,
        /// Directory holding more nodes.
        dir: Dir,
    };

    /// Directory node.
    const Dir = struct {
        /// Statically defined children.
        children: []const Node,
        /// Dynamically generated children.
        dynamic: ?Dynamic = null,
    };

    /// Entries of a directory that are generated at runtime.
    const Dynamic = struct {
        /// Node of each entry.
        child: *const Node,
        /// Find the smallest key of the existing entries where key >= `min`.
        next: *const fn (parent: Scope, min: usize) ?usize,
        /// Get the scope of the entry with the key.
        scope: *const fn (parent: Scope, key: usize) Scope,
    };

    /// Constructor for a regular file node.
    pub fn file(name: []const u8, fops: *const File.Ops) Node {
        return .{ .name = name, .kind = .{ .file = fops } };
    }
    /// Constructor for a symbolic link node.
    pub fn symlink(name: []const u8, readlink_fn: ReadlinkFn) Node {
        return .{ .name = name, .kind = .{ .symlink = readlink_fn } };
    }
    /// Constructor for a static-only directory node.
    pub fn dir(name: []const u8, children: []const Node) Node {
        return .{ .name = name, .kind = .{ .dir = .{ .children = children } } };
    }
    /// Constructor for a dynamic directory node.
    pub fn dyndir(name: []const u8, children: []const Node, dynamic: Dynamic) Node {
        return .{ .name = name, .kind = .{ .dir = .{ .children = children, .dynamic = dynamic } } };
    }
    /// Constructor for an unnamed static-only directory node.
    pub fn unnamed(children: []const Node) Node {
        return .dir("", children);
    }

    /// Get a file type of the node.
    pub fn fileType(self: *const Node) fs.FileType {
        return switch (self.kind) {
            .file => .regular,
            .symlink => .symlink,
            .dir => .directory,
        };
    }

    /// Get the static children of the node.
    pub fn staticChildren(self: *const Node) []const Node {
        return switch (self.kind) {
            .dir => |d| d.children,
            else => &.{},
        };
    }
    /// Get the dynamic entries of the directory node.
    pub fn dynamicChildren(self: *const Node) ?Dynamic {
        return switch (self.kind) {
            .dir => |d| d.dynamic,
            else => null,
        };
    }
};

// =============================================================
// vtable implementation for dynamic PID entries under /proc

/// Find the smallest TGID of live processes where TGID >= `min`.
fn dPidNext(_: Scope, min: usize) ?usize {
    const tgid = std.math.cast(Tgid, min) orelse {
        return null;
    };
    const found = task.findNextTgid(tgid) orelse {
        return null;
    };
    return found;
}

/// Get the scope of the PID directory.
fn dPidScope(_: Scope, key: usize) Scope {
    return .{ .pid = @intCast(key) };
}

// =============================================================
// Filesystem vtable
// =============================================================

const fs_vtable = fs.FileSystem.Vtable{
    .statfs = &fsStatfs,
};

/// statfs implementation.
fn fsStatfs(_: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    return .{ .fs_type = .procfs };
}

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
    /// Position of this inode in the tree.
    scope: Scope,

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
fn createInode(self: *Self, node: *const Node, number: fs.Inode.Number, scope: Scope) fs.Error!*InodeImpl {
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
        .scope = scope,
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
    for (ctx.node.staticChildren()) |*child| {
        if (std.mem.eql(u8, child.name, name)) {
            const inode = try self.createInode(child, inum, ctx.scope);
            return &inode.common;
        }
    }

    // Search dynamic directory.
    const dynamic = ctx.node.dynamicChildren() orelse {
        return null;
    };
    const key = parseKey(name) orelse {
        return null;
    };
    if (dynamic.next(ctx.scope, key) != key) {
        return null;
    }

    const scope = dynamic.scope(ctx.scope, key);
    const inode = try self.createInode(dynamic.child, inum, scope);
    return &inode.common;
}

/// Check if the cached inode is valid for the given name.
///
/// Positive entry of a dynamic entry that does not exist anymore is invalid.
/// Negative entry of a dynamic entry that is newly created is invalid.
/// Other entries are always valid.
fn iRevalidate(dir: *fs.Inode, name: []const u8, child: ?*fs.Inode) bool {
    const ctx = InodeImpl.from(dir);
    const dynamic = ctx.node.dynamicChildren() orelse {
        return true;
    };
    const key = parseKey(name) orelse {
        return true;
    };
    return (dynamic.next(ctx.scope, key) == key) == (child != null);
}

/// Read the target of a symbolic link.
fn iReadlink(inode: *fs.Inode, buf: []u8) fs.Error!usize {
    const ctx = InodeImpl.from(inode);
    return ctx.node.kind.symlink(ctx.scope, buf);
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
    const ctx = InodeImpl.from(dir);
    const node = ctx.node;

    // Get a static child entry.
    const children = node.staticChildren();
    if (iter.offset < children.len) {
        const child = &children[iter.offset];
        iter.offset += 1;

        return .{
            .name = try allocator.dupe(u8, child.name),
            .inum = childInum(dir.number, child.name),
            .type = child.fileType(),
        };
    }

    // Get a dynamic child entry.
    const dynamic = node.dynamicChildren() orelse {
        return null;
    };
    const key = dynamic.next(ctx.scope, iter.offset - children.len) orelse {
        return null;
    };
    iter.offset = children.len + key + 1;

    const name = try std.fmt.allocPrint(allocator, "{d}", .{key});
    return .{
        .name = name,
        .inum = childInum(dir.number, name),
        .type = dynamic.child.fileType(),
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
// Helpers
// =============================================================

/// Parse the name of a dynamic entry.
///
/// Returns null if the name is not a number without leading zeros.
fn parseKey(name: []const u8) ?usize {
    if (name.len == 0 or (name.len > 1 and name[0] == '0')) {
        return null;
    }
    for (name) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(usize, name, 10) catch null;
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
