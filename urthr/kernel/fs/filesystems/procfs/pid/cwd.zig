//! /proc/<pid>/cwd

pub const node: Node = .symlink("cwd", read);

fn read(scope: Scope, buf: []u8) fs.Error!usize {
    const cwd = urd.task.getCwdOf(scope.pid) orelse {
        return fs.Error.NotFound;
    };
    defer cwd.put();

    const path = try fs.getPath(cwd, urd.mem.bin);
    defer urd.mem.bin.free(path);

    const n = @min(path.len, buf.len);
    @memcpy(buf[0..n], path[0..n]);
    return n;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
