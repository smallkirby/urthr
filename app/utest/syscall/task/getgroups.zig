test "getgroups returns the supplementary groups" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const groups = [_]u32{ 1000, 1001, 1002 };
            try utest.expectSuccess(linux.setgroups(groups.len, &groups));

            // Zero size queries the number of groups.
            try std.testing.expectEqual(groups.len, linux.getgroups(0, null));

            var list: [8]u32 = undefined;
            try std.testing.expectEqual(groups.len, linux.getgroups(list.len, @ptrCast(&list)));
            try std.testing.expectEqualSlices(u32, &groups, list[0..groups.len]);
        }
    });
}

test "getgroups fails with EINVAL when the list is too small" {
    try utest.runChild(struct {
        pub fn lambda() !void {
            const groups = [_]u32{ 1000, 1001, 1002 };
            try utest.expectSuccess(linux.setgroups(groups.len, &groups));

            var list: [2]u32 = undefined;
            try utest.expectErrno(.INVAL, linux.getgroups(list.len, @ptrCast(&list)));
        }
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const linux = std.os.linux;
const utest = @import("utest");
