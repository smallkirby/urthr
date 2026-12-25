//! ext4 filesystem implementation.
//!
//! ref. https://www.kernel.org/doc/html/latest/filesystems/ext4/

const Self = @This();

/// Filesystem information.
info: Info,
/// In-memory copy of the superblock.
///
/// Must be synced to the backing device when modified.
sb: *SuperBlock,
/// In-memory copy of GDT.
///
/// Must be synced to the backing device when modified.
gdts: []BlockGroupDesc,

/// Backing block device.
device: block.Device,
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
    /// Size in bytes of an inode.
    inode_size: u32,
    /// First data block.
    first_data_block: u32,
    /// Size in bytes of block group descriptors.
    desc_size: u32,
};

/// Probe and initialize ext4 filesystem.
pub fn init(device: block.Device, allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    // Save in-memory copy of the superblock.
    const sb = try allocator.create(SuperBlock);
    errdefer allocator.destroy(sb);
    try device.readBlocks(group0_padding / device.getBlockSize(), std.mem.asBytes(sb));

    // Check if this is ext4.
    if (sb.magic != SuperBlock.magic_value) {
        return fs.Error.InvalidFilesystem;
    }

    // Check for unsupported flags.
    if (sb.feature_incompat.meta_bg) {
        log.err("meta_bg feature is not supported.", .{});
        return fs.Error.Unsupported;
    }

    const blocks_count = bits.concat(u64, sb.blocks_count_hi, sb.blocks_count_lo);
    const group_count = @divCeil(blocks_count, sb.blocks_per_group);
    const info: Info = .{
        .block_size = std.math.shl(u32, 1024, sb.log_block_size),
        .blocks_per_group = sb.blocks_per_group,
        .inode_size = sb.inode_size,
        .first_data_block = sb.first_data_block,
        .desc_size = if (sb.feature_incompat.@"64bit") sb.desc_size else 32,
    };

    // Construct self.
    const gdts = try allocator.alloc(BlockGroupDesc, group_count);
    errdefer allocator.free(gdts);
    self.* = .{
        .info = info,
        .sb = sb,
        .gdts = gdts,
        .device = device,
        .allocator = allocator,
    };

    // Save in-memory copy of GDTs.
    const gdt_offset = (@as(u64, sb.first_data_block) + 1) * info.block_size;
    const gdt_nblocks = @divCeil(group_count * info.desc_size, info.block_size);
    const gdt_buf = try allocator.alloc(u8, gdt_nblocks * info.block_size);
    defer allocator.free(gdt_buf);
    try device.readBlocks(gdt_offset / device.getBlockSize(), gdt_buf);

    for (self.gdts, 0..) |*desc, i| {
        desc.* = std.mem.zeroes(BlockGroupDesc);
        const len = @min(info.desc_size, @sizeOf(BlockGroupDesc));
        @memcpy(std.mem.asBytes(desc)[0..len], gdt_buf[i * info.desc_size ..][0..len]);
    }

    return self;
}

/// Get the filesystem interface.
pub fn filesystem(self: *Self) fs.FileSystem {
    return .{
        .ptr = self,
        .vtable = &fs_vtable,
        .root = undefined,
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
    _ = ctx;
    urd.unimplemented("ext4: fsSync");
}

fn fsStatfs(ctx: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    _ = ctx;
    urd.unimplemented("ext4: fsStatfs");
}

// =============================================================
// Inode Interface
// =============================================================

const inode_vtable = fs.Inode.Ops{
    .lookup = &ilookup,
    .create = &icreate,
    .unlink = &iunlink,
    .rmdir = &irmdir,
    .chmod = &ichmod,
    .rename = &irename,
    .utimes = &iutimes,
    .deinit = &ideinit,
};

fn ilookup(dir: *fs.Inode, name: []const u8) fs.Error!?*fs.Inode {
    _ = dir;
    _ = name;
    urd.unimplemented("ext4: ilookup");
}

fn icreate(dir: *fs.Inode, name: []const u8, ftype: fs.FileType, mode: fs.FileMode, _: Allocator) fs.Error!*fs.Inode {
    _ = dir;
    _ = name;
    _ = ftype;
    _ = mode;
    urd.unimplemented("ext4: icreate");
}

fn irename(old_dir: *fs.Inode, _: []const u8, child: *fs.Inode, new_dir: *fs.Inode, new_name: []const u8, replaced: ?*fs.Inode) fs.Error!void {
    _ = old_dir;
    _ = child;
    _ = new_dir;
    _ = new_name;
    _ = replaced;
    urd.unimplemented("ext4: irename");
}

fn iunlink(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    _ = dir;
    _ = dchild;
    urd.unimplemented("ext4: iunlink");
}

fn irmdir(dir: *fs.Inode, dchild: *fs.Dentry) fs.Error!void {
    _ = dir;
    _ = dchild;
    urd.unimplemented("ext4: irmdir");
}

fn ichmod(inode: *fs.Inode, mode: fs.FileMode) fs.Error!void {
    _ = inode;
    _ = mode;
    urd.unimplemented("ext4: ichmod");
}

fn iutimes(inode: *fs.Inode, atime: u64, mtime: u64) fs.Error!void {
    _ = inode;
    _ = atime;
    _ = mtime;
    urd.unimplemented("ext4: iutimes");
}

fn ideinit(inode: *fs.Inode) void {
    _ = inode;
    urd.unimplemented("ext4: ideinit");
}

// =============================================================
// Super Block
// =============================================================

/// Group 0 padding size in bytes.
const group0_padding = 1024;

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

    comptime {
        std.debug.assert(@sizeOf(BlockGroupDesc) == 64);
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
const block = common.block;
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const sync = urd.sync;
const Mutex = sync.Mutex;
const uaccess = urd.uaccess;
