// =============================================================
// open: owner / group / other classes

test "open: owner class takes precedence over group and other" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o077);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdonly, .ACCES);
            try expectOpen(f, wronly, .ACCES);
        }
    });
}

test "open: group class takes precedence over other" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, .{ .uid = bob.uid, .gid = alice.gid }, 0o007);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdonly, .ACCES);
        }
    });
}

test "open: group class grants access" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, .{ .uid = bob.uid, .gid = alice.gid }, 0o060);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdwr, .SUCCESS);
        }
    });
}

test "open: other class grants access" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, bob, 0o004);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdonly, .SUCCESS);
            try expectOpen(f, wronly, .ACCES);
            try expectOpen(f, rdwr, .ACCES);
        }
    });
}

test "open: O_RDWR requires both read and write permission" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o400);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdonly, .SUCCESS);
            try expectOpen(f, wronly, .ACCES);
            try expectOpen(f, rdwr, .ACCES);
        }
    });
}

test "open: supplementary groups take effect" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, .{
        .uid = bob.uid,
        .gid = 3000,
    }, 0o060);

    // Not a member of the group.
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdwr, .ACCES);
        }
    });

    // A member of the group via the supplementary groups.
    try utest.runChild(struct {
        pub fn lambda() !void {
            // Only the privileged process can change the supplementary groups.
            const groups = [_]u32{3000};
            try utest.expectSuccess(linux.setgroups(groups.len, &groups));

            try dropTo(alice);
            try expectOpen(f, rdwr, .SUCCESS);
        }
    });
}

test "open: effective IDs are used rather than the real ones" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o600);
    try makeFile(mnt ++ "/g", root, 0o600);

    // Real UID is root, but the effective UID is Alice.
    try utest.runChild(struct {
        pub fn lambda() !void {
            try utest.expectSuccess(linux.setresgid(alice.gid, alice.gid, alice.gid));
            try utest.expectSuccess(linux.setresuid(0, alice.uid, 0));

            try expectOpen(f, rdwr, .SUCCESS);
            try expectOpen(mnt ++ "/g", rdonly, .ACCES);
        }
    });
}

test "open: super-user bypasses read and write permission" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, root, 0o000);
    try makeFile(mnt ++ "/g", alice, 0o000);

    try expectOpen(f, rdwr, .SUCCESS);
    try expectOpen(mnt ++ "/g", rdwr, .SUCCESS);
}

test "open: permission is not checked again on operations through the fd" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o600);
    try runAs(alice, struct {
        pub fn lambda() !void {
            const fd = linux.open(f, rdwr, 0);
            try utest.expectSuccess(fd);
            defer _ = linux.close(@intCast(fd));

            try utest.expectSuccess(linux.chmod(f, 0o000));
            try testing.expectEqual(3, linux.write(@intCast(fd), "abc", 3));
            try expectOpen(f, rdonly, .ACCES);
        }
    });
}

test "open: O_TRUNC with write-only requires write permission" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o444);
    try writeFile(f, "abc");

    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, .{ .ACCMODE = .WRONLY, .TRUNC = true }, .ACCES);
            try testing.expectEqual(3, (try statOf(f)).size);
        }
    });
}

// =============================================================
// Path traversal

test "lookup: search permission is required on the directory" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o700);
    try makeFile(d ++ "/f", alice, 0o666);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(d ++ "/f", rdonly, .ACCES);
            var stx: linux.Statx = undefined;
            try expectErrno(.ACCES, linux.statx(linux.AT.FDCWD, d ++ "/f", 0, .{}, &stx));
        }
    });
}

test "lookup: search permission is required on every directory in the path" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o755);
    try makeDir(d ++ "/e", bob, 0o700);
    try makeFile(d ++ "/e/f", alice, 0o666);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(d ++ "/e/f", rdonly, .ACCES);
        }
    });
}

test "lookup: search permission is enough to open a known name without read permission" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o711);
    try makeFile(d ++ "/f", bob, 0o644);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(d ++ "/f", rdonly, .SUCCESS);
            try expectOpen(d, rdonly, .ACCES);
        }
    });
}

test "lookup: execute permission of the final file is not needed to open it" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o600);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, rdwr, .SUCCESS);
        }
    });
}

test "lookup: a non-directory component fails with ENOTDIR regardless of its mode" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, bob, 0o000);
    try expectOpen(f ++ "/x", rdonly, .NOTDIR);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f ++ "/x", rdonly, .NOTDIR);
        }
    });
}

test "chdir requires search permission on the directory" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o644);
    try makeDir(d ++ "/e", bob, 0o755);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, linux.chdir(d));
            try expectErrno(.ACCES, linux.chdir(d ++ "/e"));
        }
    });
}

// =============================================================
// Creation

test "create: write and search permission on the parent are required" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(mnt ++ "/a", bob, 0o755);
    try makeDir(mnt ++ "/b", alice, 0o500);
    try makeDir(mnt ++ "/c", alice, 0o600);
    try makeDir(mnt ++ "/d", alice, 0o700);

    const create: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true };
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(mnt ++ "/a/n", create, .ACCES);
            try expectOpen(mnt ++ "/b/n", create, .ACCES);
            try expectOpen(mnt ++ "/c/n", create, .ACCES);
            try expectOpen(mnt ++ "/d/n", create, .SUCCESS);
        }
    });
}

test "create: O_CREAT on an existing file does not require write permission on the parent" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o644);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectOpen(f, .{
                .ACCMODE = .RDONLY,
                .CREAT = true,
            }, .SUCCESS);
        }
    });
}

test "create: a new file can be opened for writing even if its mode forbids it" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, alice, 0o700);
    try runAs(alice, struct {
        pub fn lambda() !void {
            const fd = linux.open(d ++ "/f", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o444);
            try utest.expectSuccess(fd);
            defer _ = linux.close(@intCast(fd));

            try testing.expectEqual(1, linux.write(@intCast(fd), "x", 1));
            try expectOpen(d ++ "/f", wronly, .ACCES);
        }
    });
}

test "create: mkdir and symlink require write and search permission on the parent" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o755);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, linux.mkdir(d ++ "/n", 0o755));
            try expectErrno(.ACCES, linux.symlink("target", d ++ "/l"));
        }
    });
}

test "create: new file, directory, and symlink are owned by the effective IDs of the creator" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, alice, 0o700);
    try runAs(alice, struct {
        pub fn lambda() !void {
            const fd = linux.open(d ++ "/f", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
            try utest.expectSuccess(fd);
            _ = linux.close(@intCast(fd));
            try utest.expectSuccess(linux.mkdir(d ++ "/e", 0o755));
            try utest.expectSuccess(linux.symlink("target", d ++ "/l"));

            try expectOwner(d ++ "/f", alice);
            try expectOwner(d ++ "/e", alice);
            try expectOwner(d ++ "/l", alice);
        }
    });
}

// =============================================================
// Removal

test "unlink: permission on the parent matters" {
    try setup();
    defer Tmpfs.deinit();

    // Parent is writable, but the file is not.
    try makeDir(mnt ++ "/a", root, 0o777);
    try makeFile(mnt ++ "/a/f", root, 0o000);
    // Parent is not writable, but the file is.
    try makeDir(mnt ++ "/b", root, 0o755);
    try makeFile(mnt ++ "/b/f", alice, 0o666);

    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, linux.unlink(mnt ++ "/b/f"));
            try utest.expectSuccess(linux.unlink(mnt ++ "/a/f"));
        }
    });
}

test "rmdir: permission on the parent matters" {
    try setup();
    defer Tmpfs.deinit();

    // Parent is writable, but the file is not.
    try makeDir(mnt ++ "/a", root, 0o777);
    try makeDir(mnt ++ "/a/e", root, 0o000);
    // Parent is not writable, but the file is.
    try makeDir(mnt ++ "/b", root, 0o755);
    try makeDir(mnt ++ "/b/e", alice, 0o777);

    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, linux.rmdir(mnt ++ "/b/e"));
            try utest.expectSuccess(linux.rmdir(mnt ++ "/a/e"));
        }
    });
}

test "rename: write and search permission on both parents are required" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(mnt ++ "/ro", root, 0o755);
    try makeDir(mnt ++ "/rw", root, 0o777);
    try makeFile(mnt ++ "/ro/f", alice, 0o600);
    try makeFile(mnt ++ "/rw/f", alice, 0o600);

    try runAs(alice, struct {
        pub fn lambda() !void {
            // The source parent is not writable.
            try expectErrno(.ACCES, linux.rename(mnt ++ "/ro/f", mnt ++ "/rw/g"));
            // The destination parent is not writable.
            try expectErrno(.ACCES, linux.rename(mnt ++ "/rw/f", mnt ++ "/ro/g"));
            // Both are writable.
            try utest.expectSuccess(linux.rename(mnt ++ "/rw/f", mnt ++ "/rw/g"));
        }
    });
}

// =============================================================
// chmod / chown

test "chmod: only the owner or the super-user can change the mode" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, bob, 0o666);
    try makeFile(mnt ++ "/g", alice, 0o600);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.PERM, linux.chmod(f, 0o600));
            try utest.expectSuccess(linux.chmod(mnt ++ "/g", 0o644));
        }
    });
    try utest.expectSuccess(linux.chmod(f, 0o600));
}

test "chmod: owner can change the mode regardless of the current mode" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o000);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try utest.expectSuccess(linux.chmod(f, 0o600));
        }
    });
}

test "chmod: group membership does not allow changing the mode" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, .{ .uid = bob.uid, .gid = alice.gid }, 0o777);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.PERM, linux.chmod(f, 0o700));
        }
    });
}

test "chown: only the super-user can change the owner user" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o644);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.PERM, linux.chown(f, bob.uid, alice.gid));
            try utest.expectSuccess(linux.chown(f, alice.uid, alice.gid));
        }
    });
    try utest.expectSuccess(linux.chown(f, bob.uid, bob.gid));
    try expectOwner(f, bob);
}

test "chown: non-owner cannot change the group" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, bob, 0o666);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.PERM, linux.chown(f, std.math.maxInt(u32), alice.gid));
        }
    });
}

test "chown: owner can change the group only to one they belong to" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o644);
    try utest.runChild(struct {
        pub fn lambda() !void {
            const groups = [_]u32{3000};
            try utest.expectSuccess(linux.setgroups(groups.len, &groups));
            try dropTo(alice);

            const keep = std.math.maxInt(u32);
            try expectErrno(.PERM, linux.chown(f, keep, bob.gid));
            try utest.expectSuccess(linux.chown(f, keep, 3000));
            try utest.expectSuccess(linux.chown(f, keep, alice.gid));
        }
    });
}

// =============================================================
// access / faccessat

test "access: mode bits are checked against the real user" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, root, 0o644);
    try makeFile(mnt ++ "/x", root, 0o755);

    try runAs(alice, struct {
        pub fn lambda() !void {
            try utest.expectSuccess(linux.access(f, linux.F_OK));
            try utest.expectSuccess(linux.access(f, linux.R_OK));
            try expectErrno(.ACCES, linux.access(f, linux.W_OK));
            try expectErrno(.ACCES, linux.access(f, linux.X_OK));
            try expectErrno(.ACCES, linux.access(f, linux.R_OK | linux.W_OK));
            try utest.expectSuccess(linux.access(mnt ++ "/x", linux.R_OK | linux.X_OK));
        }
    });
}

test "access: real IDs are used rather than the effective IDs" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, root, 0o600);
    try utest.runChild(struct {
        pub fn lambda() !void {
            // Real UID is alice, but the effective UID is root.
            try utest.expectSuccess(linux.setresgid(alice.gid, alice.gid, alice.gid));
            try utest.expectSuccess(linux.setresuid(alice.uid, 0, 0));

            try expectErrno(.ACCES, linux.access(f, linux.R_OK));
            try expectOpen(f, rdonly, .SUCCESS);
        }
    });
}

test "access: faccessat with a directory fd checks the permission too" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, root, 0o755);
    try makeFile(d ++ "/f", root, 0o644);

    try runAs(alice, struct {
        pub fn lambda() !void {
            const dfd = linux.open(d, rdonly, 0);
            try utest.expectSuccess(dfd);
            defer _ = linux.close(@intCast(dfd));

            try utest.expectSuccess(linux.faccessat(@intCast(dfd), "f", linux.R_OK, 0));
            try expectErrno(.ACCES, linux.faccessat(@intCast(dfd), "f", linux.W_OK, 0));
        }
    });
}

test "access: search permission on the directories in the path is required" {
    try setup();
    defer Tmpfs.deinit();

    try makeDir(d, bob, 0o700);
    try makeFile(d ++ "/f", alice, 0o666);
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, linux.access(d ++ "/f", linux.F_OK));
        }
    });
}

test "access: super-user needs at least one execute bit for X_OK" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o666);
    try makeFile(mnt ++ "/g", alice, 0o001);
    try makeFile(mnt ++ "/h", alice, 0o000);

    try expectErrno(.ACCES, linux.access(f, linux.X_OK));
    try utest.expectSuccess(linux.access(mnt ++ "/g", linux.X_OK));
    try utest.expectSuccess(linux.access(mnt ++ "/h", linux.R_OK | linux.W_OK));
}

test "access: W_OK on a read-only filesystem fails with EROFS" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, root, 0o666);
    try utest.expectSuccess(linux.mount(null, mnt, null, linux.MS.REMOUNT | linux.MS.RDONLY, 0));
    defer _ = linux.mount(null, mnt, null, linux.MS.REMOUNT, 0);

    try utest.expectSuccess(linux.access(f, linux.R_OK));
    try expectErrno(.ROFS, linux.access(f, linux.W_OK));
}

// =============================================================
// execve

test "execve: a file without execute permission fails with EACCES" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o666);
    try makeDir(d, alice, 0o777);

    // Non-root.
    try runAs(alice, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, tryExec(f));
            try expectErrno(.ACCES, tryExec(d));
        }
    });
    // Root also needs at least one execute bit.
    try runAs(root, struct {
        pub fn lambda() !void {
            try expectErrno(.ACCES, tryExec(f));
        }
    });
}

test "execve: execute permission is checked before the file format" {
    try setup();
    defer Tmpfs.deinit();

    try makeFile(f, alice, 0o700);
    try makeFile(mnt ++ "/g", bob, 0o700);

    try runAs(alice, struct {
        pub fn lambda() !void {
            // Executable but not a valid image.
            try expectErrno(.NOEXEC, tryExec(f));
            // Others cannot execute it.
            try expectErrno(.ACCES, tryExec(mnt ++ "/g"));
        }
    });
}

// =============================================================
// Helpers

// Test file paths.
const f = mnt ++ "/f";
const d = mnt ++ "/d";

/// Users.
const alice: Id = .{ .uid = 1000, .gid = 1000 };
const bob: Id = .{ .uid = 2000, .gid = 2000 };
const root: Id = .{ .uid = 0, .gid = 0 };

// Permissions.
const rdonly: linux.O = .{ .ACCMODE = .RDONLY };
const wronly: linux.O = .{ .ACCMODE = .WRONLY };
const rdwr: linux.O = .{ .ACCMODE = .RDWR };

/// User and group IDs.
const Id = struct {
    uid: u32,
    gid: u32,
};

/// Mount a fresh tmpfs whose root is owned by root with mode 0o755.
fn setup() !void {
    try Tmpfs.setup();
    errdefer Tmpfs.deinit();

    try utest.expectSuccess(linux.chown(mnt, 0, 0));
    try utest.expectSuccess(linux.chmod(mnt, 0o755));
}

/// Create an empty regular file with the given owner and mode.
fn makeFile(path: [*:0]const u8, owner: Id, mode: linux.mode_t) !void {
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try utest.expectSuccess(fd);
    _ = linux.close(@intCast(fd));

    try utest.expectSuccess(linux.chown(path, owner.uid, owner.gid));
    try utest.expectSuccess(linux.chmod(path, mode));
}

/// Create a directory with the given owner and mode.
fn makeDir(path: [*:0]const u8, owner: Id, mode: linux.mode_t) !void {
    try utest.expectSuccess(linux.mkdir(path, 0o700));
    try utest.expectSuccess(linux.chown(path, owner.uid, owner.gid));
    try utest.expectSuccess(linux.chmod(path, mode));
}

/// Write the data to the existing file as the calling user.
fn writeFile(path: [*:0]const u8, data: []const u8) !void {
    const fd = linux.open(path, wronly, 0);
    try utest.expectSuccess(fd);
    defer _ = linux.close(@intCast(fd));

    try testing.expectEqual(data.len, linux.write(@intCast(fd), data.ptr, data.len));
}

/// Run `T.lambda()` in a child process after switching its IDs to `id`.
fn runAs(comptime id: Id, comptime T: type) !void {
    try utest.runChild(struct {
        pub fn lambda() !void {
            try dropTo(id);
            try T.lambda();
        }
    });
}

/// Switch the real, effective, and saved IDs of the calling process to `id`.
fn dropTo(id: Id) !void {
    try utest.expectSuccess(linux.setresgid(id.gid, id.gid, id.gid));
    try utest.expectSuccess(linux.setresuid(id.uid, id.uid, id.uid));
}

/// Expect that `ret` is an `expected` errno.
fn expectErrno(expected: linux.E, ret: usize) !void {
    try testing.expectEqual(expected, linux.errno(ret));
}

/// Open the file with 0o644 and expect the result to be `expected`.
///
/// The file is closed immediately if opened.
fn expectOpen(path: [*:0]const u8, flags: linux.O, expected: linux.E) !void {
    const ret = linux.open(path, flags, 0o644);
    try expectErrno(expected, ret);
    if (expected == .SUCCESS) _ = linux.close(@intCast(ret));
}

/// Try executing the file.
fn tryExec(path: [*:0]const u8) usize {
    const argv = [_:null]?[*:0]const u8{path};
    const envp = [_:null]?[*:0]const u8{};
    return linux.execve(path, &argv, &envp);
}

/// Get the status of the file without following symlinks.
fn statOf(path: [*:0]const u8) !linux.Statx {
    var stx: linux.Statx = undefined;
    try utest.expectSuccess(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{
        .UID = true,
        .GID = true,
        .SIZE = true,
    }, &stx));
    return stx;
}

/// Expect that the file is owned by `owner`.
fn expectOwner(path: [*:0]const u8, owner: Id) !void {
    const stx = try statOf(path);
    try testing.expectEqual(owner.uid, stx.uid);
    try testing.expectEqual(owner.gid, stx.gid);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
const Tmpfs = utest.fs.Tmpfs;
const mnt = Tmpfs.mnt;
