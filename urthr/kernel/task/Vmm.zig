//! User-space virtual memory management.
//!
//! This struct tracks user-space virtual memory areas and their permission.
//! It does not tracks the physical pages backing the VMA.
//! If we want to get the physical pages, we have to traverse the page tables to get the backing physical address.
//!
//! Additionally, this struct also records the program memory information such as the program break and heap, which are used for implementing `brk` and `mmap` system calls.

const Self = @This();

pub const Error = error{
    /// The specified virtual memory range is already mapped.
    AlreadyMapped,
    /// The faulting address is not backed by any virtual memory area.
    NoSuchMapping,
    /// The access type is not permitted by the virtual memory area's permission.
    PermissionDenied,
    /// The given arguments are invalid.
    InvalidArgument,
} || common.mem.PageAllocator.Error || carch.MmuError || urd.fs.Error;

/// Address space.
as: arch.mmu.AddressSpace,
/// Tree of virtual memory areas.
tree: VmTree = .{},
/// Program break.
brk: usize = 0,
/// Next candidate address for anonymous mmap.
mmap_hint: usize = mmap_base,
/// Number of tasks using this address space.
///
/// When this reaches zero, all user mappings are unmapped,
/// while kernel mappings are kept alive.
users: std.atomic.Value(usize) = .init(1),
/// Number of references to the resources.
///
/// When this reaches zero, this struct and its all page tables are freed.
refs: std.atomic.Value(usize) = .init(1),
/// Forces exclusive access to VMM.
lock: Mutex = .{},

/// Number of resident pages mapped in the user page table.
rss: RssCounter = .{},
/// Total size of virtual memory areas in bytes.
vsize: std.atomic.Value(usize) = .init(0),

/// Base virtual address for anonymous mmap allocations.
const mmap_base: usize = 0x0000_0040_0000_0000;

/// Create a new instance.
pub fn new(allocator: Allocator, as: arch.mmu.AddressSpace) Allocator.Error!*Self {
    rtt.expect(as.isKernelOnly());

    const vmm = try allocator.create(Self);
    errdefer allocator.destroy(vmm);

    const upgtbl = arch.mmu.createPageTable(
        urd.mem.page,
    ) catch return error.OutOfMemory;

    vmm.* = .{
        .as = as.installUserTable(upgtbl),
    };

    return vmm;
}

/// Increment the number of user tasks of this address space.
pub fn ref(self: *Self) *Self {
    _ = self.users.fetchAdd(1, .acq_rel);
    _ = self.refs.fetchAdd(1, .acq_rel);
    return self;
}

/// Decrement the user count and reference count of this address space.
///
/// The caller must not be running on this address space.
pub fn release(self: *Self, allocator: Allocator) void {
    self.leave();
    self.unref(allocator);
}

/// Decrement the user count and unmap all VMAs if it was the last one.
///
/// This function may block.
///
/// This function can be called while running on this address space,
/// since the page tables are kept alive until the reference count reaches zero.
pub fn leave(self: *Self) void {
    if (self.users.fetchSub(1, .acq_rel) > 1) {
        return;
    }

    // Unmap all VMAs and free their backing pages.
    while (self.tree.min()) |node| {
        const vma = node.container();
        self.unmap(vma.start, vma.size) catch {};
    }
}

/// Drop a reference to this address space.
/// If it was the last one, all the page tables and this instance are freed.
///
/// The caller must not be running on this address space.
pub fn unref(self: *Self, allocator: Allocator) void {
    if (self.refs.fetchSub(1, .acq_rel) > 1) {
        return;
    }

    // All users must have left.
    rtt.expectEqual(0, self.users.load(.acquire));
    // Destroy the address space and free its page tables.
    arch.mmu.destroyAddressSpace(self.as, urd.mem.page);

    allocator.destroy(self);
}

/// Clone this VM into a new page table.
///
/// Already-present pages are shared between the parent and the child as COW.
///
/// Both the parent's and the child's mappings of a shared page are write-protected,
/// so that the first write triggers a fault and be copied to a new page.
pub fn clone(self: *Self, allocator: Allocator) Error!*Self {
    const child = try new(
        allocator,
        self.as.kernelOnly(),
    );
    errdefer child.release(allocator);

    // Request TLB shootdown if needed.
    var need_flush = false;
    defer if (need_flush) self.flushTlb(.global, null);

    self.lock.lock();
    defer self.lock.unlock();
    var it = self.tree.iterator();
    while (it.next()) |node| {
        const vma = node.container();

        // Reserve the same VMA in the child without eagerly allocating pages.
        _ = try child.reserve(
            vma.start,
            vma.size,
            vma.perm,
            vma.backing,
            vma.shared,
        );

        const perm: Permission = if (vma.shared) vma.perm else .{
            .ur = vma.perm.ur,
            .uw = false, // write-protect for COW
            .ux = vma.perm.ux,
            .kr = vma.perm.kr,
            .kw = false, // write-protect for COW
            .kx = vma.perm.kx,
        };
        var offset: usize = 0;
        while (offset < vma.size) : (offset += urd.mem.page_size) {
            const va = vma.start + offset;
            const parent_pa = arch.mmu.translateWalk(
                self.as,
                va,
                urd.mem.page,
            ) orelse continue; // if not mapped, just continue.

            // Mark this physical page as shared.
            urd.mem.pageref.share(parent_pa);

            // Map to child as read-only unless the mapping is shared.
            try arch.mmu.map4kb(child.as, .{
                .va = va,
                .pa = parent_pa,
                .size = urd.mem.page_size,
                .perm = perm,
                .attr = .normal,
            }, .{
                .exact = true,
                .flush = false,
            }, urd.mem.page);
            child.rss.add(.of(vma), 1);

            // Change the parent's mapping to read-only unless the mapping is shared.
            if (!vma.shared) try arch.mmu.remap4kb(
                self.as,
                va,
                urd.mem.page_size,
                perm,
                .{ .flush = false },
                urd.mem.page,
            );

            need_flush = true;
        }
    }

    child.brk = self.brk;
    child.mmap_hint = self.mmap_hint;

    return child;
}

/// Allocates physical pages and maps to the given user-space virtual address.
///
/// Returns a user slice to the mapped memory.
///
/// All pages are mapped using 4KiB pages.
/// The given address and size must be page-aligned.
pub fn map(self: *Self, vaddr: usize, size: usize, perm: Permission) Error![]u8 {
    rtt.expectEqual(0, vaddr % urd.mem.page_size);
    rtt.expectEqual(0, size % urd.mem.page_size);

    // Check if the given virtual memory range is already mapped.
    if (self.tree.lowerBound(vaddr)) |node| {
        if (node.container().start < vaddr + size) {
            return Error.AlreadyMapped;
        }
    }

    // Allocate physical pages.
    for (0..size / urd.mem.page_size) |i| {
        const page = try urd.mem.page.allocPagesP(1);
        errdefer urd.mem.page.freePagesP(page);

        // Map the pages to the given virtual address.
        const va = vaddr + i * urd.mem.page_size;
        try arch.mmu.map4kb(self.as, .{
            .va = va,
            .pa = @intFromPtr(page.ptr),
            .size = urd.mem.page_size,
            .perm = perm,
            .attr = .normal,
        }, .{ .exact = true }, urd.mem.page);
        self.rss.add(.anon, 1);
        errdefer arch.mmu.unmap4kb(
            self.as,
            va,
            urd.mem.page_size,
            .{},
            urd.mem.page,
        ) catch unreachable;
    }

    // Create a virtual memory area and insert it into the tree.
    const vma = try urd.mem.bin.create(VmArea);
    errdefer urd.mem.bin.destroy(vma);
    vma.* = .{
        .start = vaddr,
        .size = size,
        .perm = perm,
    };
    self.insertToVmTree(vma);

    return @as([*]u8, @ptrFromInt(vaddr))[0..size];
}

/// Maps an anonymous region, choosing the virtual address automatically.
///
/// Returns the chosen virtual address.
pub fn mapAnon(self: *Self, size: usize, perm: Permission) Error!usize {
    rtt.expectEqual(0, size % urd.mem.page_size);

    const va = self.findFreeRegion(self.mmap_hint, size);
    _ = try self.map(va, size, perm);
    self.mmap_hint = va + size;

    return va;
}

/// Reserves a user-space virtual address range without allocating any backing physical pages.
///
/// If `vaddr` is null, a free address is chosen automatically
/// Otherwise the range is reserved at exactly `vaddr`.
///
/// The pages backing this range are populated lazily on first access.
///
/// The given address and size must be page-aligned.
pub fn reserve(
    self: *Self,
    vaddr: ?usize,
    size: usize,
    perm: Permission,
    backing: Backing,
    shared: bool,
) Error![]u8 {
    self.lock.lock();
    defer self.lock.unlock();

    return self.reserveLocked(vaddr, size, perm, backing, shared);
}

/// Implementation of `reserve()` while holding the lock.
fn reserveLocked(
    self: *Self,
    vaddr: ?usize,
    size: usize,
    perm: Permission,
    backing: Backing,
    shared: bool,
) Error![]u8 {
    rtt.expectEqual(0, size % urd.mem.page_size);

    const va = vaddr orelse self.findFreeRegion(self.mmap_hint, size);
    rtt.expectEqual(0, va % urd.mem.page_size);

    // Check if the given virtual memory range is already mapped.
    if (self.tree.lowerBound(va)) |node| {
        if (node.container().start < va + size) {
            return Error.AlreadyMapped;
        }
    }

    // Create a virtual memory area and insert it into the tree.
    const vma = try urd.mem.bin.create(VmArea);
    errdefer urd.mem.bin.destroy(vma);
    vma.* = .{
        .start = va,
        .size = size,
        .perm = perm,
        .backing = backing,
        .shared = shared,
    };
    switch (backing) {
        .anon => {},
        .file => |fb| fb.file.ref(),
    }
    self.insertToVmTree(vma);

    // Advance the hint if the address is chosen automatically.
    if (vaddr == null) {
        self.mmap_hint = va + size;
    }

    return @as([*]u8, @ptrFromInt(va))[0..size];
}

/// Backs the page containing `va` on demand in response to a page fault.
///
/// If the page is already backed, this function is nop.
pub fn faultIn(self: *Self, va: usize, access: common.mem.AccessType) Error!void {
    const page_va = std.mem.alignBackward(
        usize,
        va,
        urd.mem.page_size,
    );

    // Request TLB shootdown if needed after mapping changes.
    var flush: ?Scope = null;
    defer if (flush) |scope| self.flushTlb(scope, .{
        .addr = page_va,
        .len = urd.mem.page_size,
    });

    self.lock.lock();
    defer self.lock.unlock();

    const vma = if (self.tree.find(va)) |n| n.container() else {
        return Error.NoSuchMapping;
    };
    if (!vma.perm.ur or (access == .write and !vma.perm.uw)) {
        return Error.PermissionDenied;
    }

    // Already backed.
    if (arch.mmu.translateWalk(
        self.as,
        page_va,
        urd.mem.page,
    )) |pa| return switch (access) {
        // Handle copy-on-write if possible.
        .write => {
            const repointed = try self.breakCow(vma, page_va, pa);
            flush = if (repointed) .global else .local;
        },
        // Can't handle.
        .read => {},
    };

    // Allocate a physical page.
    const page = try urd.mem.page.allocPagesP(1);
    errdefer urd.mem.page.freePagesP(page);
    const kview = urd.mem.page.translateV(@as([]u8, page));

    // Set contents of the page based on the backing type.
    switch (vma.backing) {
        .anon => @memset(kview, 0),
        .file => |fb| {
            const file_off = fb.offset + (page_va - vma.start);
            const nread = try fb.file.pread(kview, file_off);
            if (nread.len < kview.len) @memset(kview[nread.len..], 0);
        },
    }

    // Map the page into the user address space.
    try arch.mmu.map4kb(self.as, .{
        .va = page_va,
        .pa = @intFromPtr(page.ptr),
        .size = urd.mem.page_size,
        .perm = vma.perm,
        .attr = .normal,
    }, .{
        .exact = true,
        .flush = false,
    }, urd.mem.page);
    self.rss.add(.of(vma), 1);
    flush = .local;
}

/// Handles a write fault on a page that is possibly shared as COW.
///
/// Returns true when the virtual address was repointed at a newly allocated page.
fn breakCow(self: *Self, vma: *VmArea, va: usize, pa: usize) Error!bool {
    // Last reference to this page, so we can just make it writable again.
    if (urd.mem.pageref.count(pa) == 1) {
        try arch.mmu.remap4kb(
            self.as,
            va,
            urd.mem.page_size,
            vma.perm,
            .{ .flush = false },
            urd.mem.page,
        );
        return false;
    }

    // Allocate new physical page and copy the contents.
    const page = try urd.mem.page.allocPagesP(1);
    errdefer urd.mem.page.freePagesP(page);

    const src = urd.mem.page.translateV(@as([*]u8, @ptrFromInt(pa))[0..urd.mem.page_size]);
    const dst = urd.mem.page.translateV(@as([]u8, page));
    @memcpy(dst, src);

    // Map as the original permission.
    try arch.mmu.map4kb(self.as, .{
        .va = va,
        .pa = @intFromPtr(page.ptr),
        .size = urd.mem.page_size,
        .perm = vma.perm,
        .attr = .normal,
    }, .{
        .exact = true,
        .flush = false,
    }, urd.mem.page);

    if (urd.mem.pageref.unref(pa)) {
        urd.mem.page.freePagesP(@as([*]u8, @ptrFromInt(pa))[0..urd.mem.page_size]);
    }

    return true;
}

/// Writes the contents of the shared file-backed page back to its file.
fn writeBackSharedPage(vma: *const VmArea, va: usize, pa: usize) Error!void {
    rtt.expect(vma.shared and vma.backing == .file);
    rtt.expect(vma.start <= va and va < vma.start + vma.size);

    const fb = vma.backing.file;
    const file_offset = fb.offset + (va - vma.start);

    const file_size = fb.file.path.dentry.getInode().size;
    if (file_offset >= file_size) return;
    const len = @min(urd.mem.page_size, file_size - file_offset);

    const kptr: [*]u8 = @ptrFromInt(pa);
    const kview = urd.mem.page.translateV(kptr)[0..urd.mem.page_size];
    _ = try fb.file.pwrite(kview[0..len], file_offset);
}

/// Unmap the given user-space virtual address range.
///
/// If some of the specified range is not mapped, no operation is performed for that region.
pub fn unmap(self: *Self, vaddr: usize, size: usize) Error!void {
    rtt.expectEqual(0, vaddr % urd.mem.page_size);
    rtt.expectEqual(0, size % urd.mem.page_size);

    // Request TLB shootdown if needed after unmapping pages.
    var need_flush = false;
    defer if (need_flush) self.flushTlb(.global, .{
        .addr = vaddr,
        .len = size,
    });

    self.lock.lock();
    defer self.lock.unlock();

    // Free physical pages backing the range.
    for (0..size / urd.mem.page_size) |i| {
        const va = vaddr + i * urd.mem.page_size;
        const pa = arch.mmu.translateWalk(
            self.as,
            va,
            urd.mem.page,
        ) orelse {
            // If the page is not mapped, skip it.
            continue;
        };

        // Write shared file-backed pages back to the file.
        const vma: ?*VmArea = if (self.tree.find(va)) |node| node.container() else null;
        const kind: RssKind = if (vma) |v| .of(v) else .anon;
        if (vma) |v| {
            if (v.shared and v.perm.uw and v.backing == .file) {
                try writeBackSharedPage(v, va, pa);
            }
        }

        // Free the physical page only if this was the last owner.
        if (urd.mem.pageref.unref(pa)) {
            urd.mem.page.freePagesP(@as([*]u8, @ptrFromInt(pa))[0..urd.mem.page_size]);
        }
        // Unmap the page.
        arch.mmu.unmap4kb(
            self.as,
            va,
            urd.mem.page_size,
            .{ .flush = false },
            urd.mem.page,
        ) catch {};
        self.rss.sub(kind, 1);

        need_flush = true;
    }

    // Update tree.
    try self.deleteFromVmTree(vaddr, size);
}

/// Changes permissions for an existing virtual memory range.
///
/// The given address and size must be page-aligned and backed by existing mappings.
///
/// When returns an error, it's not ensured that the permissions of the whole range are changed.
pub fn remap(self: *Self, vaddr: usize, size: usize, perm: Permission) Error!void {
    rtt.expectEqual(0, vaddr % urd.mem.page_size);
    rtt.expectEqual(0, size % urd.mem.page_size);

    // Request TLB shootdown if needed after remapping pages.
    var need_flush = false;
    defer if (need_flush) self.flushTlb(.global, .{
        .addr = vaddr,
        .len = size,
    });

    self.lock.lock();
    defer self.lock.unlock();

    // Verify the whole range is backed by VMAs and update their permission.
    var scan: usize = vaddr;
    const end = vaddr + size;
    while (scan < end) {
        const node = self.tree.find(scan) orelse return Error.NoSuchMapping;
        const vma = node.container();
        const vma_end = vma.start + vma.size;

        // Split the head portion that keeps the original permission.
        if (vma.start < scan) {
            const head = try urd.mem.bin.create(VmArea);
            errdefer urd.mem.bin.destroy(head);
            head.* = .{
                .start = vma.start,
                .size = scan - vma.start,
                .perm = vma.perm,
                .backing = vma.backing,
                .shared = vma.shared,
            };
            switch (head.backing) {
                .anon => {},
                .file => |fb| fb.file.ref(),
            }
            self.tree.insert(head);

            self.tree.delete(vma);
            vma.backing = vma.getBackingAt(scan);
            vma.start = scan;
            vma.size = vma_end - scan;
            self.tree.insert(vma);
        }

        // Split the tail portion that keeps the original permission.
        if (vma_end > end) {
            const tail = try urd.mem.bin.create(VmArea);
            errdefer urd.mem.bin.destroy(tail);
            tail.* = .{
                .start = end,
                .size = vma_end - end,
                .perm = vma.perm,
                .backing = vma.getBackingAt(end),
                .shared = vma.shared,
            };
            switch (tail.backing) {
                .anon => {},
                .file => |fb| fb.file.ref(),
            }
            self.tree.insert(tail);

            vma.size = end - vma.start;
        }

        // Backing file must be writable for shared writable mappings.
        if (perm.uw and vma.shared and vma.backing == .file and !vma.backing.file.file.access.writable) {
            return Error.PermissionDenied;
        }

        vma.perm = perm;
        scan = vma.start + vma.size;
    }

    // Update permission of pages that are already backed.
    var off: usize = 0;
    while (off < size) : (off += urd.mem.page_size) {
        const va = vaddr + off;

        // If this page is shared by COW, keep it write-protected.
        const pa = arch.mmu.translateWalk(
            self.as,
            va,
            urd.mem.page,
        );
        const rperm = if (pa != null and urd.mem.pageref.count(pa.?) > 1) Permission{
            .ur = perm.ur,
            .uw = false, // write-protect for COW
            .ux = perm.ux,
            .kr = perm.kr,
            .kw = false, // write-protect for COW
            .kx = perm.kx,
        } else perm;

        arch.mmu.remap4kb(
            self.as,
            va,
            urd.mem.page_size,
            rperm,
            .{ .flush = false },
            urd.mem.page,
        ) catch |e| switch (e) {
            error.InvalidMapping => continue, // not mapped, skip it.
            else => return e,
        };
        need_flush = true;
    }
}

pub const ResizeOptions = struct {
    /// Allow the range to be moved to another address.
    may_move: bool = false,
    /// Move the range to exactly this address.
    /// Existing mappings there are unmapped.
    dest: ?usize = null,
    /// Keep the old range mapped as an empty area after moving.
    /// Only for private anonymous mappings.
    keep_old: bool = false,
};

/// Resizes an existing virtual memory range.
///
/// The old range must be covered by a single VMA.
/// If the range can't grow in place and `may_move` is true, the range is moved to another address.
/// If `dest` is specified, the destination must not overlap the old range.
///
/// Returns the address of the resized range.
pub fn resize(self: *Self, vaddr: usize, old_size: usize, new_size: usize, opts: ResizeOptions) Error!usize {
    rtt.expectEqual(0, vaddr % urd.mem.page_size);
    rtt.expectEqual(0, old_size % urd.mem.page_size);
    rtt.expectEqual(0, new_size % urd.mem.page_size);
    rtt.expect(opts.dest == null or opts.may_move);
    rtt.expect(!opts.keep_old or (opts.may_move and old_size == new_size));

    // Validate arguments.
    {
        self.lock.lock();
        defer self.lock.unlock();

        // VA must be mapped..
        const vma = if (self.tree.find(vaddr)) |node|
            node.container()
        else
            return Error.NoSuchMapping;

        // Must be covered by a single VMA.
        if (vma.start + vma.size < vaddr + old_size) {
            return Error.NoSuchMapping;
        }
        // VMA must be private and backed by an anonymous mapping to keep the old range.
        if (opts.keep_old and (vma.shared or vma.backing != .anon)) {
            return Error.InvalidArgument;
        }
    }

    // Shrink the mapping first.
    if (new_size < old_size) {
        try self.unmap(vaddr + new_size, old_size - new_size);
    }
    const size = @min(old_size, new_size);
    if (opts.dest == null and !opts.keep_old and new_size <= old_size) {
        return vaddr;
    }

    // Unmap the existing mapping at the destination if specified.
    if (opts.dest) |dest| {
        try self.unmap(dest, new_size);
    }

    // Request TLB shootdown after the lock is released.
    var need_flush = false;
    defer if (need_flush) self.flushTlb(.global, .{
        .addr = vaddr,
        .len = size,
    });

    self.lock.lock();
    defer self.lock.unlock();

    const vma = if (self.tree.find(vaddr)) |node|
        node.container()
    else
        return Error.NoSuchMapping;

    // Grow in place if the adjacent range is free.
    const old_end = vaddr + old_size;
    if (opts.dest == null and !opts.keep_old and vma.start + vma.size == old_end) {
        const occupied = if (self.tree.lowerBound(old_end)) |node|
            node.container().start < vaddr + new_size
        else
            false;

        if (!occupied) {
            vma.size += new_size - size;
            _ = self.vsize.fetchAdd(new_size - size, .monotonic);
            return vaddr;
        }
    }
    if (!opts.may_move) return Error.AlreadyMapped;

    // Allocate new VMA.
    const perm = vma.perm;
    const new_va = @intFromPtr((try self.reserveLocked(
        opts.dest,
        new_size,
        perm,
        vma.getBackingAt(vaddr),
        vma.shared,
    )).ptr);

    // Move already-backed pages to the new range.
    var off: usize = 0;
    while (off < size) : (off += urd.mem.page_size) {
        const pa = arch.mmu.translateWalk(
            self.as,
            vaddr + off,
            urd.mem.page,
        ) orelse continue;

        // If this page is shared by COW, keep it write-protected.
        const mperm = if (urd.mem.pageref.count(pa) > 1) Permission{
            .ur = perm.ur,
            .uw = false, // write-protect for COW
            .ux = perm.ux,
            .kr = perm.kr,
            .kw = false, // write-protect for COW
            .kx = perm.kx,
        } else perm;

        try arch.mmu.map4kb(self.as, .{
            .va = new_va + off,
            .pa = pa,
            .size = urd.mem.page_size,
            .perm = mperm,
            .attr = .normal,
        }, .{
            .exact = true,
            .flush = false,
        }, urd.mem.page);
        try arch.mmu.unmap4kb(
            self.as,
            vaddr + off,
            urd.mem.page_size,
            .{ .flush = false },
            urd.mem.page,
        );
    }
    if (!opts.keep_old) {
        try self.deleteFromVmTree(vaddr, size);
    }

    need_flush = true;

    return new_va;
}

/// Find the first free virtual address region of the given size starting from the given address.
pub fn findFreeRegion(self: *Self, start: usize, size: usize) usize {
    var candidate = start;
    var it = self.tree.iterator();
    while (it.next()) |node| {
        const vma = node.container();
        if (vma.start + vma.size <= candidate) continue;
        if (vma.start >= candidate + size) break;
        candidate = vma.start + vma.size;
    }
    return candidate;
}

/// Extend the program break to the given address.
///
/// Returns the new program break address after extension.
///
/// If the given address is less than the current program break, this function does nothing.
pub fn extendProgramBreak(self: *Self, addr: usize) Error!usize {
    rtt.expectEqual(0, addr % urd.mem.page_size);

    if (addr <= self.brk) {
        return self.brk;
    }

    _ = try self.map(self.brk, addr - self.brk, .rw);
    self.brk = addr;

    return self.brk;
}

/// Whether the virtual address belongs to a mapping shared across processes.
pub fn isShared(self: *Self, va: usize) bool {
    self.lock.lock();
    defer self.lock.unlock();

    return if (self.tree.find(va)) |n| n.container().shared else false;
}

// =============================================================
// Statistics

/// Memory usage of an address space.
pub const MemUsage = struct {
    /// Total size of virtual memory areas in bytes.
    vsize: usize,
    /// Resident pages.
    rss: Rss,
};

/// Kind of a resident page.
const RssKind = enum {
    /// Private anonymous page.
    anon,
    /// File-backed page.
    file,
    /// Shared anonymous page.
    shmem,

    /// Get the kind of pages mapped by the VMA.
    fn of(vma: *const VmArea) RssKind {
        return switch (vma.backing) {
            .file => .file,
            .anon => if (vma.shared) .shmem else .anon,
        };
    }
};

/// Snapshot of the number of resident pages.
///
/// Not demanded-in pages are not counted.
pub const Rss = struct {
    /// Private anonymous pages.
    anon: usize = 0,
    /// File-backed pages.
    file: usize = 0,
    /// Shared anonymous pages.
    shmem: usize = 0,

    /// Get the total number of resident pages.
    pub fn total(self: Rss) usize {
        return self.anon + self.file + self.shmem;
    }
};

/// Atomic counters of resident pages.
const RssCounter = struct {
    anon: Atomic = .init(0),
    file: Atomic = .init(0),
    shmem: Atomic = .init(0),

    const Atomic = std.atomic.Value(usize);

    /// Add pages to the counter of the given kind.
    pub fn add(self: *RssCounter, kind: RssKind, n: usize) void {
        _ = self.counter(kind).fetchAdd(n, .monotonic);
    }

    /// Subtract pages from the counter of the given kind.
    pub fn sub(self: *RssCounter, kind: RssKind, n: usize) void {
        _ = self.counter(kind).fetchSub(n, .monotonic);
    }

    /// Take a snapshot of the counters.
    pub fn load(self: *const RssCounter) Rss {
        return .{
            .anon = self.anon.load(.monotonic),
            .file = self.file.load(.monotonic),
            .shmem = self.shmem.load(.monotonic),
        };
    }

    /// Get a pointer to the given counter.
    fn counter(self: *RssCounter, kind: RssKind) *Atomic {
        return switch (kind) {
            .anon => &self.anon,
            .file => &self.file,
            .shmem => &self.shmem,
        };
    }
};

/// Get the memory usage of this address space.
pub fn getUsage(self: *const Self) MemUsage {
    return .{
        .vsize = self.vsize.load(.monotonic),
        .rss = self.rss.load(),
    };
}

// =============================================================
// Internals
// =============================================================

/// Virtual address range covered by a TLB flush.
const FlushRange = struct {
    /// Virtual address.
    addr: usize,
    /// Length in bytes.
    len: usize,
};

/// Invalidate the TLB after a page table change.
fn flushTlb(self: *const Self, scope: Scope, range: ?FlushRange) void {
    const ascope: Scope = if (arch.mmu.tlb.supports_global) scope else .local;

    if (range) |r| {
        arch.mmu.tlb.invalidateRange(self.as, r.addr, r.len, ascope);
    } else {
        arch.mmu.tlb.invalidateAll(self.as, ascope);
    }

    if (comptime !arch.mmu.tlb.supports_global) {
        if (scope == .global and self.users.load(.acquire) > 1) {
            urd.ipi.tlbShootdown(if (range) |r| .{
                .addr = r.addr,
                .len = r.len,
            } else null);
        }
    }
}

/// Insert a VMA into the tree.
fn insertToVmTree(self: *Self, vma: *VmArea) void {
    self.tree.insert(vma);
    _ = self.vsize.fetchAdd(vma.size, .monotonic);

    // TODO: merge adjacent areas with the same permissions.
}

/// Delete a VMA from the tree.
///
/// If the specified range partially overlaps with existing VMAs, the overlapping VMAs are trimmed accordingly.
fn deleteFromVmTree(self: *Self, start: usize, size: usize) Error!void {
    const end = start + size;

    var scan = start;
    while (scan < end) {
        const node = self.tree.lowerBound(scan) orelse {
            // If there's no more VMA, we're done.
            break;
        };
        const vma = node.container();
        const vma_end = vma.start + vma.size;

        if (vma.start >= end) {
            // No more overlapping VMA, we're done.
            break;
        }
        const removed = @min(vma_end, end) - @max(vma.start, scan);

        if (vma.start < scan) {
            // Trim right of VMA.
            if (vma_end > end) {
                const right = try urd.mem.bin.create(VmArea);
                const backing = vma.getBackingAt(end);
                switch (backing) {
                    .anon => {},
                    .file => |fb| fb.file.ref(),
                }
                right.* = .{
                    .start = end,
                    .size = vma_end - end,
                    .perm = vma.perm,
                    .backing = backing,
                    .shared = vma.shared,
                };
                self.tree.insert(right);
            }
            vma.size = scan - vma.start;
            scan = vma_end;
        } else if (vma_end > end) {
            // Trim left of VMA.
            self.tree.delete(vma);
            vma.start = end;
            vma.size = vma_end - end;
            vma.backing = vma.getBackingAt(end);
            self.tree.insert(vma);
            scan = end;
        } else {
            // VMA is fully contained within the unmap region.
            scan = vma_end;
            self.tree.delete(vma);
            vma.unrefBacking();
            urd.mem.bin.destroy(vma);
        }
        _ = self.vsize.fetchSub(removed, .monotonic);
    }
}

/// RB tree type of VmArea.
const VmTree = RbTree(
    VmArea,
    "_rbnode",
    VmArea.compare,
    VmArea.compareByKey,
);

/// Describes what backs the contents of a virtual memory area.
pub const Backing = union(enum) {
    /// Backed by zero-filled anonymous memory.
    anon,
    /// Backed by a region of a file.
    file: FileBacking,
};

/// File backing information for a `VmArea`.
const FileBacking = struct {
    /// File this area is backed by. A reference is held for as long as the VMA exists.
    file: *urd.fs.File,
    /// Offset in the file corresponding to the start of the VMA.
    offset: usize,
};

/// Single contiguous virtual memory area with the same permissions.
///
/// This struct describes a single contiguous virtual memory area,
/// which may be backed by multiple non-contiguous physical pages.
const VmArea = struct {
    /// Start virtual address of the area.
    start: usize,
    /// Size in bytes of the area.
    size: usize,
    /// Permissions of the area.
    perm: Permission,
    /// What backs the contents of this area.
    backing: Backing = .anon,
    /// Whether this mapping is shared across processes.
    shared: bool = false,

    /// Node to construct RB tree of virtual memory areas.
    _rbnode: VmTree.Node = .{},

    /// Compares two `VmArea` instances based on their start addresses.
    pub fn compare(a: *const VmArea, b: *const VmArea) std.math.Order {
        if (a.start < b.start) return .lt;
        if (a.start > b.start) return .gt;
        return .eq;
    }

    /// Compares a `VmArea` with a key based on the start address of the `VmArea`.
    pub fn compareByKey(key: usize, a: *const VmArea) std.math.Order {
        if (key < a.start) return .lt;
        if (key >= a.start + a.size) return .gt;
        return .eq;
    }

    /// Drops this area's reference to its backing resource.
    fn unrefBacking(self: *VmArea) void {
        switch (self.backing) {
            .anon => {},
            .file => |fb| fb.file.unref(),
        }
    }

    /// Returns this area's backing, adjusted as if the area started at `at`.
    fn getBackingAt(self: *const VmArea, at: usize) Backing {
        rtt.expect(self.start <= at and at <= self.start + self.size);
        return switch (self.backing) {
            .anon => .anon,
            .file => |fb| .{ .file = .{
                .file = fb.file,
                .offset = fb.offset + (at - self.start),
            } },
        };
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const RbTree = common.RbTree;
const carch = @import("arch");
const arch = carch.impl;
const urd = @import("urthr");
const Permission = common.mem.Permission;
const Mutex = urd.sync.Mutex;
const Scope = carch.TlbScope;
