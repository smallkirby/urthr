//! /proc/self

pub const node: Node = .symlink("self", read);

fn read(_: Scope, buf: []u8) fs.Error!usize {
    var tmp: [max_tgid_len]u8 = undefined;
    const tgid = sched.getCurrent().group.getTgid();
    const target = std.fmt.bufPrint(&tmp, "{d}", .{tgid}) catch {
        @panic("Failed to format TGID");
    };

    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return n;
}

/// Maximum length of the TGID string representation.
const max_tgid_len = std.fmt.count("{d}", .{std.math.maxInt(Tgid)});

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const urd = @import("urthr");
const fs = urd.fs;
const sched = urd.sched;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
const Tgid = urd.task.thread.Tgid;
