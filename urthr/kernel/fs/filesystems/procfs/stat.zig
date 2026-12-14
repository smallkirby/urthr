//! /proc/stat

pub const node: Node = .file("stat", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    const stats = urd.sched.getCpuStats();

    // "cpu<N>"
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

    // "intr"
    try printIntr(writer);

    // "ctxt", "btime", "processes", "procs_running", "procs_blocked"
    try writer.print(
        \\ctxt {d}
        \\btime {d}
        \\processes {d}
        \\procs_running {d}
        \\procs_blocked {d}
        \\
    , .{
        urd.sched.getCtxtSwitchCount(),
        urd.time.getBootTime(),
        urd.task.countCreated(),
        urd.sched.countRunnable(),
        urd.task.countThreadsIn(.blocked),
    });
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

/// Print the row of interrupt counts.
///
/// Vectors after the last one that has ever fired are omitted.
fn printIntr(writer: *Writer) Writer.Error!void {
    var total = except.countLarge();
    var last: usize = 0;
    for (0..except.num_fixed_vectors) |vector| {
        const count = except.countOf(vector);
        total += count;
        if (count != 0) last = vector;
    }

    // Numbered + unnumbered interrupts.
    try writer.print("intr {d}", .{total});
    // Numbered interrupts.
    for (0..last + 1) |vector| {
        try writer.print(" {d}", .{except.countOf(vector)});
    }
    try writer.writeByte('\n');
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const common = @import("common");
const urd = @import("urthr");
const except = urd.exception;
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("seq.zig");
