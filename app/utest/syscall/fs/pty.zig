test "slave is not openable until unlocked" {
    const master = try openMaster();
    defer _ = linux.close(master);

    // Cannot get the slave index.
    var index: u32 = undefined;
    try utest.expectSuccess(linux.ioctl(master, tiocgptn, @intFromPtr(&index)));
    // Cannot open PTS.
    var buf: [32:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "/dev/pts/{d}", .{index}, 0);
    try utest.expectErrno(
        .IO,
        linux.open(path, .{ .ACCMODE = .RDWR }, 0),
    );
}

test "each master has a distinct slave" {
    var a = try Pty.open();
    defer a.close();
    var b = try Pty.open();
    defer b.close();

    var ia: u32 = undefined;
    var ib: u32 = undefined;
    _ = linux.ioctl(a.master, tiocgptn, @intFromPtr(&ia));
    _ = linux.ioctl(b.master, tiocgptn, @intFromPtr(&ib));
    try testing.expect(ia != ib);
}

test "data written to the master is read from the slave" {
    var pty = try Pty.open();
    defer pty.close();

    try writeAll(pty.master, "hello\n");

    // The input is sent to the slave.
    var buf: [16]u8 = undefined;
    const n = try readAll(pty.slave, &buf);
    try testing.expectEqualStrings("hello\n", buf[0..n]);

    // The input is echoed back to the master with post-processing.
    const m = try readAll(pty.master, &buf);
    try testing.expectEqualStrings("hello\r\n", buf[0..m]);
}

test "raw mode passes bytes through immediately" {
    var pty = try Pty.open();
    defer pty.close();
    try setRaw(pty.slave);

    try writeAll(pty.master, "ab");

    var buf: [16]u8 = undefined;
    const n = try readAll(pty.slave, &buf);
    try testing.expectEqualStrings("ab", buf[0..n]);
}

test "FIONREAD reports the number of bytes readable on the master" {
    var pty = try Pty.open();
    defer pty.close();

    const s = "abc";
    try writeAll(pty.slave, s);

    var n: i32 = 0;
    try utest.expectSuccess(linux.ioctl(pty.master, fionread, @intFromPtr(&n)));
    try testing.expectEqual(@as(i32, @intCast(s.len)), n);
}

test "window size is shared between the master and the slave" {
    var pty = try Pty.open();
    defer pty.close();

    var ws: std.posix.winsize = .{ .row = 30, .col = 100, .xpixel = 0, .ypixel = 0 };
    try utest.expectSuccess(linux.ioctl(pty.master, linux.T.IOCSWINSZ, @intFromPtr(&ws)));

    var got: std.posix.winsize = undefined;
    try utest.expectSuccess(linux.ioctl(pty.slave, linux.T.IOCGWINSZ, @intFromPtr(&got)));
    try testing.expectEqual(30, got.row);
    try testing.expectEqual(100, got.col);
}

test "non-blocking read of the master fails with EAGAIN when no data is available" {
    var pty = try Pty.open();
    defer pty.close();

    const flags = linux.fcntl(pty.master, linux.F.GETFL, 0);
    _ = linux.fcntl(pty.master, linux.F.SETFL, flags | @as(usize, @bitCast(@as(isize, 0o4000))));

    var buf: [4]u8 = undefined;
    try utest.expectErrno(
        .AGAIN,
        linux.read(pty.master, &buf, buf.len),
    );
}

test "poll reports the master readable once the slave writes" {
    var pty = try Pty.open();
    defer pty.close();

    var fds = [_]linux.pollfd{.{ .fd = pty.master, .events = linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(0, linux.poll(&fds, fds.len, 0));

    try writeAll(pty.slave, "x");
    try testing.expectEqual(1, linux.poll(&fds, fds.len, 1000));
    try testing.expect(fds[0].revents & linux.POLL.IN != 0);
}

test "reading the master after the slave is closed fails with EIO" {
    const pty = try Pty.open();
    defer _ = linux.close(pty.master);

    try writeAll(pty.slave, "x");
    _ = linux.close(pty.slave);

    // Pending data is delivered first.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(1, try readAll(pty.master, &buf));
    try utest.expectErrno(.IO, linux.read(pty.master, &buf, buf.len));
}

test "reading the slave after the master is closed returns EOF" {
    const pty = try Pty.open();
    defer _ = linux.close(pty.slave);

    _ = linux.close(pty.master);

    var buf: [8]u8 = undefined;
    try testing.expectEqual(0, try readAll(pty.slave, &buf));
}

test "PTY number is reusable after both sides are closed" {
    var first: u32 = undefined;

    // Open a PTY, get its number, and close it.
    {
        var pty = try Pty.open();
        _ = linux.ioctl(pty.master, tiocgptn, @intFromPtr(&first));
        pty.close();
    }

    // Check if the next open reuses the same PTY number.
    var pty = try Pty.open();
    defer pty.close();
    var second: u32 = undefined;
    _ = linux.ioctl(pty.master, tiocgptn, @intFromPtr(&second));
    try testing.expectEqual(first, second);

    // The reused PTY starts clean.
    try writeAll(pty.master, "z\n");
    var buf: [8]u8 = undefined;
    const n = try readAll(pty.slave, &buf);
    try testing.expectEqualStrings("z\n", buf[0..n]);
}

test "slave is visible in devpts only while the master is open" {
    // Open a PTY, get its number, and close it.
    var index: u32 = undefined;
    {
        const master = try openMaster();
        defer _ = linux.close(master);
        try utest.expectSuccess(linux.ioctl(master, tiocgptn, @intFromPtr(&index)));
    }

    var buf: [32:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "/dev/pts/{d}", .{index}, 0);

    // The PTS is not visible since the master is closed.
    try utest.expectErrno(.NOENT, statPath(path));
    try testing.expect(!try isListed(index));

    // A new PTY reuses the number and becomes visible.
    const master = try openMaster();
    var index2: u32 = undefined;
    try utest.expectSuccess(linux.ioctl(master, tiocgptn, @intFromPtr(&index2)));
    try testing.expectEqual(index, index2);
    try testing.expect(try isListed(index));

    // Opening the locked slave fails, but the lookup succeeds.
    try utest.expectErrno(.IO, statPath(path));
    var unlock: i32 = 0;
    try utest.expectSuccess(linux.ioctl(master, tiocsptlck, @intFromPtr(&unlock)));
    try utest.expectSuccess(statPath(path));

    // Disappears when the master is closed.
    _ = linux.close(master);
    try utest.expectErrno(.NOENT, statPath(path));
    try testing.expect(!try isListed(index));
}

test "PTY number is not reused until the slave is closed" {
    const pty = try Pty.open();
    defer _ = linux.close(pty.slave);

    var index: u32 = undefined;
    try utest.expectSuccess(linux.ioctl(pty.master, tiocgptn, @intFromPtr(&index)));

    // Close the master.
    _ = linux.close(pty.master);

    // The number is still occupied by the open slave.
    const master = try openMaster();
    defer _ = linux.close(master);
    var index2: u32 = undefined;
    try utest.expectSuccess(linux.ioctl(master, tiocgptn, @intFromPtr(&index2)));
    try testing.expect(index != index2);

    // The slave is hung up.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(0, try readAll(pty.slave, &buf));
}

test "session leader acquires the slave as its controlling terminal" {
    var pty = try Pty.open();
    defer pty.close();

    const s = "hello";
    shared_slave = pty.slave;
    try utest.runChild(struct {
        pub fn lambda() !void {
            const slave_fd = shared_slave;
            // Create a new session and make this process the session leader.
            if (linux.errno(linux.setsid()) != .SUCCESS) {
                return error.Setsid;
            }
            // Set the controlling terminal to the slave.
            if (linux.errno(linux.ioctl(slave_fd, tiocsctty, 0)) != .SUCCESS) {
                return error.Sctty;
            }

            // Check if the session ID of the slave is this process.
            var sid: u32 = 0;
            if (linux.errno(linux.ioctl(slave_fd, tiocgsid, @intFromPtr(&sid))) != .SUCCESS) {
                return error.Gsid;
            }
            if (sid != @as(u32, @intCast(linux.getpid()))) {
                return error.WrongSid;
            }

            // /dev/tty is the slave now.
            const tty: i32 = @intCast(linux.open("/dev/tty", .{ .ACCMODE = .RDWR }, 0));
            if (tty < 0) {
                return error.OpenTty;
            }
            if (linux.errno(linux.write(tty, s, s.len)) != .SUCCESS) {
                return error.WriteTty;
            }
        }
    });

    var buf: [16]u8 = undefined;
    const n = try readAll(pty.master, &buf);
    try testing.expectEqualStrings(s, buf[0..n]);
}

test "Ctrl+C written to the master interrupts the foreground process" {
    var pty = try Pty.open();
    defer pty.close();

    const ret = linux.fork();
    if (ret == 0) {
        // Make this process session leader and set the controlling terminal to the slave.
        _ = linux.setsid();
        _ = linux.ioctl(pty.slave, tiocsctty, 0);
        // Read Ctrl+C from the slave and be interrupted.
        var buf: [1]u8 = undefined;
        _ = linux.read(pty.slave, &buf, buf.len);

        // Unreachable.
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    utest.sleepMs(100);
    // Send Ctrl+C to the master.
    try writeAll(pty.master, "\x03");
    try utest.expectWaitChildSignaled(child, .INT);
}

test "Ctrl+Z written to the master stops the foreground process" {
    var pty = try Pty.open();
    defer pty.close();

    const ret = linux.fork();
    if (ret == 0) {
        // Make this process session leader and set the controlling terminal to the slave.
        _ = linux.setsid();
        _ = linux.ioctl(pty.slave, tiocsctty, 0);
        // Receive SIGTSTP and be stopped.
        var buf: [1]u8 = undefined;
        _ = linux.read(pty.slave, &buf, buf.len);

        // Unreachable.
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);
    defer {
        _ = linux.kill(child, .KILL);
        var reaped: i32 = undefined;
        _ = linux.wait4(child, &reaped, 0, null);
    }

    // Send Ctrl+Z to the master.
    utest.sleepMs(100);
    try writeAll(pty.master, "\x1a");

    var status: i32 = undefined;
    try testing.expectEqual(
        @as(usize, @intCast(child)),
        linux.wait4(child, &status, linux.W.UNTRACED, null),
    );
    try testing.expect(linux.W.IFSTOPPED(@bitCast(status)));
}

test "closing the master hangs up the session" {
    const pty = try Pty.open();
    defer _ = linux.close(pty.slave);

    const ret = linux.fork();
    if (ret == 0) {
        // Make this process session leader and set the controlling terminal to the slave.
        _ = linux.setsid();
        _ = linux.ioctl(pty.slave, tiocsctty, 0);

        // Now master is closed.
        _ = linux.close(pty.master);

        // Wait for SIGHUP.
        var buf: [1]u8 = undefined;
        _ = linux.read(pty.slave, &buf, buf.len);

        // Unreachable.
        linux.exit_group(2);
    }
    const child: linux.pid_t = @intCast(ret);
    try testing.expect(child > 0);

    // Close the master to trigger SIGHUP in the child.
    utest.sleepMs(100);
    _ = linux.close(pty.master);

    try utest.expectWaitChildSignaled(child, .HUP);
}

// =============================================================
// Helpers
// =============================================================

// ioctl request codes.
const tiocgptn: u32 = 0x8004_5430;
const tiocsptlck: u32 = 0x4004_5431;
const tiocgsid: u32 = 0x0000_5429;
const tiocsctty: u32 = 0x0000_540E;
const fionread: u32 = 0x0000_541B;

/// Slave fd handed over to a child via fork.
var shared_slave: i32 = undefined;

const Pty = struct {
    master: i32,
    slave: i32,

    /// Open a new PTY, unlock it, and return the master and slave fds.
    fn open() !Pty {
        const master = try openMaster();
        errdefer _ = linux.close(master);

        var unlock: i32 = 0;
        try utest.expectSuccess(linux.ioctl(master, tiocsptlck, @intFromPtr(&unlock)));

        const slave = try openSlave(master);
        return .{ .master = master, .slave = slave };
    }

    /// Close the master and slave fds.
    fn close(self: *Pty) void {
        _ = linux.close(self.master);
        _ = linux.close(self.slave);
    }
};

/// Open PTMX and return the master file descriptor.
fn openMaster() !i32 {
    const fd = linux.open("/dev/ptmx", .{
        .ACCMODE = .RDWR,
        .NOCTTY = true, // utest already has its controlling terminal
    }, 0);
    try utest.expectSuccess(fd);
    return @intCast(fd);
}

/// Open slave-side of PTY.
fn openSlave(master: i32) !i32 {
    var index: u32 = undefined;
    try utest.expectSuccess(linux.ioctl(master, tiocgptn, @intFromPtr(&index)));

    var buf: [32:0]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "/dev/pts/{d}", .{index}, 0);
    const fd = linux.open(path, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true, // utest already has its controlling terminal
    }, 0);
    try utest.expectSuccess(fd);
    return @intCast(fd);
}

/// Get the status of the file.
fn statPath(path: [:0]const u8) usize {
    var statxbuf: linux.Statx align(8) = undefined;
    return linux.statx(linux.AT.FDCWD, path, 0, linux.STATX.BASIC_STATS, &statxbuf);
}

/// Check if the PTY number is listed in /dev/pts.
fn isListed(index: u32) !bool {
    const ret = linux.open("/dev/pts", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    try utest.expectSuccess(ret);
    const dir: i32 = @intCast(ret);
    defer _ = linux.close(dir);

    var want_buf: [16]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{d}", .{index});

    var buf: [1024]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dir, &buf, buf.len);
        try utest.expectSuccess(n);
        if (n == 0) return false;

        var offset: usize = 0;
        while (offset < n) {
            const entry: *const linux.dirent64 = @ptrCast(@alignCast(&buf[offset]));
            const name: [*:0]const u8 = @ptrCast(&buf[offset + @offsetOf(linux.dirent64, "name")]);
            if (std.mem.eql(u8, std.mem.span(name), want)) {
                return true;
            }
            offset += entry.reclen;
        }
    }
}

/// Read all available data from the fd into the buffer.
fn readAll(fd: i32, buf: []u8) !usize {
    const ret = linux.read(fd, buf.ptr, buf.len);
    try utest.expectSuccess(ret);
    return ret;
}

/// Write all data to the fd.
fn writeAll(fd: i32, data: []const u8) !void {
    const ret = linux.write(fd, data.ptr, data.len);
    try utest.expectSuccess(ret);
    try testing.expectEqual(data.len, ret);
}

/// Set the terminal referred by the fd into raw mode.
fn setRaw(fd: i32) !void {
    var t: linux.termios = undefined;
    try utest.expectSuccess(linux.tcgetattr(fd, &t));
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.cc[@backingInt(linux.V.MIN)] = 1;
    t.cc[@backingInt(linux.V.TIME)] = 0;
    try utest.expectSuccess(linux.tcsetattr(fd, .NOW, &t));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const utest = @import("utest");
