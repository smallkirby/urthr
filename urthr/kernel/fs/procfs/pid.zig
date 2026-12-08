//! /proc/<pid>/

/// /proc/<pid>/exe
pub fn readExe(tgid: ?Tgid, buf: []u8) fs.Error!usize {
    rtt.expect(tgid != null);
    return urd.task.getExePathOf(tgid.?, buf) orelse fs.Error.NotFound;
}

// =============================================================
// Imports
// =============================================================

const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const Tgid = urd.task.thread.Tgid;
