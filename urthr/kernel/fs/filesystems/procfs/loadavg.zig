//! /proc/loadavg

pub const node: Node = .file("loadavg", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    // TODO: load averages are not calculated yet.
    const load1m = "0.00";
    const load5m = "0.00";
    const load15m = "0.00";

    try writer.print("{s} {s} {s} {d}/{d} {d}\n", .{
        load1m,
        load5m,
        load15m,
        urd.sched.countRunnable(),
        urd.task.countThreads(),
        urd.task.countCreated(),
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("seq.zig");
