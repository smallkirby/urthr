//! /proc/<pid>/fd/

/// /proc/<pid>/fd
pub const node: Node = .dyndir("fd", &.{}, .{
    .child = &entry_node,
    .next = dNext,
    .scope = dScope,
});

/// Node of each entry under the `fd` directory.
const entry_node: Node = .symlink("", read);

/// /proc/<pid>/fd/<fd>
fn read(scope: Scope, buf: []u8) fs.Error!usize {
    const fdtbl = tableOf(scope.fd.tgid) orelse {
        return fs.Error.NotFound;
    };
    const file = (fdtbl.get(scope.fd.fd) catch {
        return fs.Error.NotFound;
    }) orelse {
        return fs.Error.NotFound;
    };
    defer file.unref();

    const path = try fs.getPath(file.path, urd.mem.bin);
    defer urd.mem.bin.free(path);

    const n = @min(path.len, buf.len);
    @memcpy(buf[0..n], path[0..n]);
    return n;
}

/// Find the smallest open file descriptor of the process where fd >= `min`.
fn dNext(parent: Scope, min: usize) ?usize {
    const fdtbl = tableOf(parent.pid) orelse {
        return null;
    };
    return fdtbl.find(min);
}

/// Get the scope of the entry for the file descriptor.
fn dScope(parent: Scope, key: usize) Scope {
    return .{ .fd = .{
        .tgid = parent.pid,
        .fd = key,
    } };
}

/// Get the file descriptor table of the process.
///
/// Only the table of the current process is accessible.
fn tableOf(tgid: Tgid) ?*fs.FdTable {
    const cur = urd.sched.getCurrent();
    if (cur.group.getTgid() != tgid) {
        return null;
    }
    return cur.fs.fdtbl;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const Node = fs.ProcFs.Node;
const Scope = fs.ProcFs.Scope;
const Tgid = urd.task.thread.Tgid;
