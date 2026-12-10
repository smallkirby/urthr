test "returns the caller's own session id for pid=0" {
    const pid = linux.getpid();
    // Set myself to session leader.
    try utest.expectSuccess(linux.setsid());

    const ret = linux.getsid(0);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, @intCast(pid)), ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
