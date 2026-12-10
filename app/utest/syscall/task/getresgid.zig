test "never fails" {
    var rgid: linux.gid_t = undefined;
    var egid: linux.gid_t = undefined;
    var sgid: linux.gid_t = undefined;

    try utest.expectSuccess(linux.getresgid(&rgid, &egid, &sgid));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
