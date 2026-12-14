//! /proc/<pid>/exe

pub const node: Node = .symlink("exe", read);

fn read(scope: Scope, buf: []u8) fs.Error!usize {
    return urd.task.getExePathOf(scope.pid, buf) orelse fs.Error.NotFound;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
