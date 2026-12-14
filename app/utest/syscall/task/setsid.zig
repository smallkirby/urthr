test "fails with EPERM when the caller is already a process group leader" {
    // Set myself to a process group leader.
    try utest.expectSuccess(linux.setpgid(0, 0));

    const ret = linux.setsid();
    try utest.expectErrno(.PERM, ret);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
