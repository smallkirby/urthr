test "for the caller (pid=0) succeeds" {
    const ret = linux.prlimit(
        0,
        .NOFILE,
        null,
        null,
    );
    try utest.expectSuccess(ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
