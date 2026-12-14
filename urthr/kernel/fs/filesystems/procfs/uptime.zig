//! /proc/uptime

pub const node: Node = .file("uptime", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    const stat = urd.sched.getCpuStat();
    const system = urd.time.getMonotonic();
    const idle = urd.time.ticksToNs(stat.idle);

    try writer.print("{d}.{d:0>2} {d}.{d:0>2}\n", .{
        system / std.time.ns_per_s, system % std.time.ns_per_s / (std.time.ns_per_s / 100),
        idle / std.time.ns_per_s,   idle % std.time.ns_per_s / (std.time.ns_per_s / 100),
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const common = @import("common");
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("seq.zig");
