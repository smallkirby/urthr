//! /proc/<pid>/cmdline

pub const node: Node = .file("cmdline", &seq.fops(generate));

fn generate(tgid: ?Tgid, writer: *Writer) Writer.Error!void {
    const pid = if (tgid) |pid| pid else return;
    var buf: [cmdline_max]u8 = undefined;

    if (urd.task.getCmdlineOf(pid, &buf)) |len| {
        try writer.writeAll(buf[0..len]);
    } else if (urd.task.getExePathOf(pid, &buf)) |len| {
        try writer.writeAll(buf[0..len]);
        try writer.writeByte(0);
    }
}

const cmdline_max = urd.task.ThreadGroup.cmdline_max;

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("../seq.zig");
