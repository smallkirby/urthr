//! Generator of `File.Ops` for read-only procfs files.
//!
//! The file content is generated on demand and cached for sequential reads.
//! The content is generated when the one of following conditions are met:
//! - The read starts from the beginning of the file.
//! - The content has not been generated yet on read.
//!

/// Function to write the whole content of a file.
///
/// If the file belongs to PID directory, `tgid` is TGID of that directory.
const Generator = fn (tgid: ?Tgid, writer: *Writer) Writer.Error!void;

/// Per-open context of a regular file.
const FileImpl = struct {
    /// Snapshot of the file content.
    content: Writer.Allocating,
    /// Protects the content.
    lock: Mutex = .{},
};

/// Generate file operations.
pub fn fops(comptime generator: Generator) File.Ops {
    const S = struct {
        fn read(file: *File, buf: []u8, pos: usize) fs.Error!usize {
            return readContent(file, buf, pos, generator);
        }
    };

    return .{
        .open = open,
        .iterate = iterate,
        .read = S.read,
        .close = close,
        .poll = poll,
    };
}

/// Create file context and initialize its content buffer.
fn open(_: *fs.Inode, allocator: Allocator) fs.Error!*anyopaque {
    const file = try allocator.create(FileImpl);
    file.* = .{ .content = .init(allocator) };
    return @ptrCast(file);
}

/// File does not support iteration.
fn iterate(_: *File.Iterator, _: Allocator) fs.Error!?File.IterResult {
    return fs.Error.NotDirectory;
}

/// Release file context and free its resources.
fn close(ctx: *anyopaque, allocator: Allocator) void {
    const file: *FileImpl = @ptrCast(@alignCast(ctx));
    file.content.deinit();
    allocator.destroy(file);
}

/// File always reports readable.
fn poll(_: *File) fs.Error!fs.PollResult {
    return .{ .events = .{ .in = true } };
}

/// Read the content of the file into the buffer.
///
/// If the file content has not been generated yet,
/// or the read starts from the beginning, the content is newly generated.
fn readContent(file: *File, buf: []u8, pos: usize, generator: *const Generator) fs.Error!usize {
    const ctx: *FileImpl = @ptrCast(@alignCast(file.ctx));
    ctx.lock.lock();
    defer ctx.lock.unlock();

    if (pos == 0 or ctx.content.written().len == 0) {
        ctx.content.clearRetainingCapacity();

        const tgid = ProcFs.tgidOf(file.path.dentry.getInode());
        generator(tgid, &ctx.content.writer) catch {
            ctx.content.clearRetainingCapacity();
            return fs.Error.OutOfMemory;
        };
    }

    const content = ctx.content.written();
    if (pos >= content.len) return 0;
    const n = @min(content.len - pos, buf.len);
    @memcpy(buf[0..n], content[pos..][0..n]);

    return n;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const urd = @import("urthr");
const fs = urd.fs;
const File = fs.File;
const ProcFs = urd.fs.ProcFs;
const Mutex = urd.sync.Mutex;
const Tgid = urd.task.thread.Tgid;
