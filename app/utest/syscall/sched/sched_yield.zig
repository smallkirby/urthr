test "always succeeds" {
    try utest.expectSuccess(linux.sched_yield());
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
