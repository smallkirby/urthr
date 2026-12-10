//! Pipe filesystem.
//!
//! Anonymous pseudo-filesystem backing kernel pipe objects.
//!
//! Not mounted in the VFS tree.

const Self = @This();

/// Size in bytes of the pipe ring buffer in bytes.
const buf_size = 64 * 1024;

/// Mount of this filesystem.
mount: *fs.Mount,
/// Memory allocator.
allocator: Allocator,

/// Pair of files of a pipe.
pub const PipePair = struct {
    /// Read-end of the pipe.
    read: *fs.File,
    /// Write-end of the pipe.
    write: *fs.File,
};

/// Initialize a pipe filesystem instance.
pub fn init(allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .mount = try fs.Mount.createAnon(self, &pipe_fsops, allocator),
    };

    return self;
}

/// Pipe-specific inode implementation.
const InodeImpl = struct {
    /// Common part of the inode.
    common: fs.Inode,

    /// Ring buffer data.
    data: [buf_size]u8 = undefined,
    /// Index of the next byte to read.
    read_pos: usize = 0,
    /// Number of bytes currently buffered.
    buf_len: usize = 0,

    /// Lock protecting all fields below.
    lock: Mutex = .{},
    /// Signaled when data becomes available.
    rcv: CondVar = .{},
    /// Signaled when buffer space becomes available.
    wcv: CondVar = .{},
    /// Signaled to wake pollers on the read-end.
    rpoll: Event = .{},
    /// Signaled to wake pollers on the write-end.
    wpoll: Event = .{},

    /// Number of open read-end file objects.
    readers: usize = 1,
    /// Number of open write-end file objects.
    writers: usize = 1,

    /// Memory allocator.
    allocator: Allocator,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }

    /// Copy bytes out of the ring buffer.
    pub fn read(self: *InodeImpl, out: []u8) usize {
        rtt.expect(self.lock.isLocked());

        const n = @min(out.len, self.buf_len);
        const first = @min(n, buf_size - self.read_pos);
        @memcpy(out[0..first], self.data[self.read_pos..][0..first]);
        @memcpy(out[first..n], self.data[0 .. n - first]);
        self.read_pos = (self.read_pos + n) % buf_size;
        self.buf_len -= n;

        return n;
    }

    /// Copy bytes into the ring buffer.
    ///
    /// If the buffer is full, only a partial write is performed.
    pub fn write(self: *InodeImpl, data: []const u8) usize {
        rtt.expect(self.lock.isLocked());

        const space = buf_size - self.buf_len;
        const n = @min(data.len, space);
        const write_pos = (self.read_pos + self.buf_len) % buf_size;
        const first = @min(n, buf_size - write_pos);
        @memcpy(self.data[write_pos..][0..first], data[0..first]);
        @memcpy(self.data[0 .. n - first], data[first..n]);
        self.buf_len += n;

        return n;
    }

    /// Check if the ring buffer is empty.
    pub fn isEmpty(self: *InodeImpl) bool {
        rtt.expect(self.lock.isLocked());
        return self.buf_len == 0;
    }

    /// Check if the ring buffer is full.
    pub fn isFull(self: *InodeImpl) bool {
        rtt.expect(self.lock.isLocked());
        return self.buf_len == buf_size;
    }
};

/// Per-open context.
const FileCtx = struct {
    /// Pointer to the pipe inode.
    pipe: *InodeImpl,
    /// Which end of the pipe.
    end: End,

    const End = enum {
        /// Read-end of the pipe.
        read,
        /// Write-end of the pipe.
        write,
    };
};

/// Allocate a new pipe and return its read and write file objects.
pub fn createPipe(self: *Self) fs.Error!PipePair {
    const allocator = self.allocator;

    // Initialize the pipe inode.
    const pipe = try allocator.create(InodeImpl);
    pipe.* = .{
        .common = .{
            .number = 0,
            .size = 0,
            .ftype = .regular,
            .iops = pipe_iops,
            .fops = undefined,
        },
        .allocator = allocator,
    };

    // Create read- and write-end disconnected dentries.
    // The dentry takes over the inode reference only on success.
    const rdentry = fs.Dentry.create(
        "",
        &pipe.common,
        null,
        allocator,
    ) catch |err| {
        pipe.common.unref();
        return err;
    };
    errdefer rdentry.unref();

    pipe.common.ref(); // +1 for the write-end dentry

    const wdentry = fs.Dentry.create(
        "",
        &pipe.common,
        null,
        allocator,
    ) catch |err| {
        pipe.common.unref();
        return err;
    };
    errdefer wdentry.unref();

    // Create pipe instance context for read- and write-end files.
    const rctx = try allocator.create(FileCtx);
    errdefer allocator.destroy(rctx);
    rctx.* = .{ .pipe = pipe, .end = .read };

    const wctx = try allocator.create(FileCtx);
    errdefer allocator.destroy(wctx);
    wctx.* = .{ .pipe = pipe, .end = .write };

    // Create read-end file.
    const read_file = try allocator.create(fs.File);
    errdefer allocator.destroy(read_file);
    read_file.* = .{
        .path = .{ .dentry = rdentry, .mount = self.mount },
        .offset = 0,
        .access = .read_only,
        .seekable = false,
        .ops = read_fops,
        .ctx = rctx,
        .allocator = allocator,
    };

    // Create write-end file.
    const write_file = try allocator.create(fs.File);
    errdefer allocator.destroy(write_file);
    write_file.* = .{
        .path = .{ .dentry = wdentry, .mount = self.mount },
        .offset = 0,
        .access = .write_only,
        .seekable = false,
        .ops = write_fops,
        .ctx = wctx,
        .allocator = allocator,
    };

    return .{ .read = read_file, .write = write_file };
}

/// Whether the file is an end of a pipe.
pub fn isPipe(file: *const fs.File) bool {
    return file.ops.close == &fClose;
}

// =============================================================
// FS vtable
// =============================================================

const pipe_fsops = fs.FileSystem.Vtable{
    .statfs = &fsStatfs,
};

fn fsStatfs(_: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    return .{ .fs_type = .pipefs };
}

// =============================================================
// Inode vtable
// =============================================================

const pipe_iops = fs.Inode.Ops{
    .lookup = &iLookup,
    .deinit = &iDeinit,
};

fn iLookup(_: *fs.Inode, _: []const u8) fs.Error!?*fs.Inode {
    // No FS hierarchy.
    return null;
}

fn iDeinit(inode: *fs.Inode) void {
    const pipe = InodeImpl.from(inode);
    pipe.allocator.destroy(pipe);
}

// =============================================================
// File vtables
// =============================================================

const read_fops = fs.File.Ops{
    .open = &fOpen,
    .iterate = &fIterate,
    .read = &frRead,
    .write = null,
    .close = &fClose,
    .poll = &frPoll,
};

const write_fops = fs.File.Ops{
    .open = &fOpen,
    .iterate = &fIterate,
    .read = &fwRead,
    .write = &frWrite,
    .close = &fClose,
    .poll = &fwPoll,
};

fn fOpen(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    @panic("pipe: open() must not be called.");
}

fn fIterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

/// Read from write-end.
fn fwRead(_: *fs.File, _: []u8, _: usize) fs.Error!usize {
    // Read from write-end is not supported.
    return fs.Error.Unsupported;
}

/// Read from read-end.
fn frRead(file: *fs.File, buf: []u8, _: usize) fs.Error!usize {
    if (buf.len == 0) return 0;

    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    const pipe = ctx.pipe;

    pipe.lock.lock();
    defer pipe.lock.unlock();

    while (pipe.isEmpty()) {
        if (pipe.writers == 0) {
            return 0; // EOF
        }
        if (file.status_flags.nonblock) {
            return fs.Error.WouldBlock;
        }
        pipe.rcv.wait(&pipe.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    const n = pipe.read(buf);
    pipe.wcv.broadcast();
    pipe.wpoll.wakeAll();
    return n;
}

/// Write to write-end.
fn frWrite(file: *fs.File, buf: []const u8, _: usize) fs.Error!usize {
    if (buf.len == 0) return 0;

    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    const pipe = ctx.pipe;

    pipe.lock.lock();
    defer pipe.lock.unlock();

    while (pipe.isFull()) {
        if (pipe.readers == 0) {
            signal.push(.pipe);
            return fs.Error.BrokenPipe;
        }
        if (file.status_flags.nonblock) {
            return fs.Error.WouldBlock;
        }
        pipe.wcv.wait(&pipe.lock, .interruptible) catch {
            return fs.Error.Interrupted;
        };
    }

    if (pipe.readers == 0) {
        signal.push(.pipe);
        return fs.Error.BrokenPipe;
    }

    const n = pipe.write(buf);
    pipe.rcv.broadcast();
    pipe.rpoll.wakeAll();
    return n;
}

fn fClose(context: *anyopaque, allocator: Allocator) void {
    const ctx: *FileCtx = @ptrCast(@alignCast(context));
    const pipe = ctx.pipe;

    pipe.lock.lock();
    switch (ctx.end) {
        .read => {
            pipe.readers -= 1;
            if (pipe.readers == 0) {
                pipe.wcv.broadcast();
                pipe.wpoll.wakeAll();
            }
        },
        .write => {
            pipe.writers -= 1;
            if (pipe.writers == 0) {
                pipe.rcv.broadcast();
                pipe.rpoll.wakeAll();
            }
        },
    }
    pipe.lock.unlock();

    allocator.destroy(ctx);
}

/// Poll on read-end.
fn frPoll(file: *fs.File) fs.Error!fs.PollResult {
    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    const pipe = ctx.pipe;

    pipe.lock.lock();
    defer pipe.lock.unlock();

    return .{
        .events = .{
            .in = pipe.buf_len > 0 or pipe.writers == 0,
        },
        .wait = &pipe.rpoll,
    };
}

/// Poll on write-end.
fn fwPoll(file: *fs.File) fs.Error!fs.PollResult {
    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    const pipe = ctx.pipe;

    pipe.lock.lock();
    defer pipe.lock.unlock();

    return .{
        .events = .{
            .out = pipe.buf_len < buf_size and pipe.readers > 0,
        },
        .wait = &pipe.wpoll,
    };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const fs = urd.fs;
const signal = urd.task.signal;
const Mutex = urd.sync.Mutex;
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
