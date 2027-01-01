//! ext4 filesystem implementation.
//!
//! In this file, the word "block" refers to a logical or physical block number.
//! Logical block refers to a block within a file,
//! while physical block refers to a block within a FS.
//! Note that physical block does NOT refer to a backing block device's block.
//!
//! ref. https://www.kernel.org/doc/html/latest/filesystems/ext4/

const Self = @This();

/// Filesystem information.
info: Info,
/// In-memory copy of the superblock.
sb: *SuperBlock,
/// In-memory copy of GDT.
gdts: []BlockGroupDesc,
/// Where to start the search for a free inode or block in each block group.
hints: []SearchHint,
/// Metadata state.
meta: MetaState,

/// Root directory inode.
root: *InodeImpl,
/// This filesystem is read-only.
readonly: bool,
/// Backing block device.
device: common.block.Device,

/// Block cache for metadata.
cache: BlockCache,
/// Cache of in-memory inodes.
icache: fs.InodeCache,
/// Serializes access to the filesystem.
lock: Mutex = .{},
/// Managed memory allocator.
allocator: Allocator,

/// Filesystem information that does not change unless special operations.
const Info = struct {
    /// Size in bytes of a logical block.
    block_size: u32,
    /// Number of blocks per block group.
    blocks_per_group: u32,
    /// Number of 512-byte sectors per block for inode `blocks` field.
    iblock_unit: u32,
    /// Size in bytes of an inode.
    inode_size: u32,
    /// Number of inodes per block group.
    inodes_per_group: u32,
    /// First data block.
    first_data_block: u32,
    /// Size in bytes of block group descriptors.
    desc_size: u32,
};

/// Hint for free entries in inode and block bitmaps within a block group.
///
/// All entries below the hint are in use.
const SearchHint = struct {
    /// Index in the block bitmap.
    block: usize = 0,
    /// Index in the inode bitmap.
    inode: usize = 0,
};

/// Metadata state.
///
/// These data is lazily written back to the backing device on sync.
/// Even when failed to write back, they can be re-calculated from the on-disk data.
const MetaState = struct {
    /// Superblock has dirty data.
    sb_dirty: bool = false,
    /// Group descriptors that have dirty data.
    dirty_gdts: std.DynamicBitSetUnmanaged,
};

/// Probe and initialize ext4 filesystem.
pub fn init(device: common.block.Device, allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    // Save in-memory copy of the superblock.
    const sb = try allocator.create(SuperBlock);
    errdefer allocator.destroy(sb);
    try device.readBlocks(sb_offset / device.getBlockSize(), std.mem.asBytes(sb));

    // Check if this is ext4.
    if (sb.magic != SuperBlock.magic_value) {
        return fs.Error.InvalidFilesystem;
    }

    // Check for unsupported flags.
    const supported_incompat = std.mem.zeroInit(SuperBlock.FlagsIncompat, .{
        .filetype = true,
        .extents = true,
        .@"64bit" = true,
        .flex_bg = true,
    });
    if (!bits.isandnotzero(sb.feature_incompat, supported_incompat)) {
        log.err("Unsupported incompatible flag set: {X:0>8}", .{@backingInt(sb.feature_incompat)});
        return fs.Error.Unsupported;
    }
    const supported_ro = std.mem.zeroInit(SuperBlock.FlagsRoCompat, .{
        .sparse_super = true,
        .large_file = true,
        .huge_file = true,
        .dir_nlink = true,
        .extra_isize = true,
    });
    const ro = !bits.isandnotzero(sb.feature_ro_compat, supported_ro) or sb.feature_ro_compat.readonly;

    if (ro) {
        log.warn("This ext4 filesystem is read-only: {X:0>8}", .{@as(u32, @bitCast(sb.feature_ro_compat))});
    }

    // Verify fields are valid.
    if (sb.log_block_size > 6) {
        return fs.Error.CorruptedData; // must be <= 64KiB
    }
    if (sb.blocks_per_group == 0) {
        return fs.Error.CorruptedData;
    }

    const blocks_count = sb.blocksCount();
    const group_count = @divCeil(blocks_count, sb.blocks_per_group);
    const block_size = std.math.shl(u32, 1024, sb.log_block_size);
    const info: Info = .{
        .block_size = block_size,
        .iblock_unit = block_size / 512,
        .blocks_per_group = sb.blocks_per_group,
        .inode_size = sb.inode_size,
        .inodes_per_group = sb.inodes_per_group,
        .first_data_block = sb.first_data_block,
        .desc_size = if (sb.feature_incompat.@"64bit") sb.desc_size else 32,
    };

    // Construct self.
    const root = try allocator.create(InodeImpl);
    errdefer allocator.destroy(root);
    const gdts = try allocator.alloc(BlockGroupDesc, group_count);
    errdefer allocator.free(gdts);
    const hints = try allocator.alloc(SearchHint, group_count);
    errdefer allocator.free(hints);
    @memset(hints, .{});
    var dirty_gdts = try std.DynamicBitSetUnmanaged.initEmpty(allocator, group_count);
    errdefer dirty_gdts.deinit(allocator);
    var cache = try BlockCache.init(device, info.block_size, allocator);
    errdefer cache.deinit();
    self.* = .{
        .info = info,
        .sb = sb,
        .gdts = gdts,
        .hints = hints,
        .meta = .{ .dirty_gdts = dirty_gdts },
        .device = device,
        .readonly = ro,
        .allocator = allocator,
        .root = root,
        .cache = cache,
        .icache = .{ .allocator = allocator },
    };

    // Save in-memory copy of GDTs.
    const gdt_nblocks = @divCeil(group_count * info.desc_size, info.block_size);
    const gdt_buf = try allocator.alloc(u8, gdt_nblocks * info.block_size);
    defer allocator.free(gdt_buf);
    try self.readStorage(sb.first_data_block + 1, gdt_buf);

    for (self.gdts, 0..) |*desc, i| {
        desc.* = std.mem.zeroes(BlockGroupDesc);
        const len = @min(info.desc_size, @sizeOf(BlockGroupDesc));
        @memcpy(std.mem.asBytes(desc)[0..len], gdt_buf[i * info.desc_size ..][0..len]);
    }

    // Create root directory inode.
    const iroot = try self.readInode(ninode_root);
    if (iroot.mode.type != .dir) {
        return fs.Error.CorruptedData;
    }
    root.init(self, iroot, ninode_root);
    try self.icache.insert(&root.common);

    return self;
}

/// Get the filesystem interface.
pub fn filesystem(self: *Self) fs.FileSystem {
    return .{
        .ptr = self,
        .vtable = &fs_vtable,
        .root = &self.root.common,
    };
}

// =============================================================
// Filesystem Interface
// =============================================================

const fs_vtable = fs.FileSystem.Vtable{
    .getLabel = fsGetLabel,
    .sync = fsSync,
    .statfs = fsStatfs,
};

fn fsGetLabel(ctx: *const anyopaque, allocator: Allocator) fs.Error![]const u8 {
    const self: *const Self = @ptrCast(@alignCast(ctx));
    const label = std.mem.sliceTo(&self.sb.volume_name, 0);
    return allocator.dupe(u8, label);
}

fn fsSync(ctx: *anyopaque) fs.Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.lock.lock();
    defer self.lock.unlock();

    if (self.readonly) {
        return;
    }

    try self.writeBackMeta();
    try self.cache.flush();

    return self.device.flush() catch fs.Error.IoError;
}

fn fsStatfs(ctx: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    const self: *Self = @ptrCast(@alignCast(@constCast(ctx)));
    self.lock.lock();
    defer self.lock.unlock();

    var free_blocks: u64 = 0;
    var free_inodes: u64 = 0;
    for (self.gdts) |*gdt| {
        free_blocks += gdt.freeBlocksCount();
        free_inodes += gdt.freeInodesCount();
    }

    return .{
        .fs_type = .ext4,
        .block_size = self.info.block_size,
        .blocks = self.sb.blocksCount(),
        .blocks_free = free_blocks,
        .files = self.sb.inodes_count,
        .files_free = free_inodes,
    };
}

// =============================================================
// Inode Interface
// =============================================================

const inode_vtable = fs.Inode.Ops{
    .lookup = &ilookup,
    .create = &icreate,
    .unlink = &iunlink,
    .rmdir = &irmdir,
    .symlink = &isymlink,
    .link = &ilink,
    .readlink = &ireadlink,
    .chmod = &ichmod,
    .chown = &ichown,
    .rename = &irename,
    .utimes = &iutimes,
    .deinit = &ideinit,
};

/// ext4-specific inode implementation.
const InodeImpl = struct {
    /// Common part of inode.
    common: fs.Inode,
    /// ext4 filesystem this inode belongs to.
    ext4: *Self,
    /// Copy of the on-disk inode.
    img: Inode,

    /// The last link to this inode has been removed.
    unlinked: bool = false,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }

    pub fn init(self: *InodeImpl, ext: *Self, img: Inode, num: u32) void {
        const inode: fs.Inode = .{
            .number = num,
            .ftype = img.mode.type.ftype(),
            .size = img.size(),
            .mode = img.mode.fmode(),
            .uid = img.uid,
            .gid = img.gid,
            .times = .{
                .atime = timestamp(img.atime),
                .mtime = timestamp(img.mtime),
                .ctime = timestamp(img.ctime),
            },
            .nlinks = img.links_count,
            .iops = inode_vtable,
            .fops = file_vtable,
            .cacheable = true,
        };
        self.* = .{
            .common = inode,
            .ext4 = ext,
            .img = img,
        };
    }

    /// Update self with the given inode image and write back to disk.
    ///
    /// The in-memory copy is updated only if the write succeeds.
    pub fn store(self: *InodeImpl, img: *const Inode) fs.Error!void {
        try self.ext4.writeInode(@intCast(self.common.number), img);
        self.img = img.*;
        self.common.nlinks = img.links_count;
    }
};

fn ilookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    rtt.expectEqual(.directory, dir.ftype);

    const impl = InodeImpl.from(dir);
    const self = impl.ext4;
    const nblocks = impl.img.size() / self.info.block_size;

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);

    const target = blk: for (0..nblocks) |lblk| {
        const pblk = switch (try self.getPhysBlock(&impl.img, lblk)) {
            .mapped => |pblk| pblk,
            .uninit, .hole => continue,
        };
        try self.cache.read(pblk, buf);

        var iter = DirEntry.Iterator.init(buf);
        while (try iter.next()) |dent| {
            if (dent.isUsed() and std.mem.eql(u8, name, dent.name())) {
                break :blk dent.inode;
            }
        }
    } else return null;

    return self.icache.getOrLoad(target, self, loadInode);
}

/// Construct in-memory inode from the on-disk inode.
fn loadInode(self: *Self, number: fs.Inode.Number) fs.Error!*fs.Inode {
    const ino: u32 = @intCast(number);
    const img = try self.readInode(ino);
    const inode = try self.allocator.create(InodeImpl);
    errdefer self.allocator.destroy(inode);
    inode.init(self, img, ino);

    return &inode.common;
}

fn icreate(dir: *fs.Inode, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, _: Allocator) fs.Error!*fs.Inode {
    const impl = InodeImpl.from(dir);
    const self = impl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    if (ftype != .regular and ftype != .directory and ftype != .socket) {
        return fs.Error.Unsupported; // TODO
    }
    const is_dir = ftype == .directory;
    const is_socket = ftype == .socket;

    self.lock.lock();
    defer self.lock.unlock();

    // dir_nlink feature is not supported.
    if (is_dir and impl.img.links_count == std.math.maxInt(u16)) {
        return fs.Error.Unsupported;
    }

    // Allocate an inode number.
    const dgroup = self.inodeGroup(dir.number);
    const target = try self.allocInode(dgroup);
    const igroup = self.inodeGroup(target);
    errdefer self.freeInode(target) catch {};

    // Create a new inode image.
    var img = std.mem.zeroInit(Inode, .{
        .mode = Inode.Mode.from(mode, ftype),
        .size_lo = 0,
        .flags = std.mem.zeroInit(Inode.Flags, .{
            .extents = !is_socket,
        }),
        .links_count = @as(u16, if (is_dir) 2 else 1), // 2 for "." and the entry in the parent
    });

    // Initialize extent header.
    if (!is_socket) {
        const ehdr = img.extentHeader();
        ehdr.* = .{
            .entries = 0,
            .max = max_inline_extents,
            .depth = 0,
        };
    }

    // Initialize the first block for a new directory.
    var dblk: ?u64 = null;
    errdefer if (dblk) |b| self.freeBlock(b) catch {};
    if (is_dir) {
        const b = try self.allocBlock(dgroup);
        dblk = b;

        try self.initDirBlock(b, target, @intCast(dir.number));
        try self.insertExtent(&img, .init(0, b, 1, false));
        img.setBlocks(img.blocks() + self.info.iblock_unit);
        img.setSize(self.info.block_size);
    }

    // Initialize inode slot.
    try self.initInodeSlot(target, &img);

    // ".." of the new directory references the parent.
    const backup_pimg = impl.img;
    var parent_updated = false;
    var dirs_counted = false;
    errdefer {
        if (parent_updated) {
            impl.store(&backup_pimg) catch {};
        }
        if (dirs_counted) {
            self.updateDirCount(igroup, .dec) catch {};
        }
    }
    if (is_dir) {
        // Increase the reference to the parent.
        var pimg = backup_pimg;
        pimg.links_count += 1;
        try impl.store(&pimg);
        parent_updated = true;

        // Update the directory count of the group.
        try self.updateDirCount(igroup, .inc);
        dirs_counted = true;
    }

    // Construct in-memory inode.
    const inode = try self.allocator.create(InodeImpl);
    errdefer self.allocator.destroy(inode);
    inode.init(self, img, target);
    try self.icache.insert(&inode.common);
    errdefer self.icache.remove(&inode.common);

    // Append to directory entry.
    try self.addDirEntry(impl, name, target, ftype);

    return &inode.common;
}

fn irename(old_dir: *fs.Inode, old_name: []const u8, child: *fs.Inode, new_dir: *fs.Inode, new_name: []const u8, replaced: ?*fs.Inode) fs.Error!void {
    const odir = InodeImpl.from(old_dir);
    const ndir = InodeImpl.from(new_dir);
    const cimpl = InodeImpl.from(child);
    const rimpl: ?*InodeImpl = if (replaced) |r| InodeImpl.from(r) else null;
    const self = odir.ext4;
    const is_dir = child.ftype == .directory;
    const moves_dir = is_dir and odir != ndir;

    // Replace of directory must be rejected by VFS.
    rtt.expect(rimpl == null or rimpl.?.common.ftype != .directory);

    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    if (rimpl) |r| {
        if (r.img.links_count == 0) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        }
    }

    // dir_nlink feature is not supported.
    if (moves_dir and ndir.img.links_count == std.math.maxInt(u16)) {
        return fs.Error.Unsupported;
    }

    // Make the new name reachable first.
    if (rimpl) |r| try self.replaceDirEntry(
        ndir,
        new_name,
        @intCast(r.common.number),
        @intCast(child.number),
        child.ftype,
    ) else try self.addDirEntry(
        ndir,
        new_name,
        @intCast(child.number),
        child.ftype,
    );
    if (moves_dir) {
        try self.setParentEntry(cimpl, @intCast(new_dir.number));
    }

    // Then remove the old name.
    try self.removeDirEntry(odir, old_name, @intCast(child.number));

    // ".." of the moved directory now references the new parent.
    if (moves_dir) {
        if (odir.img.links_count > 1) {
            var img = odir.img;
            img.links_count -= 1;
            try odir.store(&img);
        }
        if (ndir.img.links_count > 1) {
            var img = ndir.img;
            img.links_count += 1;
            try ndir.store(&img);
        }
    }

    // Drop the reference from the replaced inode.
    if (rimpl) |r| {
        var img = r.img;
        img.links_count -= 1;
        try r.store(&img);
        if (img.links_count == 0) {
            r.unlinked = true;
        }
    }
}

fn iunlink(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    const dimpl = InodeImpl.from(dir);
    const self = dimpl.ext4;
    const child = InodeImpl.from(dchild.getInode());
    rtt.expectEqual(.directory, dir.ftype);
    rtt.expect(child.common.ftype != .directory);

    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    if (child.img.links_count == 0) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    // Remove the directory entry first.
    try self.removeDirEntry(dimpl, dchild.name, @intCast(child.common.number));

    // Then decrement the link count.
    var img = child.img;
    img.links_count -= 1;
    try child.store(&img);
    if (img.links_count == 0) {
        child.unlinked = true;
    }
}

fn irmdir(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    const dimpl = InodeImpl.from(dir);
    const self = dimpl.ext4;
    const child = InodeImpl.from(dchild.getInode());
    rtt.expectEqual(.directory, dir.ftype);
    rtt.expectEqual(.directory, child.common.ftype);

    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    if (dimpl.img.links_count == 0) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    // Remove the directory entry first.
    try self.removeDirEntry(dimpl, dchild.name, @intCast(child.common.number));

    // Then decrement the link count.
    var img = child.img;
    img.links_count = 0;
    try child.store(&img);
    child.unlinked = true; // unlink unconditionally

    // ".." of the removed directory no longer references the parent.
    if (dimpl.img.links_count > 1) {
        var dimg = dimpl.img;
        dimg.links_count -= 1;
        try dimpl.store(&dimg);
    }
}

fn isymlink(dir: *fs.Inode, name: []const u8, target: []const u8, _: Allocator) fs.Error!*fs.Inode {
    const dimpl = InodeImpl.from(dir);
    const self = dimpl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    // Allocate an inode number.
    const dgroup = self.inodeGroup(dir.number);
    const inum = try self.allocInode(dgroup);
    const igroup = self.inodeGroup(inum);
    errdefer self.freeInode(inum) catch {};

    // Create a new inode image.
    var img = std.mem.zeroInit(Inode, .{
        .mode = Inode.Mode.from(.{}, .symlink),
        .size_lo = 0,
        .flags = std.mem.zeroInit(Inode.Flags, .{
            .extents = true,
        }),
        .links_count = 1,
    });
    try self.setInodeSymlink(&img, target, igroup);
    errdefer if (img.blocks() != 0) {
        self.freeBlock(img.extents()[0].leaf.start()) catch {};
    };

    // Initialize inode slot.
    try self.initInodeSlot(inum, &img);

    // Construct in-memory inode.
    const inode = try self.allocator.create(InodeImpl);
    errdefer self.allocator.destroy(inode);
    inode.init(self, img, inum);
    try self.icache.insert(&inode.common);
    errdefer self.icache.remove(&inode.common);

    // Append to directory entry.
    try self.addDirEntry(dimpl, name, inum, .symlink);

    return &inode.common;
}

fn ilink(dir: *fs.Inode, name: []const u8, target: *fs.Inode) fs.Error!void {
    const dimpl = InodeImpl.from(dir);
    const self = dimpl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    const impl = InodeImpl.from(target);
    var img = impl.img;
    if (img.links_count == 0) {
        return fs.Error.NotFound;
    }
    if (img.links_count >= std.math.maxInt(@TypeOf(img.links_count))) {
        return fs.Error.TooManyLinks;
    }

    img.links_count += 1;
    try impl.store(&img);
    errdefer {
        img.links_count -= 1;
        impl.store(&img) catch {};
    }

    const ino: u32 = @intCast(target.number);
    try self.addDirEntry(dimpl, name, ino, target.ftype);
}

fn ireadlink(inode: *fs.Inode, buf: []u8) fs.Error!usize {
    const impl = InodeImpl.from(inode);
    const self = impl.ext4;

    self.lock.lock();
    defer self.lock.unlock();

    const img = &impl.img;
    const len = @min(buf.len, img.size());

    if (img.size() < @sizeOf(@TypeOf(img.block))) {
        @memcpy(buf[0..len], std.mem.asBytes(&img.block)[0..len]);
    } else if (img.size() < self.info.block_size) {
        const pblk = switch (try self.getPhysBlock(img, 0)) {
            .mapped => |pblk| pblk,
            .uninit, .hole => return fs.Error.CorruptedData,
        };
        const tmp = try self.allocator.alloc(u8, self.info.block_size);
        defer self.allocator.free(tmp);
        try self.cache.read(pblk, tmp);
        @memcpy(buf[0..len], tmp[0..len]);
    } else {
        return fs.Error.CorruptedData;
    }

    return len;
}

fn ichmod(inode: *fs.Inode, mode: fs.FileMode) fs.Error!void {
    const impl = InodeImpl.from(inode);
    const self = impl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    var copy = impl.img;
    copy.mode.setMode(mode);
    try impl.store(&copy);
}

fn ichown(inode: *fs.Inode, uid: ?u32, gid: ?u32) fs.Error!void {
    const impl = InodeImpl.from(inode);
    const self = impl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    // TODO: upper 16 bits of UID and GID are stored in `osd2`, but not supported yet.
    var copy = impl.img;
    if (uid) |v| {
        copy.uid = std.math.cast(u16, v) orelse return fs.Error.InvalidArgument;
    }
    if (gid) |v| {
        copy.gid = std.math.cast(u16, v) orelse return fs.Error.InvalidArgument;
    }
    try impl.store(&copy);
}

fn iutimes(inode: *fs.Inode) fs.Error!void {
    const impl = InodeImpl.from(inode);
    const self = impl.ext4;
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    var copy = impl.img;
    copy.atime = try secs(inode.times.atime);
    copy.ctime = try secs(inode.times.ctime);
    copy.mtime = try secs(inode.times.mtime);
    try impl.store(&copy);
}

fn ideinit(inode: *fs.Inode) void {
    const impl = InodeImpl.from(inode);
    const self = impl.ext4;

    // If there's no link left, release the inode and its blocks.
    if (impl.unlinked) {
        self.lock.lock();
        defer self.lock.unlock();

        self.releaseInode(impl) catch |err| {
            log.err("Failed to release unlinked inode {d}: {t}", .{ inode.number, err });
        };
    }

    self.allocator.destroy(impl);
}

// =============================================================
// File Interface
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

/// ext4-specific file implementation.
const FileImpl = struct {
    /// ext4 filesystem this file belongs to.
    ext4: *Self,

    pub fn from(file: *fs.File) *FileImpl {
        return @ptrCast(@alignCast(file.ctx));
    }
};

fn fopen(inode: *fs.Inode, allocator: Allocator) fs.Error!*anyopaque {
    const impl = InodeImpl.from(inode);
    const file = try allocator.create(FileImpl);
    errdefer allocator.destroy(file);

    file.* = .{
        .ext4 = impl.ext4,
    };

    return file;
}

fn fclose(ctx: *anyopaque, allocator: Allocator) void {
    const file: *FileImpl = @ptrCast(@alignCast(ctx));
    allocator.destroy(file);
}

fn fiterate(iter: *fs.File.Iterator, allocator: Allocator) fs.Error!?fs.File.IterResult {
    const fimpl = FileImpl.from(iter.file);
    const dir = InodeImpl.from(iter.file.path.dentry.getInode());
    const self = fimpl.ext4;
    const nblocks = dir.img.size() / self.info.block_size;

    self.lock.lock();
    defer self.lock.unlock();

    const tmp = try allocator.alloc(u8, self.info.block_size);
    defer allocator.free(tmp);

    while (true) {
        const off = iter.offset % self.info.block_size;
        const lblk = iter.offset / self.info.block_size;
        if (lblk >= nblocks) {
            return null;
        }

        switch (try self.getPhysBlock(&dir.img, lblk)) {
            .mapped => |pblk| {
                try self.cache.read(pblk, tmp);

                var diter = DirEntry.Iterator{
                    .cur = off,
                    .data = tmp,
                };
                while (try diter.next()) |entry| {
                    if (!entry.isUsed()) continue;

                    iter.offset += diter.cur - off;
                    return .{
                        .name = try allocator.dupe(u8, entry.name()),
                        .inum = entry.inode,
                        .type = entry.filetype.ftype(),
                    };
                }
            },
            .uninit, .hole => {},
        }

        iter.offset = (lblk + 1) * self.info.block_size;
    }
}

fn fread(file: *fs.File, buf: []u8, offset: usize) fs.Error!usize {
    const fimpl = FileImpl.from(file);
    const inode = InodeImpl.from(file.path.dentry.getInode());
    const self = fimpl.ext4;

    if (offset >= inode.common.size) {
        return 0;
    }
    if (buf.len == 0) {
        return 0;
    }

    const remaining = inode.common.size - offset;
    const to_read = @min(buf.len, remaining);
    const first_off = offset % self.info.block_size;
    const tmp_blocks = @min(max_io_blocks, @divCeil(first_off + to_read, self.info.block_size));
    const tmp = try self.allocator.alloc(u8, tmp_blocks * self.info.block_size);
    defer self.allocator.free(tmp);

    var nread: usize = 0;
    while (nread < to_read) {
        const off = (offset + nread) % self.info.block_size;
        const lblk = (offset + nread) / self.info.block_size;
        const want = @divCeil(off + to_read - nread, self.info.block_size);

        const region = try self.getMapState(&inode.img, lblk);
        const nblocks = @min(want, tmp_blocks, region.len);
        const n = @min(to_read - nread, nblocks * self.info.block_size - off);

        switch (region.state) {
            .mapped => |pblk| {
                try self.readStorage(pblk, tmp[0 .. nblocks * self.info.block_size]);
                uaccess.copy(buf[nread..], tmp[off..], n) catch {
                    return fs.Error.IoError;
                };
            },
            .uninit, .hole => {
                try uzeroclear(buf[nread..][0..n]);
            },
        }
        nread += n;
    }

    if (nread == 0) {
        return fs.Error.CorruptedData;
    }

    return nread;
}

fn fwrite(file: *fs.File, buf: []const u8, offset: usize) fs.Error!usize {
    const fimpl = FileImpl.from(file);
    const inode = InodeImpl.from(file.path.dentry.getInode());
    const self = fimpl.ext4;

    if (buf.len == 0) {
        return 0;
    }
    if (self.readonly) {
        return fs.Error.ReadOnly;
    }
    _ = std.math.add(usize, offset, buf.len) catch {
        return fs.Error.InvalidArgument;
    };
    if (offset + buf.len > std.math.maxInt(i32) and !self.sb.feature_ro_compat.large_file) {
        return fs.Error.Unsupported;
    }

    const tmp_blocks = @min(max_io_blocks, @divCeil(buf.len, self.info.block_size));
    const tmp = try self.allocator.alloc(u8, tmp_blocks * self.info.block_size);
    defer self.allocator.free(tmp);

    self.lock.lock();
    defer self.lock.unlock();

    var img = inode.img;
    const group = self.inodeGroup(inode.common.number);

    // Write data until error happens.
    var nwritten: usize = 0;
    var failure: ?fs.Error = null;
    while (nwritten < buf.len) {
        nwritten += self.writeSingle(
            &img,
            group,
            buf[nwritten..],
            offset + nwritten,
            tmp,
        ) catch |err| {
            failure = err;
            break;
        };
    }

    // Extend the file size if needed.
    const cur_end = offset + nwritten;
    if (nwritten > 0 and cur_end > img.size()) {
        img.setSize(cur_end);
    }
    // Flush inode to storage.
    if (!std.meta.eql(img, inode.img)) {
        try inode.store(&img);
        inode.common.size = @max(inode.common.size, img.size());
    }

    if (nwritten == 0) {
        if (failure) |err| return err;
    }

    return nwritten;
}

/// Write `data` to single contiguous physical blocks.
///
/// `pos` is the offset within the file `data` belongs to.
/// `tmp` is used as a temporary bounce buffer.
/// When new physical block is needed, it will be allocated from `group` if possible.
///
/// Returns the number of bytes written.
fn writeSingle(self: *Self, img: *Inode, group: usize, data: []const u8, pos: usize, tmp: []u8) fs.Error!usize {
    const lblk = pos / self.info.block_size;
    const off = pos % self.info.block_size;
    const want = @divCeil(off + data.len, self.info.block_size);
    const region = try self.getMapState(img, lblk);
    const nblocks = if (region.state == .uninit) 1 else @min(want, tmp.len / self.info.block_size, region.len);

    switch (region.state) {
        .mapped => |pblk| {
            const n = @min(data.len, nblocks * self.info.block_size - off);
            const bounce = tmp[0 .. nblocks * self.info.block_size];

            // Read partial blocks.
            const is_head = off != 0;
            const is_tail = (off + n) % self.info.block_size != 0;
            if (is_head) {
                try self.readStorage(pblk, bounce[0..self.info.block_size]);
            }
            if (is_tail and !(is_head and nblocks == 1)) {
                try self.readStorage(pblk + nblocks - 1, bounce[bounce.len - self.info.block_size ..]);
            }

            // Copy the data to the bounce buffer.
            uaccess.copy(bounce[off..], data, n) catch {
                return fs.Error.IoError;
            };

            // Write the data.
            try self.writeStorage(pblk, bounce);

            return n;
        },

        .hole => {
            // Allocate physical blocks.
            const blocks = try self.allocBlocks(group, @intCast(nblocks));
            errdefer self.freeBlocks(blocks.start, blocks.len) catch {};
            const n = @min(data.len, blocks.len * self.info.block_size - off);
            const bounce = tmp[0 .. blocks.len * self.info.block_size];

            // Write data first.
            @memset(bounce[0..off], 0);
            @memset(bounce[off + n ..], 0);
            uaccess.copy(bounce[off..], data, n) catch {
                return fs.Error.IoError;
            };
            try self.writeStorage(blocks.start, bounce);

            // Make it reachable from the inode.
            try self.insertExtent(img, .init(@intCast(lblk), blocks.start, @intCast(blocks.len), false));
            img.setBlocks(img.blocks() + blocks.len * self.info.iblock_unit);

            return n;
        },

        // TODO: multiple blocks write at once.
        .uninit => |pblk| {
            // Write data first.
            const n = @min(data.len, nblocks * self.info.block_size - off);
            const bounce = tmp[0..self.info.block_size];
            @memset(bounce, 0);
            uaccess.copy(bounce[off..], data, n) catch {
                return fs.Error.IoError;
            };
            try self.writeStorage(pblk, bounce);

            // Convert the uninitialized block to an initialized state.
            var copy = img.*;
            try self.convertExtentInit(&copy, @intCast(lblk));
            img.* = copy;

            return n;
        },
    }
}

fn ftruncate(file: *fs.File, new_size: usize) fs.Error!void {
    const fimpl = FileImpl.from(file);
    const inode = InodeImpl.from(file.path.dentry.getInode());
    const self = fimpl.ext4;

    if (self.readonly) {
        return fs.Error.ReadOnly;
    }

    self.lock.lock();
    defer self.lock.unlock();

    const old_size = inode.img.size();
    if (new_size == old_size) {
        return;
    }

    // Extending creates a hole. No block is allocated.
    if (new_size > old_size) {
        return self.updateSize(inode, new_size);
    }

    // Truncate extents and release associated blocks.
    inode.img.setSize(new_size);
    try self.truncateExtents(inode, new_size);
    inode.common.size = new_size;

    // Clear the bytes beyond the new EOF in the last block.
    try self.zeroTail(&inode.img, new_size);
}

fn fpoll(file: *fs.File) fs.Error!fs.PollResult {
    return switch (file.getType()) {
        .regular, .symlink, .socket => .{ .events = .{
            .in = true,
            .out = true,
        } },
        .directory => .{ .events = .none },
        .fifo => unreachable,
    };
}

// =============================================================
// Internals
// =============================================================

// =============================================================
// Storage

/// Read a physical block from storage bypassing cache.
fn readStorage(self: *const Self, pblk: u64, buf: []u8) fs.Error!void {
    const block_size = self.device.getBlockSize();
    rtt.expectEqual(0, buf.len % block_size);
    try self.device.readBlocks(pblk * self.info.block_size / block_size, buf);
}

/// Write data to a physical block on storage bypassing cache.
fn writeStorage(self: *const Self, pblk: u64, buf: []const u8) fs.Error!void {
    const block_size = self.device.getBlockSize();
    rtt.expectEqual(0, buf.len % block_size);
    try self.device.writeBlocks(pblk * self.info.block_size / block_size, buf);
}

/// Write the current in-memory superblock to disk bypassing cache.
fn writeSuperBlock(self: *const Self) fs.Error!void {
    const dblk_size = self.device.getBlockSize();
    const start = sb_offset / dblk_size;
    const len = @max(dblk_size, @sizeOf(SuperBlock));

    const buf = try self.allocator.alloc(u8, len);
    defer self.allocator.free(buf);
    try self.device.readBlocks(start, buf);
    @memcpy(
        buf[sb_offset % dblk_size ..][0..@sizeOf(SuperBlock)],
        std.mem.asBytes(self.sb),
    );
    try self.device.writeBlocks(start, buf);
}

/// Write the current in-memory group descriptor to disk bypassing cache.
fn writeGroupDesc(self: *const Self, group: usize) fs.Error!void {
    const goffset = group * self.info.desc_size;
    const blk = self.sb.first_data_block + 1 + goffset / self.info.block_size;
    const len = @min(self.info.desc_size, @sizeOf(BlockGroupDesc));

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    try self.readStorage(blk, buf);
    @memcpy(
        buf[goffset % self.info.block_size ..][0..len],
        std.mem.asBytes(&self.gdts[group])[0..len],
    );
    try self.writeStorage(blk, buf);
}

/// Mark the group descriptor and the superblock to be written back on the next sync.
fn markMetaDirty(self: *Self, group: usize) void {
    rtt.expect(self.lock.isLocked());

    self.meta.dirty_gdts.set(group);
    self.meta.sb_dirty = true;
}

/// Write back all the dirty group descriptors and superblock.
///
/// Data that failed to be written back stay dirty.
fn writeBackMeta(self: *Self) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    var iter = self.meta.dirty_gdts.iterator(.{});
    while (iter.next()) |group| {
        try self.writeGroupDesc(group);
        self.meta.dirty_gdts.unset(group);
    }

    if (self.meta.sb_dirty) {
        try self.writeSuperBlock();
        self.meta.sb_dirty = false;
    }
}

/// Storage cache for blocks.
///
/// TODO: can be merged with FAT32.
const BlockCache = struct {
    /// Per-slot metadata.
    slots: []Slot,
    /// Block data for all cached entries.
    data: []u8,
    /// Monotonic access counter.
    clock: u64 = 0,
    /// Number of dirty cache slots.
    ndirty: usize = 0,
    /// Cache statistics.
    stats: Stats = .{},

    /// Block size in bytes.
    block_size: usize,
    /// Serializes access to the cache.
    mutex: Mutex = .{},
    /// Owned memory allocator.
    allocator: Allocator,
    /// Block device instance.
    device: common.block.Device,

    /// Single cache slot.
    const Slot = struct {
        /// Physical block number.
        /// null if this cache slot is not used.
        pblk: ?u64 = null,
        /// Whether the cached block has dirty data.
        dirty: bool = false,
        /// Timestamp of the last access.
        stamp: u64 = 0,

        pub inline fn isused(self: *Slot) bool {
            return self.pblk != null;
        }
    };

    /// Cache statistics.
    const Stats = struct {
        /// The number of cache hits.
        hits: u64 = 0,
        /// The number of cache misses.
        misses: u64 = 0,
    };

    /// Number of ways in a set.
    const nways = 4;
    /// Number of sets.
    const nsets = 256;
    /// Number of cache slots.
    const nslots = nsets * nways;
    /// Number of dirty slots until write-back.
    const flush_threshold = nslots / 4;

    comptime {
        std.debug.assert(std.math.isPowerOfTwo(nsets));
    }

    pub fn init(device: common.block.Device, block_size: usize, allocator: Allocator) Allocator.Error!BlockCache {
        const slots = try allocator.alloc(Slot, nslots);
        errdefer allocator.free(slots);
        @memset(slots, .{});
        const data = try allocator.alloc(u8, nslots * block_size);
        errdefer allocator.free(data);

        return .{
            .slots = slots,
            .data = data,
            .block_size = block_size,
            .allocator = allocator,
            .device = device,
        };
    }

    pub fn deinit(self: *BlockCache) void {
        self.allocator.free(self.slots);
        self.allocator.free(self.data);
    }

    /// Read a block at the given physical block into the given buffer.
    ///
    /// If the block is cached, just returns the cached data.
    /// If the block is not cached, the block is read from the device into the cache.
    pub fn read(self: *BlockCache, pblk: u64, buf: []u8) fs.Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const index = if (self.find(pblk)) |i| blk: {
            self.stats.hits += 1;
            break :blk i;
        } else blk: {
            const slot = try self.reserve(pblk);
            self.device.readBlocks(self.lbaof(pblk), self.dataof(slot)) catch |err| {
                self.slots[slot].pblk = null;
                return err;
            };
            self.stats.misses += 1;
            break :blk slot;
        };
        @memcpy(buf, self.dataof(index));

        self.touch(index);
    }

    /// Write one block at the given physical block from the given buffer.
    ///
    /// The block is cached and marked dirty to be written back later.
    pub fn write(self: *BlockCache, pblk: u64, data: []const u8) fs.Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const index = self.find(pblk) orelse try self.reserve(pblk);
        @memcpy(self.dataof(index), data);

        if (!self.slots[index].dirty) {
            self.slots[index].dirty = true;
            self.ndirty += 1;
        }
        self.touch(index);

        // Failed blocks are kept dirty and errors are not reported.
        if (self.ndirty >= flush_threshold) {
            self.flushLocked() catch {};
        }
    }

    /// Write back all dirty blocks to the device.
    ///
    /// Failed blocks are kept dirty.
    pub fn flush(self: *BlockCache) fs.Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.flushLocked();
    }

    /// Write back all dirty blocks to the device.
    ///
    /// Failed blocks are kept dirty.
    /// Caller must hold the mutex.
    fn flushLocked(self: *BlockCache) fs.Error!void {
        rtt.expect(self.mutex.isLocked());

        if (self.ndirty == 0) {
            return;
        }

        var failed = false;
        for (self.slots, 0..) |*slot, i| {
            if (!slot.dirty) continue;

            self.device.writeBlocks(self.lbaof(slot.pblk.?), self.dataof(i)) catch |err| {
                log.err("failed to flush dirty block: {t}", .{err});
                failed = true;
                continue; // keep it dirty
            };
            slot.dirty = false;
            self.ndirty -= 1;
        }

        if (failed) return fs.Error.IoError;
    }

    /// Discard cached blocks in the given range without writing them back.
    ///
    /// Can be used when the range is about to be overwritten bypassing the cache.
    pub fn discard(self: *BlockCache, pblk: u64, count: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.slots) |*slot| {
            const p = slot.pblk orelse continue;
            if (p < pblk or p >= pblk + count) continue;

            if (slot.dirty) {
                slot.dirty = false;
                self.ndirty -= 1;
            }
            slot.pblk = null;
        }
    }

    /// Reserve a cache slot for the given physical block,
    ///
    /// When cache slots are full, the least-recently-used slot is evicted to the device.
    /// Returns the index of the reserved cache slot.
    fn reserve(self: *BlockCache, pblk: u64) fs.Error!usize {
        const base = getBaseOfSet(pblk);
        var victim: usize = base;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.slots[base .. base + nways], base..) |*slot, i| {
            if (slot.isused()) {
                if (slot.stamp < oldest) {
                    oldest = slot.stamp;
                    victim = i;
                }
            } else {
                victim = i;
                break;
            }
        }

        const slot = &self.slots[victim];
        if (slot.dirty) {
            try self.device.writeBlocks(self.lbaof(slot.pblk.?), self.dataof(victim));
            slot.dirty = false;
            self.ndirty -= 1;
        }
        slot.pblk = pblk;
        self.touch(victim);

        return victim;
    }

    /// Get a reference to the block cache.
    fn dataof(self: *BlockCache, index: usize) []u8 {
        return self.data[index * self.block_size ..][0..self.block_size];
    }

    /// Get an LBA of the physiical block for the block device.
    fn lbaof(self: *BlockCache, pblk: u64) u64 {
        return pblk * self.block_size / self.device.getBlockSize();
    }

    /// Find a cache slot containing the specified physical block.
    fn find(self: *BlockCache, pblk: u64) ?usize {
        const base = getBaseOfSet(pblk);
        for (self.slots[base .. base + nways], base..) |*slot, i| {
            if (slot.pblk == pblk) return i;
        }
        return null;
    }

    /// Get the index of the first slot in the set that the given block maps to.
    fn getBaseOfSet(pblk: u64) usize {
        // Number of bits to index a set.
        const set_bits = std.math.log2(nsets);
        // Multiplier of the Fibonacci hashing.
        const hash_multiplier = 0x9E3779B97F4A7C15;

        const set = (pblk *% hash_multiplier) >> (64 - set_bits);
        return set * nways;
    }

    /// Update the access timestamp for the given cache slot.
    fn touch(self: *BlockCache, index: usize) void {
        self.clock +%= 1;
        self.slots[index].stamp = self.clock;
    }
};

// =============================================================
// Block Groups

/// Get the block group number that the physical block belongs to.
fn blockGroup(self: *const Self, pblk: u64) usize {
    return @intCast((pblk - self.info.first_data_block) / self.info.blocks_per_group);
}

/// Get the index of the physical block within its block group.
fn blockIndex(self: *const Self, pblk: u64) usize {
    return @intCast((pblk - self.info.first_data_block) % self.info.blocks_per_group);
}

/// Get the first physical block of the block group.
fn groupFirstBlock(self: *const Self, group: usize) u64 {
    return @as(u64, self.info.first_data_block) + group * self.info.blocks_per_group;
}

/// Get the number of blocks in the block group.
fn groupBlockCount(self: *const Self, group: usize) u64 {
    return @min(self.info.blocks_per_group, self.sb.blocksCount() - self.groupFirstBlock(group));
}

/// Get the block group number that the inode belongs to.
fn inodeGroup(self: *const Self, inum: u64) usize {
    return @intCast((inum - 1) / self.info.inodes_per_group);
}

// =============================================================
// Inode I/O

const Position = struct {
    /// Physical block number within the filesystem.
    block: usize,
    /// Offset in bytes within the block.
    offset: usize,
};

/// Calculate the position of inode.
fn inodePos(self: *const Self, inode: u32) fs.Error!Position {
    if (inode == 0 or inode > self.sb.inodes_count) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    const group = self.inodeGroup(inode);
    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    const index = (inode - 1) % self.info.inodes_per_group;
    const offset = index * self.info.inode_size;
    const table = self.gdts[group].inodeTable();
    return .{
        .block = table + offset / self.info.block_size,
        .offset = offset % self.info.block_size,
    };
}

/// Read inode from disk.
fn readInode(self: *Self, inode: u32) fs.Error!Inode {
    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    const pos = try self.inodePos(inode);
    try self.cache.read(pos.block, buf);

    var node = std.mem.zeroes(Inode);
    const len = @min(self.info.inode_size, @sizeOf(Inode));
    @memcpy(std.mem.asBytes(&node)[0..len], buf[pos.offset..][0..len]);
    return node;
}

/// Write inode to disk.
fn writeInode(self: *Self, inode: u32, img: *const Inode) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    const pos = try self.inodePos(inode);
    try self.cache.read(pos.block, buf);

    rtt.expect(@sizeOf(Inode) <= 128); // don't overwrite extended field of inode
    const len = @min(self.info.inode_size, @sizeOf(Inode));
    @memcpy(buf[pos.offset..][0..len], std.mem.asBytes(img)[0..len]);
    try self.cache.write(pos.block, buf);
}

/// Initialize an inode slot on disk.
fn initInodeSlot(self: *Self, inode: u32, img: *const Inode) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    const pos = try self.inodePos(inode);
    try self.cache.read(pos.block, buf);

    const slot = buf[pos.offset..][0..self.info.inode_size];
    @memset(slot, 0);
    @memcpy(slot[0..@sizeOf(Inode)], std.mem.asBytes(img));

    if (self.info.inode_size > @sizeOf(Inode)) {
        const excap = self.info.inode_size - @sizeOf(Inode);
        const now = try secs(.now());
        const isize_want = if (self.sb.want_extra_isize == 0) @sizeOf(Inode.Extra) else self.sb.want_extra_isize;
        const extra = Inode.Extra{
            .extra_isize = @min(isize_want, excap),
            .checksum_hi = 0,
            .ctime_extra = 0,
            .mtime_extra = 0,
            .atime_extra = 0,
            .crtime = now,
            .crtime_extra = 0,
            .version_hi = 0,
            .projid = 0,
        };
        const n = @min(excap, @sizeOf(Inode.Extra));
        @memcpy(slot[@sizeOf(Inode)..][0..n], std.mem.asBytes(&extra)[0..n]);
    }

    try self.cache.write(pos.block, buf);
}

/// Set the target of a symlink for the inode.
///
/// When the target string does not fit inline, new data block is allocated, in `group` if possible.
fn setInodeSymlink(self: *Self, inode: *Inode, target: []const u8, group: usize) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const inline_max_len = @sizeOf(@TypeOf(inode.block));
    const len = target.len;
    if (len >= self.info.block_size) {
        return fs.Error.Unsupported;
    }

    if (len < inline_max_len) {
        @memcpy(std.mem.asBytes(&inode.block)[0..len], target[0..len]);
        inode.setBlocks(0);
        inode.flags.extents = false;
    } else {
        const tmp = try self.allocator.alloc(u8, self.info.block_size);
        defer self.allocator.free(tmp);
        @memset(tmp, 0);
        const data = try self.allocBlock(group);
        errdefer self.freeBlock(data) catch {};
        @memcpy(tmp[0..len], target[0..len]);
        try self.cache.write(data, tmp);

        const ehdr = inode.extentHeader();
        ehdr.* = .{
            .entries = 1,
            .max = max_inline_extents,
            .depth = 0,
        };
        const extents = inode.extents();
        extents[0] = .{ .leaf = .{
            .block = 0,
            .len = 1,
            .start_hi = @truncate(data >> 32),
            .start_lo = @truncate(data >> 0),
        } };

        inode.setBlocks(1 * self.info.iblock_unit);
    }

    inode.setSize(len);
}

// =============================================================
// Block Allocation

/// Read block bitmap for the given block group.
fn readBlockBitmap(self: *Self, group: usize) fs.Error!Bitmap {
    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    errdefer self.allocator.free(buf);
    try self.cache.read(self.gdts[group].blockBitmap(), buf);
    return .{ .data = buf };
}

/// Write block bitmap for the given block group.
fn writeBlockBitmap(self: *Self, group: usize, bitmap: *const Bitmap) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    try self.cache.write(self.gdts[group].blockBitmap(), bitmap.data);
}

/// Allocate a block respecting the requested block group.
///
/// When the requested group has no free blocks, searches the remaining groups.
fn allocBlock(self: *Self, want_group: usize) fs.Error!u64 {
    rtt.expect(self.lock.isLocked());

    const blocks = try self.allocBlocks(want_group, 1);
    return blocks.start;
}

/// Allocate contiguous physical blocks respecting the requested block group.
///
/// When the requested group has no free blocks, searches the remaining groups.
///
/// Returns the range of allocated physical blocks.
/// Range can be shorter than the requested block count,
/// but ensures at least one block is allocated if available.
///
/// TODO: should prefer blocks adjacent to the existing last blocks.
fn allocBlocks(self: *Self, want_group: usize, max: u32) fs.Error!Range {
    rtt.expect(self.lock.isLocked());
    rtt.expect(max > 0);

    if (want_group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    for (0..self.gdts.len) |i| {
        const group = (want_group + i) % self.gdts.len;
        if (self.gdts[group].freeBlocksCount() == 0) {
            continue;
        }

        var bitmap = try self.readBlockBitmap(group);
        defer bitmap.deinit(self.allocator);

        const limit = self.groupBlockCount(group);
        if (bitmap.findFirstFree(self.hints[group].block, limit)) |index| {
            var count: u32 = 1;
            while (count < max and index + count < limit and !bitmap.isset(index + count)) {
                count += 1;
            }
            try self.markBlocks(group, &bitmap, index, count, .alloc);
            self.hints[group].block = index + count;

            return .{ .start = self.groupFirstBlock(group) + index, .len = count };
        }
    }
    return fs.Error.NoSpace;
}

/// Free a physical block by updating block bitmap and free block counts.
fn freeBlock(self: *Self, pblk: u64) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    return self.freeBlocks(pblk, 1);
}

/// Free physical blocks by updating block bitmap and free block counts.
///
/// Blocks can cross different block groups.
fn freeBlocks(self: *Self, pblk: u64, count: u32) fs.Error!void {
    rtt.expect(self.lock.isLocked());
    rtt.expect(count > 0);

    if (pblk < self.info.first_data_block or pblk + count > self.sb.blocksCount()) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    var remaining = count;
    while (remaining > 0) {
        const done = count - remaining;
        const group = self.blockGroup(pblk + done);
        if (group >= self.gdts.len) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        }
        const index = self.blockIndex(pblk + done);
        const n = @min(remaining, self.groupBlockCount(group) - index);

        var bitmap = try self.readBlockBitmap(group);
        defer bitmap.deinit(self.allocator);
        for (0..n) |i| if (!bitmap.isset(index + i)) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        };
        try self.markBlocks(group, &bitmap, index, n, .free);
        self.cache.discard(pblk + done, n);

        remaining -= n;
    }
}

/// Change the state of the blocks in the bitmap, and sync the bitmap and free block counts to disk.
///
/// The counts are updated in the block group descriptor and the superblock.
fn markBlocks(self: *Self, group: usize, bitmap: *Bitmap, index: usize, size: usize, comptime op: enum { alloc, free }) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const gdt = &self.gdts[group];
    const sb = self.sb;

    // Update in-memory state.
    switch (op) {
        .alloc => {
            if (gdt.freeBlocksCount() < size or sb.freeBlocksCount() < size) {
                @branchHint(.unlikely);
                return fs.Error.CorruptedData;
            }
            for (0..size) |i| rtt.expect(!bitmap.isset(index + i));
            for (0..size) |i| bitmap.set(index + i);
            gdt.setFreeBlocksCount(gdt.freeBlocksCount() - size);
            sb.setFreeBlocksCount(sb.freeBlocksCount() - size);
        },
        .free => {
            self.hints[group].block = @min(self.hints[group].block, index);
            for (0..size) |i| rtt.expect(bitmap.isset(index + i));
            for (0..size) |i| bitmap.unset(index + i);
            gdt.setFreeBlocksCount(gdt.freeBlocksCount() + size);
            sb.setFreeBlocksCount(sb.freeBlocksCount() + size);
        },
    }

    // Sync to disk.
    try self.writeBlockBitmap(group, bitmap);
    self.markMetaDirty(group);
}

// =============================================================
// inode Allocation

/// Read inode bitmap for the given block group.
fn readInodeBitmap(self: *Self, group: usize) fs.Error!Bitmap {
    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    errdefer self.allocator.free(buf);
    try self.cache.read(self.gdts[group].inodeBitmap(), buf);
    return .{ .data = buf };
}

/// Write inode bitmap for the given block group.
fn writeInodeBitmap(self: *Self, group: usize, bitmap: *const Bitmap) fs.Error!void {
    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    try self.cache.write(self.gdts[group].inodeBitmap(), bitmap.data);
}

/// Allocate an inode in the given block group.
///
/// When the requested group has no free inodes, searches the remaining groups.
fn allocInode(self: *Self, want_group: usize) fs.Error!u32 {
    rtt.expect(self.lock.isLocked());

    if (want_group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    for (0..self.gdts.len) |i| {
        const group = (want_group + i) % self.gdts.len;
        if (self.gdts[group].freeInodesCount() == 0) {
            continue;
        }

        var bitmap = try self.readInodeBitmap(group);
        defer bitmap.deinit(self.allocator);

        if (bitmap.findFirstFree(self.hints[group].inode, self.info.inodes_per_group)) |index| {
            try self.markInode(group, &bitmap, index, .alloc);
            self.hints[group].inode = index + 1;
            return @intCast(group * self.info.inodes_per_group + index + 1);
        }
    }
    return fs.Error.NoSpace;
}

/// Free an inode and update the inode bitmap and free inode counts.
fn freeInode(self: *Self, inode: u64) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (inode == 0) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    const i = inode - 1;
    const group = i / self.info.inodes_per_group;
    const index = i % self.info.inodes_per_group;
    if (group >= self.gdts.len) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    var bitmap = try self.readInodeBitmap(group);
    defer bitmap.deinit(self.allocator);
    if (!bitmap.isset(index)) {
        @branchHint(.unlikely);
        return fs.Error.CorruptedData;
    }

    try self.markInode(group, &bitmap, index, .free);
}

/// Change the state of the inode in the bitmap, and sync the bitmap and free inode counts to disk.
///
/// The counts are updated in the block group descriptor and the superblock.
///
/// TODO: merge with `markBlock`.
fn markInode(self: *Self, group: usize, bitmap: *Bitmap, index: usize, comptime op: enum { alloc, free }) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const gdt = &self.gdts[group];
    const sb = self.sb;

    // Update in-memory state.
    switch (op) {
        .alloc => {
            if (gdt.freeInodesCount() == 0 or sb.freeInodesCount() == 0) {
                @branchHint(.unlikely);
                return fs.Error.CorruptedData;
            }
            rtt.expect(!bitmap.isset(index));
            bitmap.set(index);
            gdt.setFreeInodesCount(gdt.freeInodesCount() - 1);
            sb.setFreeInodesCount(sb.freeInodesCount() - 1);
        },
        .free => {
            rtt.expect(bitmap.isset(index));
            self.hints[group].inode = @min(self.hints[group].inode, index);
            bitmap.unset(index);
            gdt.setFreeInodesCount(gdt.freeInodesCount() + 1);
            sb.setFreeInodesCount(sb.freeInodesCount() + 1);
        },
    }

    // Sync to disk.
    try self.writeInodeBitmap(group, bitmap);
    self.markMetaDirty(group);
}

/// Release all blocks and the inode of the unlinked file.
fn releaseInode(self: *Self, inode: *InodeImpl) fs.Error!void {
    rtt.expect(self.lock.isLocked());
    rtt.expect(inode.unlinked);

    var img = &inode.img;

    // Update inode size and deletion time.
    img.setSize(0);
    img.dtime = try secs(.now());

    // Drop extents and release associated blocks.
    if (img.flags.extents) {
        try self.truncateExtents(inode, 0); // inode is flushed here
    } else if (img.blocks() != 0) {
        return fs.Error.Unsupported;
    } else {
        try inode.store(img);
    }

    // Release inode.
    try self.freeInode(inode.common.number);

    // Update directory count.
    if (inode.common.ftype == .directory) {
        const dgroup = self.inodeGroup(inode.common.number);
        try self.updateDirCount(dgroup, .dec);
    }
}

// =============================================================
// Directory Entry

/// Append the inode to the directory.
fn addDirEntry(self: *Self, dir: *InodeImpl, name: []const u8, ino: u32, ftype: fs.FileType) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (name.len == 0 or name.len > 255) {
        return fs.Error.InvalidArgument;
    }
    if (dir.img.flags.hindex) {
        return fs.Error.Unsupported;
    }

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);

    // Check if there's room in the existing blocks.
    const nblocks = dir.img.size() / self.info.block_size;
    const needed = DirEntry.length(name);
    for (0..nblocks) |lblk| {
        const pblk = switch (try self.getPhysBlock(&dir.img, lblk)) {
            .mapped => |pblk| pblk,
            .uninit, .hole => continue,
        };
        try self.cache.read(pblk, buf);

        var iter = DirEntry.Iterator.init(buf);
        if (try iter.nextEmptySlot(needed)) |entry| {
            const used = entry.used();
            const total = entry.reclen;
            const new = if (used == 0) entry else blk: {
                entry.reclen = @intCast(used);
                break :blk util.ptradd(*DirEntry, entry, used);
            };
            new.init(ino, @intCast(total - used), name, .from(ftype));

            return self.cache.write(pblk, buf);
        }
    }

    // No room in the existing blocks. Append a new block to the directory.
    const reclen = std.math.cast(u16, self.info.block_size) orelse {
        return fs.Error.Unsupported;
    };
    const lblk = std.math.cast(u32, nblocks) orelse {
        return fs.Error.Unsupported;
    };
    const pblk = try self.allocBlock(self.inodeGroup(dir.common.number));
    errdefer self.freeBlock(pblk) catch unreachable;

    // Write the directory entry first.
    @memset(buf, 0);
    const dent = util.ptradd(*DirEntry, buf, 0);
    dent.init(ino, reclen, name, .from(ftype));
    try self.cache.write(pblk, buf);

    // Then make it reachable from the directory inode.
    var img = dir.img;
    try self.insertExtent(&img, .init(lblk, pblk, 1, false));
    img.setBlocks(img.blocks() + self.info.iblock_unit);
    const new_size = (nblocks + 1) * self.info.block_size;
    img.setSize(new_size);
    try dir.store(&img);
    dir.common.size = new_size;
}

/// Remove the directory entry that has the given name and points to `ino`.
///
/// The space of the removed entry is merged into the previous entry in the same block.
/// If the entry is the first one in the block, it's just marked as unused.
fn removeDirEntry(self: *Self, dir: *InodeImpl, name: []const u8, ino: u32) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (dir.img.flags.hindex) {
        return fs.Error.Unsupported;
    }

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);

    const nblocks = dir.img.size() / self.info.block_size;
    for (0..nblocks) |lblk| {
        const pblk = switch (try self.getPhysBlock(&dir.img, lblk)) {
            .mapped => |pblk| pblk,
            .uninit, .hole => continue,
        };
        try self.cache.read(pblk, buf);

        var prev: ?*DirEntry = null;
        var iter = DirEntry.Iterator.init(buf);
        while (try iter.next()) |entry| : (prev = entry) {
            if (entry.inode != ino or !std.mem.eql(u8, name, entry.name())) {
                continue;
            }

            if (prev) |p| {
                p.reclen += entry.reclen;
            } else {
                entry.inode = ninode_noexist;
            }
            return self.cache.write(pblk, buf);
        }
    }

    return fs.Error.NotFound;
}

/// Makes the directory entry named `name` that points to `ino` point to `new_ino`.
fn replaceDirEntry(self: *Self, dir: *InodeImpl, name: []const u8, ino: u32, new_ino: u32, ftype: fs.FileType) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (dir.img.flags.hindex) {
        return fs.Error.Unsupported;
    }

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);

    const nblocks = dir.img.size() / self.info.block_size;
    for (0..nblocks) |lblk| {
        const pblk = switch (try self.getPhysBlock(&dir.img, lblk)) {
            .mapped => |pblk| pblk,
            .uninit, .hole => continue,
        };
        try self.cache.read(pblk, buf);

        var iter = DirEntry.Iterator.init(buf);
        while (try iter.next()) |entry| {
            if (entry.inode != ino or !std.mem.eql(u8, name, entry.name())) {
                continue;
            }

            entry.inode = new_ino;
            entry.filetype = .from(ftype);
            return self.cache.write(pblk, buf);
        }
    }

    return fs.Error.NotFound;
}

/// Make the directory entry of `dir` for ".." point to the new `parent` inode.
fn setParentEntry(self: *Self, dir: *InodeImpl, parent: u32) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    // Directory entries for "." and ".." are placed at the beginning.
    const pblk = switch (try self.getPhysBlock(&dir.img, 0)) {
        .mapped => |pblk| pblk,
        .uninit, .hole => return fs.Error.CorruptedData,
    };
    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    try self.cache.read(pblk, buf);

    var iter = DirEntry.Iterator.init(buf);
    while (try iter.next()) |entry| {
        if (entry.isUsed() and std.mem.eql(u8, "..", entry.name())) {
            entry.inode = parent;
            return self.cache.write(pblk, buf);
        }
    }

    return fs.Error.CorruptedData;
}

/// Initialize a physical block at `pblk` for a new directory `ino`.
///
/// New directory entries for "." and ".." are initialized here.
fn initDirBlock(self: *Self, pblk: u64, ino: u32, parent: u32) fs.Error!void {
    const block_size = std.math.cast(u16, self.info.block_size) orelse {
        return fs.Error.Unsupported;
    };
    const dot_len: u16 = @intCast(DirEntry.length("."));

    const buf = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(buf);
    @memset(buf, 0);

    const dot_entry = util.ptradd(*DirEntry, buf, 0);
    const dotdot_entry = util.ptradd(*DirEntry, buf, dot_len);
    dot_entry.init(ino, dot_len, ".", .dir);
    dotdot_entry.init(parent, block_size - dot_len, "..", .dir);

    try self.cache.write(pblk, buf);
}

/// Update the number of directories in the group.
fn updateDirCount(self: *Self, group: usize, comptime op: enum { inc, dec }) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const gdt = &self.gdts[group];
    const count = gdt.usedDirsCount();
    switch (op) {
        .inc => {
            gdt.setUsedDirsCount(count + 1);
        },
        .dec => {
            if (count == 0) {
                @branchHint(.unlikely);
                return fs.Error.CorruptedData;
            }
            gdt.setUsedDirsCount(count - 1);
        },
    }
    self.meta.dirty_gdts.set(group);
}

// =============================================================
// Extent Tree

/// State of logical block to physical block mapping.
const ExtentState = union(enum) {
    /// The logical block is mapped to this physical block.
    mapped: u64,
    /// The logical block is mapped to this physical block, but data content is not initialized yet.
    uninit: u64,
    /// The logical block is not mapped.
    hole,
};

const ExtentStateRange = struct {
    /// State of the logical to physical mapping.
    state: ExtentState,
    /// Length of the blocks starting from the queried logical block.
    len: usize,
};

/// Calculate the maximum number of extents that fit in a block.
fn blockExtentCap(self: *const Self) u16 {
    return @intCast(ExtentHeader.capacity(.block, self.info.block_size));
}

/// Resolve a mapping of a single logical block to physical block number.
fn getPhysBlock(self: *Self, inode: *const Inode, lblk: usize) fs.Error!ExtentState {
    const result = try self.getMapState(inode, lblk);
    return result.state;
}

/// Resolve a mapping of logical block and get the contiguous range state.
fn getMapState(self: *Self, inode: *const Inode, lblk: usize) fs.Error!ExtentStateRange {
    if (lblk > std.math.maxInt(u32)) {
        @branchHint(.unlikely);
        return fs.Error.InvalidArgument;
    }

    var path = try self.traverseExtents(inode, lblk);
    defer path.deinit();

    const ncont_max: usize = std.math.maxInt(u32) + 1;
    const leaf = path.leaf() orelse return .{
        .state = .hole,
        .len = (path.nextMappedBlock() orelse ncont_max) - lblk,
    };
    const offset = lblk - leaf.block;

    if (offset >= leaf.length()) {
        return .{
            .state = .hole,
            .len = (path.nextMappedBlock() orelse ncont_max) - lblk,
        };
    }
    if (leaf.isuninit()) {
        return .{
            .state = .{ .uninit = leaf.start() + offset },
            .len = leaf.length() - offset,
        };
    } else {
        return .{
            .state = .{ .mapped = leaf.start() + offset },
            .len = leaf.length() - offset,
        };
    }
}

/// Insert the leaf extent into the inode's extent tree.
///
/// inode block count for the mapped data block is NOT updated.
fn insertExtent(self: *Self, inode: *Inode, extent: ExtentNode.Leaf) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const lblk = extent.block;
    const pblk = extent.start();

    while (true) {
        var path = try self.traverseExtents(inode, lblk);
        defer path.deinit();

        // Check if the leaf extent can be extended.
        const node = &path.nodes[path.depth];
        if (path.leaf()) |leaf| {
            if (lblk < leaf.block + leaf.length()) {
                return fs.Error.CorruptedData; // already mapped
            }

            if (!leaf.isuninit() and !extent.isuninit() and
                leaf.block + leaf.length() == lblk and
                leaf.start() + leaf.length() == pblk and
                leaf.length() <= ExtentNode.Leaf.max_len - extent.length())
            {
                leaf.len += extent.length();
                if (node.pblk) |p| {
                    try self.cache.write(p, node.buf);
                }
                return;
            }
        }

        // Add new leaf extent entry in the found space.
        var ehdr = path.header(path.depth);
        const max = if (path.depth == 0) max_inline_extents else self.blockExtentCap();
        const next: u16 = if (path.nodes[path.depth].pos) |pos| pos + 1 else 0;
        if (ehdr.entries < @min(ehdr.max, max)) {
            // Move the existing leaves to make space for the new one.
            const leaves = path.extents(path.depth);
            @memmove(leaves[next + 1 .. ehdr.entries + 1], leaves[next..ehdr.entries]);

            // Insert the new leaf.
            leaves[next].leaf = extent;
            ehdr.entries += 1;
            if (node.pblk) |p| {
                try self.cache.write(p, node.buf);
            }

            // When inserting at the beginning, update the index extents.
            if (next == 0) {
                for (0..path.depth) |l| {
                    const level: u16 = @intCast(l);
                    path.extents(level)[0].index.block = lblk;
                    if (path.nodes[level].pblk) |p| {
                        try self.cache.write(p, path.nodes[level].buf);
                    }
                }
            }
            return;
        }

        // No room in leaf for new extent. Find non-leaves.
        var level = path.depth;
        const found = blk: while (level > 0) {
            level -= 1;
            ehdr = path.header(level);

            const capacity = if (level == 0) max_inline_extents else self.blockExtentCap();
            if (ehdr.entries < @min(ehdr.max, capacity)) {
                break :blk true;
            }
        } else false;

        // No room in any level. Grow the tree by one to make space in root.
        if (!found) {
            try self.growExtentTree(inode, self.blockGroup(pblk));
            continue;
        }

        // Found available space in a non-leaf `level`.
        rtt.expect(path.depth > 0);
        const can_insert = for (level + 1..path.depth + 1) |l| {
            const at = if (path.nodes[l].pos) |p| p + 1 else 0;
            if (at != path.header(@intCast(l)).entries) {
                break false;
            }
        } else true;
        if (can_insert) {
            // All nodes in the path is at left. Just insert the new branch.
            return self.addExtentBranch(inode, &path, level, extent);
        } else {
            // Split the extents.
            try self.splitExtentBranch(inode, &path, level, self.blockGroup(pblk));
            continue;
        }
    }
}

/// Grow the inode's extent tree.
///
/// All entries in the root are moved to a newly allocated block (in `group` if possible),
/// and only one extent is placed in the root that points to the moved block extent.
///
/// Depth of the tree is increased by one.
fn growExtentTree(self: *Self, inode: *Inode, group: usize) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    // Record the first logical block to cover.
    const old_ehdr = inode.extentHeader();
    rtt.expect(old_ehdr.entries > 0);
    const first_lblk = inode.extents()[0].leaf.block;

    if (old_ehdr.depth >= max_extent_depth) {
        return fs.Error.NoSpace;
    }

    // Allocate new block for the moved block extents.
    const tmp = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(tmp);
    const new = try self.allocBlock(group);
    errdefer self.freeBlock(new) catch {};

    // Copy the root inline extent to the newly allocated block.
    const size_to_copy = inode.block.len * @sizeOf(u32);
    @memcpy(tmp[0..size_to_copy], std.mem.asBytes(&inode.block)[0..size_to_copy]);
    @memset(tmp[size_to_copy..], 0);

    // Update maximum entries for the moved block extents.
    const block_ehdr: *ExtentHeader = @ptrCast(@alignCast(tmp.ptr));
    block_ehdr.max = @intCast(self.blockExtentCap());
    try self.cache.write(new, tmp);

    // Place single inline extent that points to the new block extent.
    const inline_ehdr = inode.extentHeader();
    inline_ehdr.entries = 1;
    inline_ehdr.depth += 1;
    const inline_extents = util.ptradd([*]ExtentNode, &inode.block, @sizeOf(ExtentHeader));
    inline_extents[0].index = .{
        .block = first_lblk,
        .leaf_lo = @truncate(new),
        .leaf_hi = @truncate(new >> 32),
    };
    inode.setBlocks(inode.blocks() + 1 * self.info.iblock_unit);
}

/// Add an extent branch to the tree at the given level that maps the logical block to physical block.
///
/// Caller must flush the inode inline extent when `level == 0`.
fn addExtentBranch(self: *Self, inode: *Inode, path: *const TraverseResult, level: u16, extent: ExtentNode.Leaf) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const lblk = extent.block;
    const pblk = extent.start();
    const tmp = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(tmp);

    var blocks: [max_extent_depth]u64 = undefined;
    var nblocks: usize = 0;
    errdefer for (0..nblocks) |i| self.freeBlock(blocks[i]) catch {};

    // Construct from leaf to root direction.
    var child: usize = undefined;
    for (0..path.depth - level) |d| {
        @memset(tmp, 0);

        const ehdr: *ExtentHeader = @ptrCast(@alignCast(tmp.ptr));
        ehdr.* = .{
            .entries = 1,
            .max = self.blockExtentCap(),
            .depth = @intCast(d),
        };

        const extents = util.ptradd([*]ExtentNode, tmp, @sizeOf(ExtentHeader));
        extents[0] = if (d == 0) .{
            .leaf = extent,
        } else .{ .index = .{
            .block = lblk,
            .leaf_lo = @truncate(child),
            .leaf_hi = @truncate(child >> 32),
        } };

        child = try self.allocBlock(self.blockGroup(pblk));
        blocks[nblocks] = child;
        nblocks += 1;
        try self.cache.write(child, tmp);
    }

    // Insert the constructed branch.
    const ehdr = path.header(level);
    const entries = path.extents(level);
    const at: usize = if (path.nodes[level].pos) |pos| pos + 1 else 0;
    @memmove(entries[at + 1 .. ehdr.entries + 1], entries[at..ehdr.entries]);
    entries[at] = .{ .index = .{
        .block = lblk,
        .leaf_lo = @truncate(child),
        .leaf_hi = @truncate(child >> 32),
    } };
    ehdr.entries += 1;

    if (path.nodes[level].pblk) |p| {
        try self.cache.write(p, path.nodes[level].buf);
    }

    // Update inode block count.
    const nadded = path.depth - level;
    inode.setBlocks(inode.blocks() + nadded * self.info.iblock_unit);
}

/// Split extents below `level` so that a new extent can be inserted to the leaf.
///
/// Physical block for new block extents are allocated from `group` if possible.
/// Position to split the child at is not defined.
fn splitExtentBranch(self: *Self, inode: *Inode, path: *const TraverseResult, level: u16, group: usize) fs.Error!void {
    rtt.expect(self.lock.isLocked());
    rtt.expect(path.depth > level);

    const tmp = try self.allocator.alloc(u8, self.info.block_size);
    defer self.allocator.free(tmp);
    @memset(tmp, 0);

    var parent_updated = false;
    const new = try self.allocBlock(group);
    errdefer if (!parent_updated) self.freeBlock(new) catch {};

    const new_ehdr: *ExtentHeader = @ptrCast(@alignCast(tmp.ptr));
    const parent_ehdr = path.header(level);
    const child_ehdr = path.header(level + 1);
    const parent_at = (path.nodes[level].pos orelse 0) + 1;
    const child_at = child_ehdr.entries / 2;
    const new_extents = util.ptradd([*]ExtentNode, tmp, @sizeOf(ExtentHeader));
    const parent_extents = path.extents(level);
    const child_extents = path.extents(level + 1);
    rtt.expect(child_at != 0 and child_at != child_ehdr.entries);

    // Copy the child extent entries to the new block.
    @memcpy(new_extents[0 .. child_ehdr.entries - child_at], child_extents[child_at..child_ehdr.entries]);

    // Update new extent header.
    new_ehdr.* = .{
        .entries = @intCast(child_ehdr.entries - child_at),
        .max = self.blockExtentCap(),
        .depth = child_ehdr.depth,
    };

    // Update child extent header.
    child_ehdr.entries = child_at;

    // Insert new extent to parent that points to the new block.
    @memmove(
        parent_extents[parent_at + 1 .. parent_ehdr.entries + 1],
        parent_extents[parent_at..parent_ehdr.entries],
    );
    parent_extents[parent_at] = .{ .index = .{
        .block = new_extents[0].leaf.block,
        .leaf_lo = @truncate(new >> 0),
        .leaf_hi = @truncate(new >> 32),
    } };
    parent_ehdr.entries += 1;

    // Flush modifications in order: new, parent, child.
    try self.cache.write(new, tmp);
    if (path.nodes[level].pblk) |p| {
        try self.cache.write(p, path.nodes[level].buf);
        parent_updated = true;
    }
    if (path.nodes[level + 1].pblk) |p| {
        try self.cache.write(p, path.nodes[level + 1].buf);
    }

    // Update inode block count.
    inode.setBlocks(inode.blocks() + 1 * self.info.iblock_unit);
}

/// Convert the uninitialized extent that maps `lblk` to initialized state.
fn convertExtentInit(self: *Self, inode: *Inode, lblk: u32) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    var path = try self.traverseExtents(inode, lblk);
    defer path.deinit();

    const leaf = path.leaf() orelse unreachable;
    const orig = leaf.*;
    const offset = lblk - orig.block;
    rtt.expect(leaf.isuninit());

    // Update the first extent entry.
    if (offset == 0) {
        leaf.len = 1;
        rtt.expect(!leaf.isuninit());
    } else {
        leaf.len = @intCast(offset + ExtentNode.Leaf.max_len);
        rtt.expect(leaf.isuninit());
    }
    if (path.nodes[path.depth].pblk) |p| {
        try self.cache.write(p, path.nodes[path.depth].buf);
    }

    // Insert the rest of extent.
    if (offset != 0) {
        try self.insertExtent(inode, .init(
            lblk,
            orig.start() + offset,
            1,
            false,
        ));
    }
    if (offset + 1 < orig.length()) {
        const size = orig.length() - (offset + 1);
        try self.insertExtent(inode, .init(
            lblk + 1,
            orig.start() + offset + 1,
            @intCast(size),
            true,
        ));
    }
}

const TraverseNode = struct {
    /// Physical block number that holds this extent node.
    pblk: ?u64,
    /// Content of the extents, starting from extent header.
    buf: []u8,
    /// Last entry index whose first block satisfies `<= lblk`.
    /// null if `lblk` is less than the first entry.
    pos: ?u16,
};

/// Result of traversing the extent tree.
const TraverseResult = struct {
    /// Nodes from the root to the leaf. 0 is the root.
    nodes: []TraverseNode,
    /// Initial depth of the extent tree. Length of `nodes` is `depth + 1`.
    depth: u16,
    /// Allocator that owns nodes.
    allocator: Allocator,

    pub fn deinit(self: *TraverseResult) void {
        for (self.nodes) |node| {
            if (node.pblk) |_| {
                self.allocator.free(node.buf);
            }
        }
        self.allocator.free(self.nodes);
    }

    /// Last leaf extent starting at or before the traversed logical block.
    ///
    /// The leaf may or may not cover the logical block.
    pub fn leaf(self: *const TraverseResult) ?*ExtentNode.Leaf {
        const node = self.nodes[self.depth];
        const pos = node.pos orelse return null;
        const entries = util.ptradd([*]ExtentNode, node.buf, @sizeOf(ExtentHeader));
        return &entries[pos].leaf;
    }

    /// Get the logical block number of the next mapped block after the given path.
    pub fn nextMappedBlock(self: *const TraverseResult) ?u32 {
        var level = self.depth + 1;
        while (level > 0) {
            level -= 1;
            const next: u16 = if (self.nodes[level].pos) |pos| pos + 1 else 0;
            if (next < self.header(level).entries) {
                return self.extents(level)[next].block();
            }
        }
        return null;
    }

    /// Get the array of extent entries at the given level. 0 is the root.
    pub fn extents(self: *const TraverseResult, level: u16) [*]ExtentNode {
        return util.ptradd([*]ExtentNode, self.nodes[level].buf, @sizeOf(ExtentHeader));
    }

    /// Get the extent header at the given level. 0 is the root.
    pub fn header(self: *const TraverseResult, level: u16) *ExtentHeader {
        return @ptrCast(@alignCast(self.nodes[level].buf.ptr));
    }
};

/// Traverse the extent tree of the inode.
fn traverseExtents(self: *Self, inode: *const Inode, lblk: usize) fs.Error!TraverseResult {
    if (!inode.flags.extents) {
        @branchHint(.unlikely);
        return fs.Error.Unsupported;
    }

    const cap_block = ExtentHeader.capacity(.block, self.info.block_size);
    const cap_inline = ExtentHeader.capacity(.inode, self.info.block_size);
    var cap = cap_inline;

    var ehdr: *const ExtentHeader = @ptrCast(&inode.block);
    const init_depth = ehdr.depth;
    if (init_depth > max_extent_depth) {
        return fs.Error.CorruptedData;
    }

    const nodes = try self.allocator.alloc(TraverseNode, init_depth + 1);
    @memset(nodes, std.mem.zeroes(TraverseNode));
    errdefer {
        for (nodes) |node| if (node.pblk) |_| {
            self.allocator.free(node.buf);
        };
        self.allocator.free(nodes);
    }

    var depth = init_depth;
    var pblk: ?u64 = null;
    var buf: []u8 = @constCast(std.mem.asBytes(&inode.block));
    while (true) : (depth -= 1) {
        const node = &nodes[init_depth - depth];
        node.buf = buf;
        node.pblk = pblk;

        var cand: ?*const ExtentNode = null;
        var iter = try ehdr.iter(cap);
        if (ehdr.depth != depth) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        }

        // Find the lower bound.
        while (iter.peek()) |ext| : (cand = iter.next()) {
            if (depth > 0) {
                const idx = &ext.index;
                if (idx.block > lblk) break;
                pblk = idx.next();
            } else {
                const leaf = &ext.leaf;
                if (leaf.block > lblk) break;
                pblk = leaf.start();
            }
        }
        cap = cap_block;

        // Calculate the position of the candidate within the extent array.
        if (cand) |c| {
            const offset = @intFromPtr(c) - (@intFromPtr(ehdr) + @sizeOf(ExtentHeader));
            node.pos = @intCast(offset / @sizeOf(ExtentNode));
            if (depth == 0) break;
        } else {
            node.pos = null;
            if (depth == 0) break;
            const first = iter.peek() orelse return fs.Error.CorruptedData;
            pblk = first.index.next();
        }

        // Read the next level of the extent tree.
        buf = try self.allocator.alloc(u8, self.info.block_size);
        errdefer self.allocator.free(buf);
        try self.cache.read(pblk.?, buf);
        ehdr = @alignCast(std.mem.bytesAsValue(ExtentHeader, buf));
    }

    return .{
        .nodes = nodes,
        .depth = init_depth,
        .allocator = self.allocator,
    };
}

// =============================================================
// File Size

/// Physical block range.
const Range = struct {
    /// Start of the range.
    start: u64,
    /// Length of the range.
    len: u32,
};

/// Update the size of the file and write it back to disk.
fn updateSize(self: *Self, inode: *InodeImpl, new_size: usize) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    if (new_size > std.math.maxInt(i32) and !self.sb.feature_ro_compat.large_file) {
        return fs.Error.Unsupported;
    }

    var img = inode.img;
    img.setSize(new_size);
    try inode.store(&img);
    inode.common.size = new_size;
}

/// Drop the extents beyond the new size from the inode image.
///
/// Physical blocks that are no longer referenced are released here,
/// including blocks previously used as extents but now not referenced.
///
/// The inode is flushed to disk.
fn truncateExtents(self: *Self, inode: *InodeImpl, new_size: usize) fs.Error!void {
    rtt.expect(self.lock.isLocked());

    const img = &inode.img;
    const keep = @divCeil(new_size, self.info.block_size);

    while (true) {
        // Find the right-most extents.
        var path = try self.traverseExtents(img, std.math.maxInt(usize));
        defer path.deinit();

        const ehdr = path.header(path.depth);
        const extents = path.extents(path.depth);
        const old_entries = ehdr.entries;

        // Drop an entire extent in the truncated region.
        var new_entries = old_entries;
        while (new_entries > 0 and extents[new_entries - 1].leaf.block >= keep) {
            new_entries -= 1;
        }

        // Find the last extent that overlaps the truncated region.
        var partial: ?Range = null;
        if (new_entries > 0) {
            const last = &extents[new_entries - 1].leaf;
            const len = last.length();
            if (last.block + len > keep) {
                const n: u16 = @intCast(keep - last.block);
                partial = .{ .start = last.start() + n, .len = len - n };
                last.len = if (last.isuninit()) n + ExtentNode.Leaf.max_len else n;
            }
        }

        if (new_entries == old_entries and partial == null) {
            break;
        }
        ehdr.entries = new_entries;

        // Detach the nodes that no longer contain extents.
        var level = path.depth;
        while (level > 0 and path.header(level).entries == 0) {
            level -= 1;
            path.header(level).entries -= 1;
        }
        if (path.header(0).entries == 0) {
            path.header(0).depth = 0;
        }

        // Update the block count of inode.
        var nfreed: u64 = path.depth - level;
        if (partial) |range| {
            nfreed += range.len;
        }
        for (new_entries..old_entries) |i| {
            nfreed += extents[i].leaf.length();
        }
        const sectors = std.math.cast(u32, nfreed * self.info.iblock_unit) orelse {
            return fs.Error.CorruptedData;
        };
        if (sectors > img.blocks()) {
            return fs.Error.CorruptedData;
        }
        img.setBlocks(img.blocks() - sectors);

        // Flush block extents and inode (including inline extents and block counts).
        if (path.nodes[level].pblk) |pblk| {
            try self.cache.write(pblk, path.nodes[level].buf);
        }
        try inode.store(img);

        // Release physical blocks pointed to by partial extent.
        if (partial) |range| {
            try self.freeBlocks(range.start, range.len);
        }
        // Release physical blocks pointed to by removed extents.
        for (new_entries..old_entries) |i| {
            const leaf = &extents[i].leaf;
            try self.freeBlocks(leaf.start(), leaf.length());
        }
        // Release physical blocks previously used as block extents.
        for (level + 1..path.depth + 1) |i| {
            if (path.nodes[i].pblk) |pblk| {
                try self.freeBlock(pblk);
            }
        }

        if (new_entries > 0) {
            break;
        }
    }

    try inode.store(img);
}

/// Zero clear the bytes beyond `offset`-th byte in the file.
///
/// If `offset` is block-aligned, this function does nothing.
fn zeroTail(self: *Self, inode: *const Inode, offset: usize) fs.Error!void {
    const off = offset % self.info.block_size;
    if (off == 0) {
        return;
    }

    switch (try self.getPhysBlock(inode, offset / self.info.block_size)) {
        .mapped => |pblk| {
            const tmp = try self.allocator.alloc(u8, self.info.block_size);
            defer self.allocator.free(tmp);
            try self.readStorage(pblk, tmp);
            @memset(tmp[off..], 0);
            try self.writeStorage(pblk, tmp);
        },
        .uninit, .hole => {},
    }
}

// =============================================================
// Helpers
// =============================================================

/// Zero-clear the buffer.
fn uzeroclear(buf: []u8) fs.Error!void {
    const Z = struct {
        const zero: [4096]u8 = @splat(0);
    };
    var offset: usize = 0;
    while (offset < buf.len) {
        const len = @min(buf.len - offset, Z.zero.len);
        uaccess.copy(buf[offset..], &Z.zero, len) catch {
            return fs.Error.IoError;
        };
        offset += len;
    }
}

/// Convert a seconds since the epoch timestamp to FS timestamp.
fn timestamp(ts: u32) fs.Timestamp {
    return .{ .ns = @as(u64, ts) * std.time.ns_per_s };
}

/// Extract seconds from the timestamp.
fn secs(ts: fs.Timestamp) fs.Error!u32 {
    return std.math.cast(u32, ts.to().sec) orelse fs.Error.InvalidArgument;
}

// =============================================================
// Data structures
// =============================================================

/// Group 0 padding size in bytes.
const sb_offset = 1024;
/// Maximum number of blocks transferred in a single I/O request.
const max_io_blocks = 32;

/// inode number for non-existent inodes.
const ninode_noexist = 0;
/// inode number for invalid inodes.
const ninode_invalid = 1;
/// inode number for the root directory.
const ninode_root = 2;

/// Superblock records variaous information about the enclosing filesystem.
const SuperBlock = extern struct {
    /// Total inode count.
    inodes_count: u32,
    /// Total block count.
    blocks_count_lo: u32,
    /// This number of blocks can only be allocated by the super-user.
    r_blocks_count_lo: u32,
    /// Free block count.
    free_blocks_count_lo: u32,
    /// Free inode count.
    free_inodes_count: u32,
    /// First data block. This must be at least 1 for 1k-block FS and is typically 0 for all other block sizes.
    first_data_block: u32,
    /// Block size is `2 ^ (10 + log_block_size)`.
    log_block_size: u32,
    /// Cluster size is `2 ^ (10 + log_cluster_size)` blocks if bigalloc is enabled.
    /// Otherwise, this value must equal `log_block_size`.
    log_cluster_size: u32,
    /// Blocks per group.
    blocks_per_group: u32,
    /// Clusters per group, if bigalloc is enabled.
    /// Otherwise, this must equal `blocks_per_group`.
    clusters_per_group: u32,
    /// Inodes per group.
    inodes_per_group: u32,
    /// Mount time, in seconds sinc the epoch.
    mtime: u32,
    /// Write time, in seconds since the epoch.
    wtime: u32,
    /// Number of mounts since the last fsck.
    mnt_count: u16,
    /// Number of mounts beyond which a fsck is needed.
    max_mnt_count: u16,
    /// Magic signature.
    magic: u16,
    /// File system state.
    state: State,
    /// Behavior when detecting errors.
    errors: u16,
    /// Minor revision level.
    minor_rev_level: u16,
    /// Time of last check, in seconds since the epoch.
    lastcheck: u32,
    /// Maximum time between checks, in seconds.
    checkinterval: u32,
    /// Creator OS.
    creator_os: Creator,
    /// Revision level.
    rev_level: Revision,
    /// Default UID for reserved blocks.
    def_resuid: u16,
    /// Default GID for reserved blocks.
    def_resgid: u16,

    /// First non-reserved inode.
    first_ino: u32,
    /// Size of inode structure, in bytes.
    inode_size: u16,
    /// Block group number of this superblock.
    block_group_nr: u16,
    /// Compatible feature set flags.
    /// Kernel can still read/write this FS even if it doesn't understand a flag.
    feature_compat: FlagsCompat,
    /// Incompatible feature set.
    /// If kernel doesn't understand one of these bits, it should stop.
    feature_incompat: FlagsIncompat,
    /// Readonly-compatible feature set.
    /// If kernel doesn't understand one of these bits, it can still mount read-only.
    feature_ro_compat: FlagsRoCompat,
    /// 128-bit UUID.
    uuid: [16]u8,
    /// Volume label.
    volume_name: [16]u8,
    /// Directory where filesystem was last mounted.
    last_mounted: [64]u8,
    /// For compression.
    algorithm_usage_bitmap: u32,

    /// Number of blocks to try to preallocate for files.
    prealloc_blocks: u8,
    /// Number of blocks to preallocate for directories.
    prealloc_dir_blocks: u8,
    /// Number of reserved GDT entries for future filesystem expansion.
    reserved_gdt_blocks: u16,

    /// UUID of journal superblock.
    journal_uuid: [16]u8,
    /// inode number of journal file.
    journal_inum: u32,
    /// Device number of journal file, if the external journal feature flag is set.
    journal_dev: u32,
    /// Start of list of orphaned inodes to delete.
    last_orphan: u32,
    /// HTREE hash seed.
    hash_seed: [4]u32,
    /// Default hash algorithm to use for directory hashes.
    def_hash_version: HashVersion,
    /// If this value is 0 or EXT3_JNL_BACKUP_BLOCKS, then `jnl_blocks` field contains a duplicate copy of the inode's `block[]` array and `size`.
    jnl_backup_type: u8,
    /// Size of group descriptors, in bytes, if the 64bit incompat feature flag is set.
    desc_size: u16,
    /// Default mount options.
    default_mount_opts: u32,
    /// First metablock block group, if the `meta_bg` feature is enabled.
    first_meta_bg: u32,
    /// When the filesystem was created, in seconds since the epoch.
    mkfs_time: u32,
    /// Backup copy of the journal inode's `block[]` array in the first 15 elements and `size_high` and `size` in the 16th and 17th elements.
    jnl_blocks: [17]u32,
    /// High 32-bits of the block count.
    blocks_count_hi: u32,
    /// High 32-bits of the reserved block count.
    r_blocks_count_hi: u32,
    /// High 32-bits of the free block count.
    free_blocks_count_hi: u32,
    /// All inodes have at least # bytes.
    min_extra_isize: u16,
    /// New inodes should reserve # bytes.
    want_extra_isize: u16,
    /// Misc flags.
    flags: u32,
    /// RAID stride.
    raid_stride: u16,
    /// # seconds to wait in multi-mount prevention checking.
    mmp_interval: u16,
    /// Block # for multi-mount protection data.
    mmp_block: u64,
    /// RAID stripe width.
    raid_stripe_width: u32,
    /// Size of a flexible block group is `2 ^ log_groups_per_flex`.
    log_groups_per_flex: u8,
    /// Metadata checksum algorithm type.
    checksum_type: ChecksumType,
    /// Versioning level for encryption.
    encryption_level: u8,
    /// Padding to next 32-bits.
    reserved_pad: [1]u8,
    /// Number of KiB written to this filesystem over its lifetime.
    kbytes_written: u64,
    /// inode number of active snapshot.
    snapshot_inum: u32,
    /// Sequential ID of active snapshot.
    snapshot_id: u32,
    /// Number of blocks reserved for active snapshot's future use.
    snapshot_r_blocks_count: u64,
    /// inode number of the head of the on-disk snapshot list.
    snapshot_list: u32,
    /// Number of errors seen.
    error_count: u32,
    /// First time an error happened, in seconds since the epoch.
    first_error_time: u32,
    /// inode involved in first error.
    first_error_ino: u32,
    /// Number of block involved of first error.
    first_error_block: u64,
    /// Name of function where the error happened.
    first_error_func: [32]u8,
    /// Line number where error happened.
    first_error_line: u32,
    /// Time of most recent error, in seconds since the epoch.
    last_error_time: u32,
    /// inode involved in most recent error.
    last_error_ino: u32,
    /// Line number where the most recent error happened.
    last_error_line: u32,
    /// Number of block involved of most recent error.
    last_error_block: u64,
    /// Name of function where the most recent error happened.
    last_error_func: [32]u8,
    /// ASCIIZ string of mount options.
    mount_opts: [64]u8,
    /// Inode number of user quota file.
    usr_quota_inum: u32,
    /// Inode number of group quota file.
    grp_quota_inum: u32,
    /// Overhead blocks/clusters in FS.
    overhead_clusters: u32,
    /// Block groups containing superblock backups.
    backup_bgs: [2]u32,
    /// Encryption algorithm in use.
    encrypt_algos: [4]u8,
    /// Salt for the string2key algorithm for encryption.
    encrypt_pw_salt: [16]u8,
    /// Inode number of lost+found.
    lpf_ino: u32,
    /// Inode that tracks project quotas.
    prj_quota_inum: u32,
    /// Checksum seed used for `metadata_csum` calculations.
    checksum_seed: u32,
    /// Upper 8-bits of the `wtime` field.
    wtime_hi: u8,
    /// Upper 8-bits of the `mtime` field.
    mtime_hi: u8,
    /// Upper 8-bits of the `mkfs_time` field.
    mkfs_time_hi: u8,
    /// Upper 8-bits of the `lastcheck` field.
    lastcheck_hi: u8,
    /// Upper 8-bits of the `first_error_time` field.
    first_error_time_hi: u8,
    /// Upper 8-bits of the `last_error_time` field.
    last_error_time_hi: u8,
    ///
    first_error_errcode: u8,
    ///
    last_error_errcode: u8,
    /// Filename charset encoding.
    encoding: u16,
    /// Filename charset encoding flags.
    encoding_flags: u16,
    /// Orphan file inode number.
    orphan_file_inum: u32,
    /// Padding to the end of the block.
    reserved: [94]u32,
    /// Superblock checksum.
    checksum: u32,

    /// Magic value.
    const magic_value = 0xEF53;

    const ChecksumType = enum(u8) {
        crc32c = 1,

        _,
    };

    const State = packed struct(u16) {
        /// Cleanly unmounted.
        clean_unmount: bool,
        /// Errors detected.
        errors: bool,
        /// Orphan being recovered.
        orphan_recover: bool,
        ///
        _3: u13 = 0,
    };

    const Creator = enum(u32) {
        /// Linux
        linux = 0,
        /// Hurd
        hurd = 1,
        /// Masix
        masix = 2,
        /// FreeBSD
        freebsd = 3,
        /// Lites
        lites = 4,

        _,
    };

    const Revision = enum(u32) {
        /// Original format.
        original = 0,
        /// v2 format without dynamic inode sizes.
        v2 = 1,
    };

    const FlagsCompat = packed struct(u32) {
        /// Directory preallocatin.
        dir_prealloc: bool,
        /// "imagic inodes"
        imagic_inodes: bool,
        /// Has a journal.
        has_journal: bool,
        /// Supports extended attributes.
        ext_attr: bool,
        /// Has reserved GDT blocks for filesystem expansion.
        resize_inode: bool,
        /// Has directory indices.
        dir_index: bool,
        /// "Lazy BG". Not used.
        lazy_bg: bool,
        /// "Exclude inode", Not used.
        exclude_inode: bool,
        /// "Exclude bitmap".
        exclude_bitmap: bool,
        /// Sparse Super Block, v2.
        sparse_super2: bool,
        /// Fast commits supported.
        fast_commit: bool,
        ///
        _11: u1 = 0,
        /// Orphan file allocated.
        orphan_file: bool,
        ///
        _13: u19 = 0,
    };

    const FlagsIncompat = packed struct(u32) {
        /// Compression.
        compression: bool,
        /// Directory entries record the file type.
        filetype: bool,
        /// Filesystem needs recovery.
        needs_recovery: bool,
        /// Filesystem has a separate journal device.
        journal_dev: bool,
        /// Meta block groups.
        meta_bg: bool,
        ///
        _5: u1 = 0,
        /// Files in this filesystem use extents.
        extents: bool,
        /// Enable a filesystem size of `2^64` blocks.
        @"64bit": bool,
        /// Multiple mount protection.
        mmp: bool,
        /// Flexible block groups.
        flex_bg: bool,
        /// Inodes can be used to store large extended attribute values.
        ea_inode: bool,
        ///
        _11: u1 = 0,
        /// Data in directory entry.
        dirdata: bool,
        /// Metadata checksums seed is stored in the superblock.
        csum_data: bool,
        /// Large directory >2GB or 3-level htree.
        largedir: bool,
        /// Data in inode.
        inline_data: bool,
        /// Encrypted inodes can be present.
        encrypt: bool,
        /// Directories can be marked case-insensitive.
        casefold: bool,
        ///
        _18: u14 = 0,
    };

    const FlagsRoCompat = packed struct(u32) {
        /// Sparse superblocks.
        sparse_super: bool,
        /// This filesystem has been used to store a file >2GB.
        large_file: bool,
        /// Not used.
        btree_dir: bool,
        /// This filesystem has files whose sizes are represented in units of logical blocks, not 512-byte sectors.
        huge_file: bool,
        /// Group descriptors have checksums.
        gdt_csum: bool,
        /// Indicates that the old ext3 32,000 subdirectory limit no longer applies.
        dir_nlink: bool,
        /// Indicates that large inodes exist on this filesystem.
        extra_isize: bool,
        /// This filesystem has a snapshot.
        has_snapshot: bool,
        /// Quota.
        quota: bool,
        /// This filesystem supports "bigalloc", which means that file extents are tracked in units of clusters instead of blocks.
        bigalloc: bool,
        /// This filesystem supports metadata checksumming.
        metadata_csum: bool,
        /// Filesystem supports replicas.
        replica: bool,
        /// Read-only filesystem image.
        readonly: bool,
        /// Filesystem tracks project quotas.
        project: bool,
        ///
        _14: u1 = 0,
        /// Verity inodes may be present on the filesystem.
        verity: bool,
        /// Indicates orphan file may have valid orphan entries and thus we need to clean them up when mounting the filesystem.
        orphan_present: bool,
        ///
        _17: u15 = 0,
    };

    const HashVersion = enum(u8) {
        /// Legacy.
        legacy = 0,
        /// Half MD4.
        half_md4 = 1,
        /// Tea.
        tea = 2,
        /// Legacy, unsigned.
        legacy_unsigned = 3,
        /// Half MD4, unsigned.
        half_md4_unsigned = 4,
        /// Tea, unsigned.
        tea_unsigned = 5,

        _,
    };

    pub fn blocksCount(self: *const SuperBlock) u64 {
        return bits.concat(u64, self.blocks_count_hi, self.blocks_count_lo);
    }

    pub fn freeBlocksCount(self: *const SuperBlock) u64 {
        return bits.concat(u64, self.free_blocks_count_hi, self.free_blocks_count_lo);
    }

    pub fn setFreeBlocksCount(self: *SuperBlock, count: u64) void {
        self.free_blocks_count_lo = @truncate(count);
        self.free_blocks_count_hi = @truncate(count >> 32);
    }

    pub fn freeInodesCount(self: *const SuperBlock) u32 {
        return self.free_inodes_count;
    }

    pub fn setFreeInodesCount(self: *SuperBlock, count: u32) void {
        self.free_inodes_count = count;
    }

    comptime {
        std.debug.assert(@sizeOf(SuperBlock) == 0x400);
    }
};

/// Block Group Descriptor.
const BlockGroupDesc = extern struct {
    /// Lower 32-bits of location of block bitmap.
    block_bitmap_lo: u32,
    /// Lower 32-bits of location of inode bitmap.
    inode_bitmap_lo: u32,
    /// Lower 32-bits of location of inode table.
    inode_table_lo: u32,
    /// Lower 16-bits of free block count.
    free_blocks_count_lo: u16,
    /// Lower 16-bits of free inode count.
    free_inodes_count_lo: u16,
    /// Lower 16-bits of directory count.
    used_dirs_count_lo: u16,
    /// Block group flags.
    flags: Flags,
    /// Lower 32-bits of location of snapshot exclusion bitmap.
    exclude_bitmap_lo: u32,
    /// Lower 16-bits of the block bitmap checksum.
    block_bitmap_csum_lo: u16,
    /// Lower 16-bits of the inode bitmap checksum.
    inode_bitmap_csum_lo: u16,
    /// Lower 16-bits of unused inode count.
    itable_unused_lo: u16,
    /// Group descriptor checksum.
    checksum: u16,

    // =============================================================
    // Following fields only exist if 64-bit feature is enabled and `desc_size > 32`.

    /// Upper 32-bits of location of block bitmap.
    block_bitmap_hi: u32,
    /// Upper 32-bits of location of inode bitmap.
    inode_bitmap_hi: u32,
    /// Upper 32-bits of location of inode table.
    inode_table_hi: u32,
    /// Upper 16-bits of free block count.
    free_blocks_count_hi: u16,
    /// Upper 16-bits of free inode count.
    free_inodes_count_hi: u16,
    /// Upper 16-bits of directory count.
    used_dirs_count_hi: u16,
    /// Upper 16-bits of unused inode count.
    itable_unused_hi: u16,
    /// Upper 32-bits of location of snapshot exclusion bitmap.
    exclude_bitmap_hi: u32,
    /// Upper 16-bits of the block bitmap checksum.
    block_bitmap_csum_hi: u16,
    /// Upper 16-bits of the inode bitmap checksum.
    inode_bitmap_csum_hi: u16,
    /// Padding.
    _padding: u32 = 0,

    const Flags = packed struct(u16) {
        /// inode table and bitmap are not initialized.
        inode_uninit: bool,
        /// Block bitmap is not initialized.
        block_uninit: bool,
        /// Inode table is zeroed.
        inode_zeroed: bool,
        /// Not used.
        _3: u13 = 0,
    };

    pub fn blockBitmap(self: *const BlockGroupDesc) u64 {
        return bits.concat(u64, self.block_bitmap_hi, self.block_bitmap_lo);
    }

    pub fn inodeBitmap(self: *const BlockGroupDesc) u64 {
        return bits.concat(u64, self.inode_bitmap_hi, self.inode_bitmap_lo);
    }

    pub fn inodeTable(self: *const BlockGroupDesc) u64 {
        return bits.concat(u64, self.inode_table_hi, self.inode_table_lo);
    }

    pub fn freeBlocksCount(self: *const BlockGroupDesc) u64 {
        return bits.concat(u64, @as(u32, self.free_blocks_count_hi), self.free_blocks_count_lo);
    }

    pub fn setFreeBlocksCount(self: *BlockGroupDesc, count: u64) void {
        self.free_blocks_count_lo = @truncate(count);
        self.free_blocks_count_hi = @truncate(count >> 32);
    }

    pub fn freeInodesCount(self: *const BlockGroupDesc) u32 {
        return bits.concat(u32, @as(u16, self.free_inodes_count_hi), self.free_inodes_count_lo);
    }

    pub fn setFreeInodesCount(self: *BlockGroupDesc, count: u32) void {
        self.free_inodes_count_lo = @truncate(count);
        self.free_inodes_count_hi = @truncate(count >> 16);
    }

    pub fn usedDirsCount(self: *const BlockGroupDesc) u32 {
        return bits.concat(u32, self.used_dirs_count_hi, self.used_dirs_count_lo);
    }

    pub fn setUsedDirsCount(self: *BlockGroupDesc, count: u32) void {
        self.used_dirs_count_lo = @truncate(count);
        self.used_dirs_count_hi = @truncate(count >> 16);
    }

    comptime {
        std.debug.assert(@sizeOf(BlockGroupDesc) == 64);
    }
};

/// Index node.
const Inode = extern struct {
    /// File mode.
    mode: Mode,
    /// Lower16-bits of owner UID.
    uid: u16,
    /// Lower 32-bits of size in bytes.
    size_lo: u32,
    /// Last access time, in seconds since the epoch.
    atime: u32,
    /// Last inode change time, in seconds since the epoch.
    ctime: u32,
    /// Last data modification time, in seconds since the epoch.
    mtime: u32,
    /// Deletion time, in seconds since the epoch.
    dtime: u32,
    /// Lower 16-bits of owner GID.
    gid: u16,
    /// Hard link count.
    links_count: u16,
    /// Lower 32-bits of block count.
    blocks_lo: u32,
    /// inode flags.
    flags: Flags,
    /// Information specific to creator.
    osd1: u32,
    /// Block map or extent tree.
    block: [15]u32,
    /// File version for NFS.
    generation: u32,
    /// Lower 32-bits of extended attribute block.
    file_acl_lo: u32,
    /// Upper 32-bits of file or directory size in bytes.
    size_hi: u32,
    /// Obsolete.
    obso_faddr: u32,
    /// Information specific to creator.
    osd2: [12]u8,

    /// Extended inode fields.
    const Extra = extern struct {
        /// Size of this inode - 128.
        extra_isize: u16,
        /// Upper 16-bits of the inode checksum.
        checksum_hi: u16,
        /// Extra change time bits.
        ctime_extra: u32,
        /// Extra modification time bits.
        mtime_extra: u32,
        /// Extra access time bits.
        atime_extra: u32,
        /// File creation time, in seconds since the epoch.
        crtime: u32,
        /// Extra file creation time bits.
        crtime_extra: u32,
        /// Upper 32-bits for version number.
        version_hi: u32,
        /// Project ID.
        projid: u32,

        comptime {
            std.debug.assert(@sizeOf(Extra) == 32);
        }
    };

    const Mode = packed struct(u16) {
        /// Others may execute.
        ixoth: bool,
        /// Others may write.
        iwoth: bool,
        /// Others may read.
        iroth: bool,
        /// Group members may execute.
        ixgrp: bool,
        /// Group members may write.
        iwgrp: bool,
        /// Group members may read.
        irgrp: bool,
        /// Owner may execute.
        ixusr: bool,
        /// Owner may write.
        iwusr: bool,
        /// Owner may read.
        irusr: bool,
        /// Sticky bit.
        isvtx: bool,
        /// Set group ID.
        isgid: bool,
        /// Set user ID.
        isuid: bool,
        /// Mutually exclusive file type.
        type: Type,

        /// Convert to `fs.FileMode`.
        pub fn fmode(self: Mode) fs.FileMode {
            return .{
                .user = .{
                    .read = self.irusr,
                    .write = self.iwusr,
                    .exec = self.ixusr,
                },
                .group = .{
                    .read = self.irgrp,
                    .write = self.iwgrp,
                    .exec = self.ixgrp,
                },
                .other = .{
                    .read = self.iroth,
                    .write = self.iwoth,
                    .exec = self.ixoth,
                },
                .flags = .{
                    .sticky = self.isvtx,
                    .sgid = self.isgid,
                    .suid = self.isuid,
                },
            };
        }

        pub fn from(mode: fs.FileMode, ftype: fs.FileType) Mode {
            return .{
                .irusr = mode.user.read,
                .iwusr = mode.user.write,
                .ixusr = mode.user.exec,
                .irgrp = mode.group.read,
                .iwgrp = mode.group.write,
                .ixgrp = mode.group.exec,
                .iroth = mode.other.read,
                .iwoth = mode.other.write,
                .ixoth = mode.other.exec,
                .isvtx = mode.flags.sticky,
                .isgid = mode.flags.sgid,
                .isuid = mode.flags.suid,
                .type = .from(ftype),
            };
        }

        pub fn setMode(self: *Mode, mode: fs.FileMode) void {
            self.* = .from(mode, self.type.ftype());
        }
    };

    const Type = enum(u4) {
        /// FIFO.
        fifo = 0x1,
        /// Character device.
        chr = 0x2,
        /// Directory.
        dir = 0x4,
        /// Block device.
        blk = 0x6,
        /// Regular file.
        reg = 0x8,
        /// Symbolic link.
        lnk = 0xA,
        /// Socket.
        sock = 0xC,

        /// Convert to `fs.FileType`.
        pub fn ftype(self: Type) fs.FileType {
            return switch (self) {
                .fifo => urd.unimplemented("ext4: ftype=fifo"),
                .chr => urd.unimplemented("ext4: ftype=chr"),
                .dir => .directory,
                .blk => urd.unimplemented("ext4: ftype=blk"),
                .reg => .regular,
                .lnk => .symlink,
                .sock => .socket,
            };
        }

        pub fn from(ft: fs.FileType) Type {
            return switch (ft) {
                .directory => .dir,
                .regular => .reg,
                .symlink => .lnk,
                .socket => .sock,
                .fifo => .fifo,
            };
        }
    };

    const Flags = packed struct(u32) {
        /// This file requires secure deletion.
        secure_deletion: bool,
        /// This file should be preserved, should undeletion be desired.
        unrm: bool,
        /// File is compressed.
        compressed: bool,
        /// All writes to the file must be synchronous.
        sync_write: bool,
        /// File is immutable.
        immutable: bool,
        /// File can only be appended.
        append_only: bool,
        /// The dump utility should not dump this file.
        no_dump: bool,
        /// Do not update access time.
        no_atime: bool,
        /// Dirty compressed file.
        dirtyc: bool,
        /// File has one or more compressed clusters.
        compblk: bool,
        /// Do not compress file.
        nocomp: bool,
        /// Encrypted inode.
        encrypted: bool,
        /// Directory has hashed indexes.
        hindex: bool,
        /// AFS magic directory.
        magic: bool,
        /// File data must always be written through the journal.
        journal: bool,
        /// File tail should not be merged.
        notail: bool,
        /// All directory entry data should be written synchronously.
        sync_dir: bool,
        /// Top of directory hierarchies.
        topdir: bool,
        /// This is a huge file.
        huge: bool,
        /// inode uses extents.
        extents: bool,
        /// Verity protected file.
        verity: bool,
        /// inode stores a large extended attribute value in its data blocks.
        eainode: bool,
        /// This file has blocks allocated past EOF.
        eof_block: bool,
        /// Not used.
        _23: u1 = 0,
        /// inode is a snapshot.
        snap: bool,
        /// Not used.
        _25: u1 = 0,
        /// Snapshot is being deleted.
        snap_deleted: bool,
        /// Snapshot shrink has completed.
        snap_shrunk: bool,
        /// inode has inline data.
        inline_data: bool,
        /// Create children with the same project ID.
        proj_inherit: bool,
        /// Use case-insensitive lookups for directory contents.
        casefold: bool,
        /// Reserved.
        _31: u1 = 0,

        /// User-visible flags.
        const user_visible_mask = 0x705B_DFFF;
        /// User-modifiable flags.
        const user_modifiable_mask = 0x604B_C0FF;
    };

    pub fn size(self: *const Inode) u64 {
        if (self.mode.type == .reg) {
            return bits.concat(u64, self.size_hi, self.size_lo);
        } else {
            return self.size_lo;
        }
    }

    pub fn setSize(self: *Inode, value: u64) void {
        self.size_lo = @truncate(value);
        if (self.mode.type == .reg) {
            self.size_hi = @truncate(value >> 32);
        }
    }

    pub fn blocks(self: *const Inode) u32 {
        return self.blocks_lo;
    }

    pub fn setBlocks(self: *Inode, value: u32) void {
        self.blocks_lo = value;
    }

    pub fn extentHeader(self: *Inode) *ExtentHeader {
        return @ptrCast(&self.block);
    }

    pub fn extents(self: *Inode) [*]ExtentNode {
        return util.ptradd([*]ExtentNode, &self.block, @sizeOf(ExtentHeader));
    }

    comptime {
        std.debug.assert(@sizeOf(Inode) == 128);
    }
};

/// Maximum number of extents stored in the inode.
const max_inline_extents = ExtentHeader.capacity(.inode, undefined);
/// Maximum depth of the extent tree.
const max_extent_depth = 5;

/// Extent tree header.
const ExtentHeader = extern struct {
    /// Magic number.
    magic: u16 = magic_value,
    /// Number of valid entries following the header.
    entries: u16,
    /// Maximum number of entries that could follow the header.
    max: u16,
    /// Depth of this extent node in the extent tree.
    depth: u16,
    /// Generation of the tree.
    generation: u32 = 0,

    const magic_value = 0xF30A;

    /// Location where extents can be placed.
    pub const Location = enum {
        /// In inode's `block` field.
        inode,
        /// In a separate block.
        block,
    };

    /// Calculate the capacity of extent nodes that can be stored at the given location.
    pub fn capacity(location: Location, block_size: usize) usize {
        return switch (location) {
            .inode => 4,
            .block => (block_size - @sizeOf(ExtentHeader)) / @sizeOf(ExtentNode),
        };
    }

    /// Check if the extent header is valid for the given capacity.
    pub fn validate(self: *const ExtentHeader, cap: usize) fs.Error!void {
        if (self.magic != magic_value) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        }
        if (self.entries > self.max or self.entries > cap) {
            @branchHint(.unlikely);
            return fs.Error.CorruptedData;
        }
    }

    /// Create an iterator over the valid entries in this extent node.
    pub fn iter(self: *const ExtentHeader, cap: usize) fs.Error!Iterator {
        try self.validate(cap);

        return .{
            .count = self.entries,
            .hdr = @intFromPtr(self),
        };
    }

    const Iterator = struct {
        /// Next entry index.
        cur: usize = 0,
        /// Number of valid entries.
        count: usize,
        /// Pointer to extent header.
        hdr: usize,

        pub fn next(self: *Iterator) ?*ExtentNode {
            if (self.cur >= self.count) return null;
            defer self.cur += 1;
            const entries: [*]ExtentNode = @ptrFromInt(self.hdr + @sizeOf(ExtentHeader));
            return &entries[self.cur];
        }

        pub fn peek(self: *const Iterator) ?*ExtentNode {
            if (self.cur >= self.count) return null;
            const entries: [*]ExtentNode = @ptrFromInt(self.hdr + @sizeOf(ExtentHeader));
            return &entries[self.cur];
        }
    };

    comptime {
        std.debug.assert(@sizeOf(ExtentHeader) == 12);
    }
};

const ExtentNode = extern union {
    /// Internal nodes of the extent tree.
    index: Index,
    /// Leaf nodes of the extent tree.
    leaf: Leaf,

    pub fn block(self: *const ExtentNode) u32 {
        return self.index.block; // Leaf and Index have same layout for block
    }

    const Index = extern struct {
        /// This index node covers file blocks from `block` onward.
        block: u32,
        /// Lower 32-bits of the block number of the extent node that is the next level lower in the tree.
        leaf_lo: u32,
        /// Upper 16-bits of the previous field.
        leaf_hi: u16,
        /// Not used.
        unused: u16 = 0,

        pub fn next(self: *const Index) u64 {
            return bits.concat(u64, @as(u32, self.leaf_hi), self.leaf_lo);
        }

        comptime {
            std.debug.assert(@sizeOf(Index) == 12);
        }
    };

    const Leaf = extern struct {
        /// First file block number that this extent covers.
        block: u32,
        /// Number of blocks covered by extent.
        len: u16,
        /// Upper 16-bits of the physical block number to which this extent points.
        start_hi: u16,
        /// Lower 32-bits of the physical block number to which this extent points.
        start_lo: u32,

        /// Maximum length of initialized extent.
        const max_len = 32768;

        pub fn init(lblk: u32, pblk: u64, len: u16, uninit: bool) Leaf {
            return .{
                .block = lblk,
                .len = if (uninit) len + max_len else len,
                .start_hi = @truncate(pblk >> 32),
                .start_lo = @truncate(pblk >> 0),
            };
        }

        pub fn start(self: *const Leaf) u64 {
            return bits.concat(u64, @as(u32, self.start_hi), self.start_lo);
        }

        pub fn length(self: *const Leaf) u16 {
            return if (self.isuninit()) self.len - max_len else self.len;
        }

        pub fn isuninit(self: *const Leaf) bool {
            return self.len > max_len;
        }

        comptime {
            std.debug.assert(@sizeOf(Leaf) == 12);
        }
    };

    comptime {
        std.debug.assert(@sizeOf(ExtentNode) == 12);
    }
};

/// Linear classic directory entry.
const DirEntry = extern struct {
    /// Number of the inode that this directory entry points to.
    inode: u32,
    /// Length of this directory entry.
    reclen: u16,
    /// Length of the file name.
    namelen: u8,
    /// File type code.
    filetype: FileType,
    /// File name.
    _name: [0]u8 = @splat(0),

    const FileType = enum(u8) {
        /// Unknown.
        unknown = 0,
        /// Regular file.
        reg = 1,
        /// Directory.
        dir = 2,
        /// Character device file.
        chr = 3,
        /// Block device file.
        blk = 4,
        /// FIFO.
        fifo = 5,
        /// Socket.
        sock = 6,
        /// Symbolic link.
        lnk = 7,

        pub fn ftype(self: FileType) fs.FileType {
            return switch (self) {
                .unknown => .regular,
                .fifo => urd.unimplemented("ext4: ftype=fifo"),
                .chr => urd.unimplemented("ext4: ftype=chr"),
                .dir => .directory,
                .blk => urd.unimplemented("ext4: ftype=blk"),
                .reg => .regular,
                .lnk => .symlink,
                .sock => .socket,
            };
        }

        pub fn from(ft: fs.FileType) FileType {
            return switch (ft) {
                .regular => .reg,
                .directory => .dir,
                .symlink => .lnk,
                .socket => .sock,
                .fifo => .fifo,
            };
        }
    };

    /// Initialize this entry with the given values.
    ///
    /// Caller must ensure that the memory following this entry has room for the name.
    pub fn init(self: *DirEntry, ino: u32, reclen: u16, n: []const u8, ft: FileType) void {
        self.* = .{
            .inode = ino,
            .reclen = reclen,
            .namelen = @intCast(n.len),
            .filetype = ft,
        };
        @memcpy(self.nameptr()[0..n.len], n);
    }

    /// Get a slice of the file name.
    pub fn name(self: *const DirEntry) []const u8 {
        const ptr: [*]const u8 = @ptrCast(self);
        return ptr[@sizeOf(DirEntry)..][0..self.namelen];
    }

    /// Get a pointer to the file name.
    pub fn nameptr(self: *DirEntry) [*]u8 {
        const ptr: [*]u8 = @ptrCast(self);
        return ptr + @sizeOf(DirEntry);
    }

    /// Check if this entry points to an inode.
    pub fn isUsed(self: *const DirEntry) bool {
        return self.inode != ninode_noexist;
    }

    /// Get the number of bytes used by this directory entry.
    pub fn used(self: *const DirEntry) usize {
        return if (self.isUsed()) length(self.name()) else 0;
    }

    /// Calculate the number of bytes needed to store a directory entry with the given name.
    fn length(n: []const u8) usize {
        return std.mem.alignForward(usize, @sizeOf(DirEntry) + n.len, 4);
    }

    const Iterator = struct {
        /// Current offset.
        cur: usize = 0,
        /// Directory entry bytes.
        data: []const u8,

        pub fn init(data: []const u8) Iterator {
            return .{ .data = data };
        }

        /// Get the next entry including unused entries.
        pub fn next(self: *Iterator) fs.Error!?*DirEntry {
            if (self.cur + @sizeOf(DirEntry) > self.data.len) {
                return null;
            }

            const entry = util.ptradd(*DirEntry, self.data, self.cur);
            try self.verify(entry);
            self.cur += entry.reclen;
            return entry;
        }

        /// Find an unused slot with enough space for `need` bytes.
        pub fn nextEmptySlot(self: *Iterator, need: usize) fs.Error!?*DirEntry {
            while (try self.next()) |entry| {
                if (entry.reclen - entry.used() >= need) {
                    return entry;
                }
            }

            return null;
        }

        fn verify(self: *const Iterator, entry: *const DirEntry) fs.Error!void {
            if (entry.reclen < @sizeOf(DirEntry)) {
                return fs.Error.CorruptedData;
            }
            if (entry.reclen % 4 != 0) {
                return fs.Error.CorruptedData;
            }
            if (self.cur + entry.reclen > self.data.len) {
                return fs.Error.CorruptedData;
            }
            if (@sizeOf(DirEntry) + entry.namelen > entry.reclen) {
                return fs.Error.CorruptedData;
            }
        }
    };

    comptime {
        std.debug.assert(@sizeOf(DirEntry) == 8);
    }
};

/// Block bitmap or inode bitmap.
const Bitmap = struct {
    /// Bitmap data.
    data: []U,

    /// Unit type for bitmap operations.
    const U = u8;
    /// Size in bits of a unit.
    const unit_size = @bitSizeOf(U);

    pub fn deinit(self: *Bitmap, allocator: Allocator) void {
        allocator.free(self.data);
    }

    /// Check if the bit at `index` is set.
    pub fn isset(self: *const Bitmap, index: usize) bool {
        const byte = self.data[index / unit_size];
        const mask: U = @as(U, 1) << @intCast(index % unit_size);
        return byte & mask != 0;
    }

    /// Set the bit at `index`.
    pub fn set(self: *Bitmap, index: usize) void {
        const byte = &self.data[index / unit_size];
        const mask: U = @as(U, 1) << @intCast(index % unit_size);
        byte.* |= mask;
    }

    /// Unset the bit at `index`.
    pub fn unset(self: *Bitmap, index: usize) void {
        const byte = &self.data[index / unit_size];
        const mask: U = @as(U, 1) << @intCast(index % unit_size);
        byte.* &= ~mask;
    }

    /// Find the first unset bit in the range `[start, end)`.
    pub fn findFirstFree(self: *const Bitmap, start: ?usize, end: ?usize) ?usize {
        var index = start orelse 0;
        const limit = end orelse self.data.len * unit_size;
        rtt.expect(index <= limit);
        while (index < limit) : (index += 1) {
            if (!self.isset(index)) {
                return index;
            }
        }
        return null;
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.ext4);
const Allocator = std.mem.Allocator;
const common = @import("common");
const bits = common.bits;
const util = common.util;
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const sync = urd.sync;
const Mutex = sync.Mutex;
const uaccess = urd.uaccess;
