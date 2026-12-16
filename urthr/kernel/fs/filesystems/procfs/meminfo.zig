//! /proc/meminfo

pub const node: Node = .file("meminfo", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    const stats = urd.mem.getStats();
    const cache = urd.fs.page_cache.getUsage();
    const rss = urd.task.getRss();

    const free = stats.free_bytes / units.kib;
    const cached = cache.cached * page_size / units.kib;
    const available = free + (cache.cached - cache.dirty) * page_size / units.kib;

    try writer.print(
        // Total usable RAM.
        \\MemTotal:     {d: >10} kB
        // Amount of free memory.
        \\MemFree:      {d: >10} kB
        // An estimate of how much memory is available for starting new app.
        \\MemAvailable: {d: >10} kB
        // Relatively temporary storage for raw disk blocks.
        \\Buffers:      {d: >10} kB
        // In-memory cache for files read from the disk.
        \\Cached:       {d: >10} kB
        // Memory that once was swapped out.
        \\SwapTotal:    {d: >10} kB
        // Total amount of swap space available.
        \\SwapFree:     {d: >10} kB
        // Memory which is waiting to be written back to the disk.
        \\Dirty:        {d: >10} kB
        // Memory which is actively being written back to the disk.
        \\Writeback:    {d: >10} kB
        // Non-file backed pages mapped into user-space page tables.
        \\AnonPages:    {d: >10} kB
        // Files which have been mapped into memory.
        \\Mapped:       {d: >10} kB
        // Amount of memory consumed in tmpfs.
        \\Shmem:        {d: >10} kB
        \\
    , .{
        stats.total_bytes / units.kib,
        free,
        available,
        0,
        cached,
        0,
        0,
        cache.dirty * page_size / units.kib,
        0,
        rss.anon * page_size / units.kib,
        (rss.file + rss.shmem) * page_size / units.kib,
        rss.shmem * page_size / units.kib,
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const common = @import("common");
const units = common.units;
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const page_size = urd.mem.page_size;
const seq = @import("seq.zig");
