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
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file2, 0);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat from a long name" {
    const init = utest.getInit();
    const name_lfn = "index.html";
    try createWith(init, name_lfn, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_lfn,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);

    try createWith(init, name_lfn, content_b);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_lfn, 0);
}

test "renameat to a long name" {
    const init = utest.getInit();
    const name_lfn = "index.html";
    try createWith(init, name_file1, content_a);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_lfn,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_lfn, 0);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_lfn, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat from and to long names" {
    const init = utest.getInit();
    const name_src = "index.html";
    const name_dst = "existing.html";
    try createWith(init, name_src, content_a);
    try createWith(init, name_dst, content_b);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_src,
        linux.AT.FDCWD,
        Test.base_dir ++ name_dst,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_dst, 0);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_src, .{}),
    );

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_dst, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat replaces an existing destination file" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    try createWith(init, name_file2, content_b);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file2, 0);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openFile(init.io, name_file1, .{}),
    );

    var buf: [32]u8 = undefined;
    const content = try readAll(init, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat to a name that was looked up as missing before" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    try utest.expectErrno(.NOENT, linux.open(Test.base_dir ++ name_file2, .{}, 0));
    try utest.expectErrno(.NOENT, linux.open(Test.base_dir ++ name_file2, .{}, 0));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file2, 0);

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
    try utest.expectErrno(.NOENT, linux.open(Test.base_dir ++ name_file1, .{}, 0));
}

test "renameat a directory to a name that was looked up as missing before" {
    const init = utest.getInit();

    try utest.expectSuccess(linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_dir1, 0o755));
    defer _ = linux.rmdir(Test.base_dir ++ name_dir1);
    try createWith(init, name_dir1 ++ "/" ++ name_file1, content_a);

    try utest.expectErrno(.NOENT, linux.open(Test.base_dir ++ name_dir2, .{}, 0));
    try utest.expectErrno(.NOENT, linux.open(Test.base_dir ++ name_dir2, .{}, 0));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.rmdir(Test.base_dir ++ name_dir2);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_dir2 ++ "/" ++ name_file1, 0);

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_dir2 ++ "/" ++ name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat onto itself is a no-op and succeeds" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
    );
    try utest.expectSuccess(ret);

    var buf: [32]u8 = undefined;
    const read = try readAll(init, name_file1, &buf);
    try testing.expectEqualSlices(u8, content_a, read);
}

test "renameat between hard links of the same file is a no-op" {
    try utest.skipUnlessExt4(Test.base_dir);
    const a = Test.base_dir ++ "rnlnka";
    const b = Test.base_dir ++ "rnlnkb";

    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);
    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);

    try utest.expectSuccess(linux.renameat(linux.AT.FDCWD, a, linux.AT.FDCWD, b));

    // Both names remain.
    try testing.expectEqual(2, (try fs.statx(a, 0)).nlink);
    try testing.expectEqual(2, (try fs.statx(b, 0)).nlink);
}

test "renameat2 with RENAME_NOREPLACE fails with EEXIST on a hard link of the source" {
    try utest.skipUnlessExt4(Test.base_dir);
    const a = Test.base_dir ++ "rnlnka";
    const b = Test.base_dir ++ "rnlnkb";

    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);
    try utest.expectSuccess(linux.link(a, b));
    defer _ = linux.unlink(b);

    try utest.expectErrno(.EXIST, linux.renameat2(linux.AT.FDCWD, a, linux.AT.FDCWD, b, .{
        .NOREPLACE = true,
    }));
}

test "renameat can rename a directory" {
    const init = utest.getInit();

    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_dir1, 0o755);
    try utest.expectSuccess(mkret);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.rmdir(Test.base_dir ++ name_dir2);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);
    try testing.expectError(
        error.FileNotFound,
        dir.openDir(init.io, name_dir1, .{}),
    );

    var moved = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir ++ name_dir2, .{});
    moved.close(init.io);
}

test "renameat rejects moving a directory into its own subdirectory" {
    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_dir1, 0o755);
    try utest.expectSuccess(mkret);

    const parent_fd = linux.open(Test.base_dir ++ name_dir1, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(parent_fd);
    defer _ = linux.close(@intCast(parent_fd));

    const subret = linux.mkdirat(@intCast(parent_fd), name_subdir1, 0o755);
    try utest.expectSuccess(subret);

    const sub_fd = linux.openat(@intCast(parent_fd), name_subdir1, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(sub_fd);
    defer _ = linux.close(@intCast(sub_fd));

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir1,
        @intCast(sub_fd),
        name_noexist,
    );
    try utest.expectErrno(.INVAL, ret);

    // cleanup
    const rmsub = linux.unlinkat(@intCast(parent_fd), name_subdir1, linux.AT.REMOVEDIR);
    try utest.expectSuccess(rmsub);
    const rmdir_ret = linux.rmdir(Test.base_dir ++ name_dir1);
    try utest.expectSuccess(rmdir_ret);
}

test "renameat fails with EISDIR when the destination is a directory while the source is not" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_dir2, 0o755);
    try utest.expectSuccess(mkret);
    defer _ = linux.rmdir(Test.base_dir ++ name_dir2);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir2,
    );
    try utest.expectErrno(.ISDIR, ret);
}

test "renameat fails with ENOTDIR when the source is a directory while the destination is not" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    const mkret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_dir2, 0o755);
    try utest.expectSuccess(mkret);
    defer _ = linux.rmdir(Test.base_dir ++ name_dir2);

    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_dir2,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file1,
    );
    try utest.expectErrno(.NOTDIR, ret);
}

test "renameat resolves relative to directory fds" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);

    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);

    const ret = linux.renameat(
        @intCast(dir.handle),
        name_file1,
        @intCast(dir.handle),
        name_file2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file2, 0);

    var buf: [32]u8 = undefined;
    const content = try readAll(init, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat a non-existent source fails with ENOENT" {
    const ret = linux.renameat(
        linux.AT.FDCWD,
        Test.base_dir ++ name_noexist,
        linux.AT.FDCWD,
        Test.base_dir ++ name_file2,
    );
    try utest.expectErrno(.NOENT, ret);
}

test "renameat with an unopened old dirfd fails with EBADF" {
    const ret = linux.renameat(999, name_file1, linux.AT.FDCWD, name_file2);
    try utest.expectErrno(.BADF, ret);
}

test "renameat with an unopened new dirfd fails with EBADF" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 0);

    const ret = linux.renameat(linux.AT.FDCWD, Test.base_dir ++ name_file1, 999, name_file2);
    try utest.expectErrno(.BADF, ret);
}

test "renameat2 with RENAME_NOREPLACE fails with EEXIST when the destination exists" {
    const init = utest.getInit();

    const bases = [_][]const u8{
        Test.base_dir,
        Test.base_dir ++ name_nested_dir,
    };
    inline for (bases) |base| {
        const dirname = base ++ name_nested_dir;
        const mkret = linux.mkdirat(linux.AT.FDCWD, dirname, 0o755);
        defer if (linux.errno(mkret) == .SUCCESS) {
            _ = linux.rmdir(dirname);
        };

        try createWith(init, dirname ++ "/" ++ name_nested_file1, content_a);
        defer _ = linux.unlinkat(linux.AT.FDCWD, dirname ++ "/" ++ name_nested_file1, 0);
        try createWith(init, dirname ++ "/" ++ name_nested_file2, content_b);
        defer _ = linux.unlinkat(linux.AT.FDCWD, dirname ++ "/" ++ name_nested_file2, 0);

        const root_fd = linux.open(Test.base_dir, .{ .DIRECTORY = true }, 0);
        try utest.expectSuccess(root_fd);
        defer _ = linux.close(@intCast(root_fd));

        const ret = linux.renameat2(
            @intCast(root_fd),
            dirname ++ "/" ++ name_nested_file1,
            @intCast(root_fd),
            dirname ++ "/" ++ name_nested_file2,
            .{ .NOREPLACE = true },
        );
        try utest.expectErrno(.EXIST, ret);
    }
}

test "rename moves a file" {
    const init = utest.getInit();
    try createWith(init, name_file1, content_a);

    const ret = linux.rename(Test.base_dir ++ name_file1, Test.base_dir ++ name_file2);
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_file2, 0);

    var buf: [32]u8 = undefined;
    const content = try readAll(init, name_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

test "renameat resolves a multi-component relative path" {
    const init = utest.getInit();

    var ret = linux.mkdirat(linux.AT.FDCWD, Test.base_dir ++ name_nested_dir, 0o755);
    try utest.expectSuccess(ret);
    defer _ = linux.rmdir(Test.base_dir ++ name_nested_dir);
    try createWith(init, name_nested_dir ++ "/" ++ name_nested_file1, content_a);

    const root_fd = linux.open(Test.base_dir, .{ .DIRECTORY = true }, 0);
    try utest.expectSuccess(root_fd);
    defer _ = linux.close(@intCast(root_fd));

    ret = linux.renameat(
        @intCast(root_fd),
        name_nested_dir ++ "/" ++ name_nested_file1,
        @intCast(root_fd),
        name_nested_dir ++ "/" ++ name_nested_file2,
    );
    try utest.expectSuccess(ret);
    defer _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_nested_dir ++ "/" ++ name_nested_file2, 0);

    var buf: [32]u8 = undefined;
    const content = try readAll(init, name_nested_dir ++ "/" ++ name_nested_file2, &buf);
    try testing.expectEqualSlices(u8, content_a, content);
}

const Race = struct {
    var done_count = std.atomic.Value(usize).init(0);
    var success_count = std.atomic.Value(usize).init(0);

    fn RenameToFn(comptime dst: []const u8) fn (usize) callconv(.c) u8 {
        return struct {
            fn racer(_: usize) callconv(.c) u8 {
                const ret = linux.renameat(
                    linux.AT.FDCWD,
                    Test.base_dir ++ name_race_src,
                    linux.AT.FDCWD,
                    Test.base_dir ++ dst,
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
    const init = utest.getInit();

    const iterations = 16;
    var iter: usize = 0;
    while (iter < iterations) : (iter += 1) {
        try createWith(init, name_race_src, content_a);

        Race.done_count.store(0, .release);
        Race.success_count.store(0, .release);

        // Rename by two different threads.
        _ = try utest.task.spawnThread(Race.RenameToFn(name_race_dst1), 0);
        _ = try utest.task.spawnThread(Race.RenameToFn(name_race_dst2), 0);
        Race.waitDone();

        try testing.expectEqual(2, Race.done_count.load(.acquire));
        try testing.expectEqual(1, Race.success_count.load(.acquire));

        // Clean up.
        _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_race_dst1, 0);
        _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_race_dst2, 0);
        _ = linux.unlinkat(linux.AT.FDCWD, Test.base_dir ++ name_race_src, 0);
    }
}

// =============================================================
// Helpers
// =============================================================

/// Create a file with the given name under `Test.base_dir` and write `content` to it.
fn createWith(init: anytype, name: []const u8, content: []const u8) !void {
    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);

    const file = try dir.createFile(init.io, name, .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, content);
}

/// Read the whole content of the file with the given name under `Test.base_dir`.
fn readAll(init: anytype, name: []const u8, buf: []u8) ![]u8 {
    const dir = try std.Io.Dir.openDirAbsolute(init.io, Test.base_dir, .{});
    defer dir.close(init.io);

    const file = try dir.openFile(init.io, name, .{});
    defer file.close(init.io);

    var reader = file.reader(init.io, &.{});
    const n = try reader.interface.readSliceShort(buf);
    return buf[0..n];
}

test "rename updates the times of the directory" {
    const dir = Test.base_dir ++ "tmsdir";
    const a = dir ++ "/a";
    const b = dir ++ "/b";

    try utest.expectSuccess(linux.mkdir(dir, 0o755));
    defer _ = linux.rmdir(dir);
    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);

    const before = try fs.resetDirTimes(dir);
    try utest.expectSuccess(linux.rename(a, b));
    defer _ = linux.unlink(b);
    try fs.expectDirTimesUpdated(dir, before);
}

test "rename across directories updates the times of both directories" {
    const src = Test.base_dir ++ "tmssrc";
    const dst = Test.base_dir ++ "tmsdst";
    const a = src ++ "/a";
    const b = dst ++ "/b";

    try utest.expectSuccess(linux.mkdir(src, 0o755));
    defer _ = linux.rmdir(src);
    try utest.expectSuccess(linux.mkdir(dst, 0o755));
    defer _ = linux.rmdir(dst);
    _ = linux.close(try fs.createfd(a));
    defer _ = linux.unlink(a);

    const src_before = try fs.resetDirTimes(src);
    const dst_before = try fs.resetDirTimes(dst);
    try utest.expectSuccess(linux.rename(a, b));
    defer _ = linux.unlink(b);
    try fs.expectDirTimesUpdated(src, src_before);
    try fs.expectDirTimesUpdated(dst, dst_before);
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
