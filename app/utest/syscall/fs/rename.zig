const name_file1 = "file1";
const name_file2 = "file2";
const name_dir1 = "dir1";
const name_dir2 = "dir2";
const name_subdir1 = "subdir1";
const name_noexist = "does-not-exist";
const name_race_src = "racesrc";
const name_race_dst1 = "racedsta";
const name_race_dst2 = "racedstb";
const name_nested_dir = "racesub";
const name_nested_file1 = "rfilea";
const name_nested_file2 = "rfileb";

const content_a = "content-a";
const content_b = "content-b";

test "renameat moves a file to a new name in the same directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const file1 = try t.createFile(name_file1, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        try t.path(name_file2),
    );
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat from a long name" {
    var t = try Test.init(.root);
    defer t.deinit();

    const name_lfn = "index.html";
    const lfn = try t.createFile(name_lfn, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        lfn,
        linux.AT.FDCWD,
        try t.path(name_file1),
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);

    _ = try t.createFile(name_lfn, content_b);
}

test "renameat to a long name" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const name_lfn = "index.html";
    const file1 = try t.createFile(name_file1, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        try t.path(name_lfn),
    );
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_lfn, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat from and to long names" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const name_src = "index.html";
    const name_dst = "existing.html";
    const src = try t.createFile(name_src, content_a);
    const dst = try t.createFile(name_dst, content_b);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        src,
        linux.AT.FDCWD,
        dst,
    );
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_src, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_dst, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat replaces an existing destination file" {
    var t = try Test.init(.root);
    defer t.deinit();

    const init = utest.getInit();
    const file1 = try t.createFile(name_file1, content_a);
    const file2 = try t.createFile(name_file2, content_b);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        file2,
    );
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const content = try readAll(&t, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat to a name that was looked up as missing before" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file2 = try t.path(name_file2);
    const file1 = try t.createFile(name_file1, content_a);

    try utest.expectErrno(.NOENT, linux.open(file2, .{}, 0));
    try utest.expectErrno(.NOENT, linux.open(file2, .{}, 0));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        file2,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
    try utest.expectErrno(.NOENT, linux.open(file1, .{}, 0));
}

test "renameat a directory to a name that was looked up as missing before" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir1 = try t.path(name_dir1);
    const dir2 = try t.path(name_dir2);
    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, dir1, 0o755));
    _ = try t.createFile(name_dir1 ++ "/" ++ name_file1, content_a);

    try utest.expectErrno(.NOENT, linux.open(dir2, .{}, 0));
    try utest.expectErrno(.NOENT, linux.open(dir2, .{}, 0));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        dir1,
        linux.AT.FDCWD,
        dir2,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_dir2 ++ "/" ++ name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat onto itself is a no-op and succeeds" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file1 = try t.createFile(name_file1, content_a);
    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        file1,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const read = try readAll(&t, name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat between hard links of the same file is a no-op" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const a = try t.createFile("rnlnka", "");
    const b = try t.path("rnlnkb");

    try utest.expectSuccess(linux.link(a, b));
    try utest.expectSuccess(linux.renameat(linux.AT.FDCWD, a, linux.AT.FDCWD, b));

    // Both names remain.
    try testing.expectEqual(2, (try fs.statx(a, 0)).nlink);
    try testing.expectEqual(2, (try fs.statx(b, 0)).nlink);
}

test "renameat2 with RENAME_NOREPLACE fails with EEXIST on a hard link of the source" {
    var t = try Test.init(.root);
    defer t.deinit();

    try utest.skipUnlessExt4(t.root);
    const a = try t.createFile("rnlnka", "");
    const b = try t.path("rnlnkb");

    try utest.expectSuccess(linux.link(a, b));
    try utest.expectErrno(.EXIST, linux.renameat2(linux.AT.FDCWD, a, linux.AT.FDCWD, b, .{
        .NOREPLACE = true,
    }));
}

test "renameat can rename a directory" {
    var t = try Test.init(.root);
    defer t.deinit();
    const init = utest.getInit();

    const dir1 = try t.createDir(name_dir1);
    const dir2 = try t.path(name_dir2);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        dir1,
        linux.AT.FDCWD,
        dir2,
    );
    try utest.expectSuccess(ret);

    const dir: std.Io.Dir = .{ .handle = try t.rootfd() };
    try testing.expectError(
        error.FileNotFound,
        dir.openDir(init.io, name_dir1, .{}),
    );

    var moved = try std.Io.Dir.openDirAbsolute(init.io, dir2, .{});
    moved.close(init.io);
}

test "renameat rejects moving a directory into its own subdirectory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir1 = try t.createDir(name_dir1);
    const parent_fd = linux.open(dir1, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(parent_fd);
    defer _ = linux.close(@intCast(parent_fd));

    const subret = linux.mkdirat(@intCast(parent_fd), name_subdir1, 0o755);
    try utest.expectSuccess(subret);

    const sub_fd = linux.openat(@intCast(parent_fd), name_subdir1, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(sub_fd);
    defer _ = linux.close(@intCast(sub_fd));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        dir1,
        @intCast(sub_fd),
        name_noexist,
    );
    try utest.expectErrno(.INVAL, ret);
}

test "renameat fails with EISDIR when the destination is a directory while the source is not" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file1 = try t.createFile(name_file1, content_a);
    const dir2 = try t.createDir(name_dir2);
    const ret = linux.renameat(
        linux.AT.FDCWD,
        file1,
        linux.AT.FDCWD,
        dir2,
    );
    try utest.expectErrno(.ISDIR, ret);
}

test "renameat fails with ENOTDIR when the source is a directory while the destination is not" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file1 = try t.createFile(name_file1, content_a);
    const dir2 = try t.createDir(name_dir2);
    const ret = linux.renameat(
        linux.AT.FDCWD,
        dir2,
        linux.AT.FDCWD,
        file1,
    );
    try utest.expectErrno(.NOTDIR, ret);
}

test "renameat resolves relative to directory fds" {
    var t = try Test.init(.root);
    defer t.deinit();

    _ = try t.createFile(name_file1, content_a);
    const dirfd = try t.rootfd();
    const ret = linux.renameat(
        dirfd,
        name_file1,
        dirfd,
        name_file2,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const content = try readAll(&t, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat a non-existent source fails with ENOENT" {
    var t = try Test.init(.root);
    defer t.deinit();

    const ret = linux.renameat(
        linux.AT.FDCWD,
        try t.path(name_noexist),
        linux.AT.FDCWD,
        try t.path(name_file2),
    );
    try utest.expectErrno(.NOENT, ret);
}

test "renameat with an unopened old dirfd fails with EBADF" {
    const ret = linux.renameat(999, name_file1, linux.AT.FDCWD, name_file2);
    try utest.expectErrno(.BADF, ret);
}

test "renameat with an unopened new dirfd fails with EBADF" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file1 = try t.createFile(name_file1, content_a);
    const ret = linux.renameat(linux.AT.FDCWD, file1, 999, name_file2);
    try utest.expectErrno(.BADF, ret);
}

test "renameat2 with RENAME_NOREPLACE fails with EEXIST when the destination exists" {
    var t = try Test.init(.root);
    defer t.deinit();

    const rootfd = try t.rootfd();
    _ = try t.createDir(name_nested_dir);

    inline for ([_][]const u8{ "", name_nested_dir ++ "/" }) |prefix| {
        _ = try t.createFile(prefix ++ name_nested_file1, content_a);
        _ = try t.createFile(prefix ++ name_nested_file2, content_b);

        const ret = linux.renameat2(
            rootfd,
            prefix ++ name_nested_file1,
            rootfd,
            prefix ++ name_nested_file2,
            .{ .NOREPLACE = true },
        );
        try utest.expectErrno(.EXIST, ret);
    }
}

test "rename moves a file" {
    var t = try Test.init(.root);
    defer t.deinit();

    const file1 = try t.createFile(name_file1, content_a);
    const ret = linux.rename(file1, try t.path(name_file2));
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const content = try readAll(&t, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat resolves a multi-component relative path" {
    var t = try Test.init(.root);
    defer t.deinit();

    _ = try t.createDir(name_nested_dir);
    _ = try t.createFile(name_nested_dir ++ "/" ++ name_nested_file1, content_a);

    const rootfd = try t.rootfd();
    const ret = linux.renameat(
        rootfd,
        name_nested_dir ++ "/" ++ name_nested_file1,
        rootfd,
        name_nested_dir ++ "/" ++ name_nested_file2,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const content = try readAll(&t, name_nested_dir ++ "/" ++ name_nested_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

const Race = struct {
    var done_count = std.atomic.Value(usize).init(0);
    var success_count = std.atomic.Value(usize).init(0);

    fn RenameToFn(comptime dst: [:0]const u8) fn (usize) callconv(.c) u8 {
        return struct {
            fn racer(dirfd: usize) callconv(.c) u8 {
                const ret = linux.renameat(
                    @intCast(dirfd),
                    name_race_src,
                    @intCast(dirfd),
                    dst,
                );
                if (linux.errno(ret) == .SUCCESS) {
                    _ = success_count.fetchAdd(1, .acq_rel);
                }
                _ = done_count.fetchAdd(1, .acq_rel);
                return 0;
            }
        }.racer;
    }

    /// Spins until both racers have finished.
    fn waitDone() void {
        var spins: usize = 0;
        while (done_count.load(.acquire) < 2) : (spins += 1) {
            if (spins > 1_000_000) return;
            _ = linux.sched_yield();
        }
    }
};

test "concurrent renameat on the same source does not corrupt the dentry cache" {
    var t = try Test.init(.root);
    defer t.deinit();
    const dirfd = try t.rootfd();

    const iterations = 16;
    var iter: usize = 0;
    while (iter < iterations) : (iter += 1) {
        _ = try t.createFile(name_race_src, content_a);

        Race.done_count.store(0, .release);
        Race.success_count.store(0, .release);

        // Rename by two different threads.
        _ = try utest.task.spawnThread(Race.RenameToFn(name_race_dst1), @intCast(dirfd));
        _ = try utest.task.spawnThread(Race.RenameToFn(name_race_dst2), @intCast(dirfd));
        Race.waitDone();

        try testing.expectEqual(2, Race.done_count.load(.acquire));
        try testing.expectEqual(1, Race.success_count.load(.acquire));

        // Clean up for the next iteration.
        _ = linux.unlinkat(dirfd, name_race_dst1, 0);
        _ = linux.unlinkat(dirfd, name_race_dst2, 0);
        _ = linux.unlinkat(dirfd, name_race_src, 0);
    }
}

test "rename updates the times of the directory" {
    var t = try Test.init(.root);
    defer t.deinit();

    const dir = try t.createDir("tmsdir");
    const a = try t.createFile("tmsdir/a", "");
    const b = try t.path("tmsdir/b");

    const before = try fs.resetDirTimes(dir);
    try utest.expectSuccess(linux.rename(a, b));
    try fs.expectDirTimesUpdated(dir, before);
}

test "rename across directories updates the times of both directories" {
    var t = try Test.init(.root);
    defer t.deinit();

    const src = try t.createDir("tmssrc");
    const dst = try t.createDir("tmsdst");
    const a = try t.createFile("tmssrc/a", "");
    const b = try t.path("tmsdst/b");

    const src_before = try fs.resetDirTimes(src);
    const dst_before = try fs.resetDirTimes(dst);
    try utest.expectSuccess(linux.rename(a, b));
    try fs.expectDirTimesUpdated(src, src_before);
    try fs.expectDirTimesUpdated(dst, dst_before);
}

// =============================================================
// Helpers
// =============================================================

/// Read the whole content of the file with the given name in the scratch directory.
fn readAll(t: *Test, name: []const u8, buf: []u8) ![]u8 {
    const io = utest.getInit().io;
    const file = try std.Io.Dir.openFileAbsolute(io, try t.path(name), .{});
    defer file.close(io);

    var reader = file.reader(io, &.{});
    const n = try reader.interface.readSliceShort(buf);
    return buf[0..n];
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const fs = utest.fs;
const Test = fs.Test;
