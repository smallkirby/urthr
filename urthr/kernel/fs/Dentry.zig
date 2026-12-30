//! Directory entry.
//!
//! Associates an inode with its file name to represent the hierarchical structure of the tree.

const Self = @This();
const Dentry = Self;
const Error = fs.Error;

/// File name.
name: []const u8,
/// Parent dentry. `null` if this is the root dentry.
parent: ?*Dentry,
/// If this dentry is a mount point, the mount attached to this dentry.
mount: ?*Mount = null,
/// Set when this dentry refers to a directory and the directory has been removed.
/// No dentry is cached under a removed directory.
removed: bool = false,
/// Reference count.
refcnt: std.atomic.Value(usize) = .init(1),
/// Memory allocator.
allocator: Allocator,

/// Inode associated with this dentry.
///
/// `null` if the dentry does not have an associated inode (negative dentry).
///
/// User must obtain the inode using the `getInode()` helper
/// ensuring that this dentry is not a negative dentry.
_inode: ?*Inode,

/// Create a new dentry with the given name and inode.
///
/// The returned dentry takes ownership of the inode reference.
/// The ownership of the `name` is not transferred.
/// Caller owns the returned dentry.
pub fn create(name: []const u8, inode: ?*Inode, parent: ?*Dentry, allocator: Allocator) Error!*Dentry {
    const dentry = try allocator.create(Dentry);
    errdefer allocator.destroy(dentry);

    dentry.* = .{
        .name = try allocator.dupe(u8, name),
        ._inode = inode,
        .parent = parent,
        .allocator = allocator,
    };
    if (parent) |p| p.ref();

    return dentry;
}

/// Increment the reference count of this dentry.
pub fn ref(self: *Self) void {
    _ = self.refcnt.fetchAdd(1, .acq_rel);
}

/// Decrement the reference count of this dentry.
///
/// If the count reaches zero, the dentry is deallocated and its resources are released.
pub fn unref(self: *Self) void {
    const prev = self.refcnt.fetchSub(1, .acq_rel);
    rtt.expect(prev != 0);

    if (prev == 1) {
        self.deinit();
    }
}

/// Get the inode associated with this dentry.
///
/// Caller must ensure that this dentry is not a negative dentry.
pub fn getInode(self: *Self) *Inode {
    return self._inode.?;
}

/// Check if this dentry is a negative dentry.
pub fn isNegative(self: *Self) bool {
    return self._inode == null;
}

/// Check if the given credential has access to the inode this dentry refers to.
pub fn checkAccess(self: *const Self, cred: Credential, want: fs.Permission) error{NoPermission}!void {
    return self._inode.?.checkAccess(cred, want);
}

/// Deinitialize the dentry and release its resources.
fn deinit(self: *Self) void {
    if (self._inode) |inode| inode.unref();
    self.allocator.free(self.name);
    if (self.parent) |parent| parent.unref();
    self.allocator.destroy(self);
}

// =============================================================
// Dentry cache
// =============================================================

pub const Cache = struct {
    /// Hash map that uses parent dentry and name as key.
    const DcacheMap = std.HashMap(Key, *Dentry, Context, 80);

    /// Heuritic rehash threshold.
    ///
    /// The map is rehashed when the removal count reaches the capacity divided by this divisor.
    const rehash_divisor = 8;

    /// Key of the hash map.
    const Key = struct {
        /// Parent dentry this key belongs to.
        parent: ?*Dentry,
        /// Name of the dentry.
        name: []const u8,
        /// Whether `name` is case-insensitive.
        case_insensitive: bool,
    };

    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            // Hash parent dentry.
            const dentry_hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&key.parent));
            // Hash name.
            var name_hasher = std.hash.Wyhash.init(0);
            if (key.case_insensitive) {
                for (key.name) |c| {
                    const lc = std.ascii.toLower(c);
                    name_hasher.update(std.mem.asBytes(&lc));
                }
            } else {
                name_hasher.update(key.name);
            }
            // Combine the hashes of the parent dentry and the name.
            const combined = bits.concat(u128, dentry_hash, name_hasher.final());
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&combined));
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            if (a.parent != b.parent) return false;
            return if (a.case_insensitive or b.case_insensitive)
                std.ascii.eqlIgnoreCase(a.name, b.name)
            else
                std.mem.eql(u8, a.name, b.name);
        }
    };

    /// Map instance.
    _map: DcacheMap,
    /// Spin lock to protect the map.
    _lock: SpinLock = .{},
    /// Number of removals since the last rehash.
    _nremovals: usize = 0,

    /// Create a new dentry store.
    pub fn new(allocator: Allocator) Cache {
        return .{
            ._map = DcacheMap.init(allocator),
        };
    }

    /// Lookup a dentry by parent and name.
    ///
    /// Caller must call `unref()` for the returned dentry after use.
    pub fn lookup(self: *Cache, parent: ?*Dentry, name: []const u8, case_insensitive: bool) ?*Dentry {
        self._lock.lock();
        defer self._lock.unlock();

        const result = self._map.get(.{
            .parent = parent,
            .name = name,
            .case_insensitive = case_insensitive,
        }) orelse return null;

        result.ref();

        return result;
    }

    /// Remove a dentry from the cache, releasing the reference to it.
    ///
    /// Caller must ensure that the dentry is cached.
    pub fn remove(self: *Cache, parent: ?*Dentry, name: []const u8, case_insensitive: bool) void {
        _ = self.removeImpl(parent, name, case_insensitive, true);
    }

    /// Remove a dentry from the cache if it exists.
    ///
    /// Returns whether the dentry was removed from the cache.
    pub fn mayRemove(self: *Cache, parent: ?*Dentry, name: []const u8, case_insensitive: bool) bool {
        return self.removeImpl(parent, name, case_insensitive, false);
    }

    /// Remove a dentry from the cache, releasing the reference to it.
    ///
    /// If `must_exist` is true, the function will assert if the dentry is not found in the cache.
    fn removeImpl(self: *Cache, parent: ?*Dentry, name: []const u8, case_insensitive: bool, must_exist: bool) bool {
        // Release the reference outside the lock.
        const removed = blk: {
            self._lock.lock();
            defer self._lock.unlock();

            const kv = self._map.fetchRemove(.{
                .parent = parent,
                .name = name,
                .case_insensitive = case_insensitive,
            });
            if (kv != null) self.mayRehash();

            break :blk kv;
        };

        if (removed) |kv| {
            kv.value.unref();
        } else {
            rtt.expect(!must_exist);
        }

        return removed != null;
    }

    /// Remove dentry of removed directory and dentries cached under it.
    ///
    /// The directory must be cached and empty.
    /// No dentry can be cached under it afterwards.
    pub fn removeDirectory(self: *Cache, dir: *Dentry, case_insensitive: bool) void {
        // Mark this directory as removed.
        {
            self._lock.lock();
            defer self._lock.unlock();
            dir.removed = true;
        }

        // Iterate all cached dentries under this directory to remove one by one.
        while (true) {
            const child: ?*Dentry = blk: {
                self._lock.lock();
                defer self._lock.unlock();

                var iter = self._map.iterator();
                while (iter.next()) |kv| {
                    const child = kv.value_ptr.*;
                    if (child.parent != dir) {
                        continue;
                    }

                    // Directory must be empty so only negative dentry is allowed.
                    rtt.expect(child.isNegative());

                    // Remove the child from the cache.
                    self._map.removeByPtr(kv.key_ptr);
                    self.mayRehash();
                    break :blk child;
                }
                break :blk null;
            };

            // Release the reference outside the lock.
            if (child) |c| c.unref() else break;
        }

        // Remove the directory's dentry.
        self.remove(dir.parent, dir.name, case_insensitive);
    }

    /// Remove all cached dentries that are descendants of the given dentry.
    ///
    /// Releases the references held by the cache.
    pub fn removeSubtree(self: *Cache, root: *Dentry) Allocator.Error!void {
        const allocator = self._map.allocator;
        var removed: std.ArrayList(*Dentry) = .empty;
        defer removed.deinit(allocator);

        {
            self._lock.lock();
            defer self._lock.unlock();

            var keys: std.ArrayList(Key) = .empty;
            defer keys.deinit(allocator);

            // Collect all keys of dentries that are descendants of the root.
            var iter = self._map.iterator();
            while (iter.next()) |kv| {
                var cur = kv.value_ptr.*.parent;
                while (cur) |d| : (cur = d.parent) {
                    if (d == root) {
                        try keys.append(allocator, kv.key_ptr.*);
                        break;
                    }
                }
            }
            // Delete all collected keys from the map.
            try removed.ensureUnusedCapacity(allocator, keys.items.len);
            for (keys.items) |key| {
                const kv = self._map.fetchRemove(key) orelse continue;
                removed.appendAssumeCapacity(kv.value);
                self.mayRehash();
            }
        }

        // Release the references outside the lock.
        for (removed.items) |d| d.unref();
    }

    /// Insert the dentry to the cache.
    ///
    /// Returns the cached dentry except when the parent directory has been removed.
    /// When a dentry with the same key is already cached:
    ///   - If the dentry is a negative dentry, it's modified to point to the given inode.
    ///   - Otherwise, it is kept and `entry` is not inserted.
    ///
    /// Caller must call `unref()` for the returned dentry after use.
    pub fn insert(self: *Cache, entry: *Dentry, case_insensitive: bool) *Dentry {
        self._lock.lock();
        defer self._lock.unlock();

        if (entry.parent) |p| if (p.removed) {
            entry.ref(); // +1 for the caller
            return entry;
        };

        const result = self._map.getOrPut(.{
            .parent = entry.parent,
            .name = entry.name,
            .case_insensitive = case_insensitive,
        }) catch unreachable;

        if (result.found_existing) {
            if (result.value_ptr.*.isNegative()) {
                if (entry._inode) |inode| {
                    inode.ref();
                    result.value_ptr.*._inode = inode;
                }
            }
        } else {
            entry.ref(); // +1 for the cache
            result.value_ptr.* = entry;
        }

        const cached = result.value_ptr.*;
        cached.ref(); // +1 for the caller

        return cached;
    }

    /// Clean up tombstones of the map.
    ///
    /// Caller must hold the lock.
    fn mayRehash(self: *Cache) void {
        rtt.expect(self._lock.isLocked());

        self._nremovals += 1;
        if (self._nremovals >= self._map.capacity() / rehash_divisor) {
            self._map.rehash();
            self._nremovals = 0;
        }
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const bits = common.bits;
const rtt = common.rtt;
const urd = @import("urthr");
const Credential = urd.task.Credential;
const SpinLock = urd.sync.SpinLock;
const fs = urd.fs;
const Inode = @import("Inode.zig");
const File = @import("File.zig");
const Path = fs.Path;
const Mount = @import("Mount.zig");
