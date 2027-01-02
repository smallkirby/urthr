test "umask reduces the permission bits of a newly created file" {
    var t = try Test.init(.root);
    defer t.deinit();

    const orig = getUmask();
    defer _ = umask(orig);
    _ = umask(0o022);

    const path = try t.path("mode1");
    const fd = linux.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
    }, 0o666);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    try testing.expectEqual(@as(u16, 0o644), try statMode(path) & 0o777);
}

test "zero umask leaves the requested mode of a newly created file unchanged" {
    var t = try Test.init(.root);
    defer t.deinit();

    const orig = getUmask();
    defer _ = umask(orig);
    _ = umask(0);

    const path = try t.path("mode2");
    const fd = linux.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
    }, 0o666);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    try testing.expectEqual(@as(u16, 0o666), try statMode(path) & 0o777);
}

test "umask reduces the permission bits of a newly created directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const orig = getUmask();
    defer _ = umask(orig);
    _ = umask(0o022);

    const path = try t.path("mode1");
    const ret = linux.mkdirat(linux.AT.FDCWD, path, 0o777);
    try utest.expectSuccess(ret);

    try testing.expectEqual(@as(u16, 0o755), try statMode(path) & 0o777);
}

test "fchmodat changes the permission bits" {
    var t = try Test.init(.root);
    defer t.deinit();

    const path = try t.path("mode3");
    const fd = linux.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true },
        0o666,
    );
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    const ret = linux.fchmodat(linux.AT.FDCWD, path, 0o600);
    try utest.expectSuccess(ret);

    try testing.expectEqual(@as(u16, 0o600), try statMode(path) & 0o777);
}

// =============================================================
// Helpers
// =============================================================

/// Get the permission bits of the file.
fn statMode(path: [:0]const u8) !u16 {
    var statxbuf: linux.Statx align(8) = undefined;
    const ret = linux.statx(
        linux.AT.FDCWD,
        path,
        0,
        linux.STATX.BASIC_STATS,
        &statxbuf,
    );
    try utest.expectSuccess(ret);

    return statxbuf.mode;
}

/// Install `mask` and return the mask that was in effect before the call.
fn umask(mask: usize) usize {
    return linux.syscall1(.umask, mask);
}

/// Query the current mask without leaving it altered.
fn getUmask() usize {
    const cur = umask(0o022);
    _ = umask(cur);
    return cur;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Test = utest.fs.Test;
