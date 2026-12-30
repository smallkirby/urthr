//! In-memory inode cache of a filesystem instance.
//!
//! Guarantees that there's at most one inode per inode number.
//!
//! The cache does not hold a reference to the inodes.

const Self = @This();
const Error = fs.Error;

/// Cached inodes keyed by inode number.
map: std.AutoHashMapUnmanaged(Inode.Number, *Inode) = .empty,
/// Serializes access to the cache.
lock: Mutex = .{},
/// Memory allocator.
allocator: Allocator,

/// Get the inode of the given number.
///
/// If the inode is already cached, it will be returned.
/// Otherwise, inode is loaded using the given `load` function.
///
/// Caller owns the reference to the returned inode.
pub fn getOrLoad(
    self: *Self,
    ino: Inode.Number,
    ctx: anytype,
    comptime load: fn (@TypeOf(ctx), Inode.Number) Error!*Inode,
) Error!*Inode {
    self.lock.lock();
    defer self.lock.unlock();

    if (self.map.get(ino)) |inode| {
        if (inode.tryref()) return inode;
    }

    try self.map.ensureUnusedCapacity(self.allocator, 1);
    const inode = try load(ctx, ino);
    self.map.putAssumeCapacity(ino, inode);
    inode.icache = self;

    return inode;
}

/// Add a newly created inode to the cache.
pub fn insert(self: *Self, inode: *Inode) Error!void {
    self.lock.lock();
    defer self.lock.unlock();

    try self.map.put(self.allocator, inode.number, inode);
    inode.icache = self;
}

/// Remove the inode from the cache.
///
/// nop if the number is not cached or cached with a different inode.
pub fn remove(self: *Self, inode: *Inode) void {
    self.lock.lock();
    defer self.lock.unlock();

    if (self.map.get(inode.number) == inode) {
        _ = self.map.remove(inode.number);
    }
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const Mutex = urd.sync.Mutex;
const fs = urd.fs;
const Inode = @import("Inode.zig");
