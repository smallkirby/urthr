test "setgroups succeeds when called by root" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const groups = [_]u32{ 1000, 1001, 1002 };
            try utest.expectSuccess(linux.setgroups(
                groups.len,
                &groups,
            ));
            try utest.expectSuccess(linux.setgroups(
                0,
                &groups,
            ));
        }
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
