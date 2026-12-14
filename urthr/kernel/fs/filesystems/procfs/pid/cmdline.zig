//! /proc/<pid>/cmdline
//!
//! TODO: arguments are not recorded yet.

pub const node: Node = .file("cmdline", &seq.fops(generate));

fn generate(tgid: ?Tgid, writer: *Writer) Writer.Error!void {
    const pid = if (tgid) |pid| pid else return;
    var buf: [exe_path_max]u8 = undefined;
    const len = urd.task.getExePathOf(pid, &buf) orelse return;

    try writer.writeAll(buf[0..len]);
    try writer.writeByte(0);
}

/// Maximum length of the executable path.
const exe_path_max = 512;

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("../seq.zig");
