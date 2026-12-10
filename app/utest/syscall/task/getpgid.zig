test "returns the caller's own process group for pid=0" {
    const pid = linux.getpid();
    // Set myself to a process group leader.
    try utest.expectSuccess(linux.setpgid(0, 0));

    const ret = linux.getpgid(0);
    try utest.expectSuccess(ret);
    try testing.expectEqual(@as(usize, @intCast(pid)), ret);
}

test "for the caller's own pid succeeds" {
    const pid = linux.getpid();
    const ret = linux.getpgid(pid);
    try utest.expectSuccess(ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
