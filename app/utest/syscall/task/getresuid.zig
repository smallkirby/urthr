test "never fails" {
    var ruid: linux.uid_t = undefined;
    var euid: linux.uid_t = undefined;
    var suid: linux.uid_t = undefined;

    try utest.expectSuccess(linux.getresuid(&ruid, &euid, &suid));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
