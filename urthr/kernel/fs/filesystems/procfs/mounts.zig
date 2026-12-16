//! /proc/mounts

pub const node: Node = .symlink("mounts", read);

const target = "self/mounts";

fn read(_: Scope, buf: []u8) fs.Error!usize {
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return n;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
