//! /proc/<pid>/

/// Tree under each PID directory.
pub const node: Node = .unnamed(&.{
    .symlink("exe", readExe),
    @import("fd.zig").node,
});

/// /proc/<pid>/exe
fn readExe(scope: Scope, buf: []u8) fs.Error!usize {
    return urd.task.getExePathOf(scope.pid, buf) orelse fs.Error.NotFound;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
