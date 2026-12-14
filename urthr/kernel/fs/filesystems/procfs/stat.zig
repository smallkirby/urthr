//! /proc/stat

pub const node: Node = .file("stat", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    const stats = urd.sched.getCpuStats();

    // CPU rows.
    {
        // Total.
        var total: urd.sched.CpuStat = .{};
        for (stats[0..]) |stat| total.add(stat);
        try printCpuRow(writer, "cpu ", total);

        // Per-CPU.
        for (stats, 0..) |stat, i| {
            var buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "cpu{d}", .{i}) catch unreachable;
            try printCpuRow(writer, name, stat);
        }
    }
}

/// Print a row of CPU times.
fn printCpuRow(writer: *Writer, name: []const u8, stat: anytype) Writer.Error!void {
    const user = urd.time.ticksToUserHz(stat.user);
    const nice = 0;
    const system = urd.time.ticksToUserHz(stat.sys);
    const idle = urd.time.ticksToUserHz(stat.idle);
    const iowait = 0;
    const irq = 0;
    const softirq = 0;
    const steal = 0;
    const guest = 0;
    const guest_nice = 0;

    try writer.print("{s} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        name,
        user,
        nice,
        system,
        idle,
        iowait,
        irq,
        softirq,
        steal,
        guest,
        guest_nice,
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
