//! /proc/meminfo

pub const node: Node = .file("meminfo", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    const stats = urd.mem.getStats();

    try writer.print(
        \\MemTotal:     {d: >10} kB
        \\MemFree:      {d: >10} kB
        \\
    , .{
        stats.total_bytes / units.kib,
        stats.free_bytes / units.kib,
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
const seq = @import("seq.zig");
