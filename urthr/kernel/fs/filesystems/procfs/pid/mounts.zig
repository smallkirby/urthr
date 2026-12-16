//! /proc/<pid>/mounts

pub const node: Node = .file("mounts", &seq.fops(generate));

fn generate(_: ?Tgid, writer: *Writer) Writer.Error!void {
    try urd.fs.forEachMount(writer, writeEntry);
}

/// Write a line for single mount.
fn writeEntry(writer: *Writer, mnt: *const Mount) Writer.Error!void {
    const stat = mnt.filesystem.statfs() catch FileSystem.Stat{};
    const name = fsname(stat.fs_type);
    const source = mnt.source orelse name;

    const mntpoint = urd.fs.getPath(.{
        .dentry = mnt.mntpoint,
        .mount = mnt.parent,
    }, allocator) catch {
        return error.WriteFailed;
    };
    defer allocator.free(mntpoint);

    try writer.print("{s} {s} {s} {s} 0 0\n", .{
        source,
        mntpoint,
        name,
        if (mnt.readonly) "ro" else "rw",
    });
}

/// Get the filesystem type name shown to the user.
fn fsname(t: FileSystem.Type) []const u8 {
    return switch (t) {
        .unknown => "unknown",
        .devfs => "devtmpfs",
        .fat32 => "vfat",
        .procfs => "proc",
        else => @tagName(t),
    };
}

const allocator = urd.mem.bin;

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const urd = @import("urthr");
const FileSystem = urd.fs.FileSystem;
const Mount = urd.fs.Mount;
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("../seq.zig");
