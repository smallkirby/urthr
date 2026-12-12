//! Fault-safe access to user-space memory.
//!
//! These APIs must be called while IRQs are enabled.

pub const Error = error{Fault};

/// Check if the given virtual address range is entirely within the user space.
///
/// This function does not check if the address is actually mapped or accessible.
/// Instead, it just checks if the range falls within the known valid user-space range.
///
/// A zero-length range is always reported as valid.
pub fn accessOk(uaddr: usize, len: usize) bool {
    if (len == 0) return true;
    const end = std.math.add(usize, uaddr, len) catch return false;
    const user = urd.mem.vmap.user;
    return user.start <= uaddr and end <= user.end;
}

/// I/O writer for user-space memory.
pub const Writer = struct {
    const Self = @This();

    /// User address of the memory to write data to.
    addr: usize,
    /// Length of the user memory.
    len: usize,
    /// I/O writer interface.
    writer: std.Io.Writer,
    /// Number of bytes successfully written.
    done: usize,
    /// Failure reason.
    err: ?enum {
        /// User buffer is full.
        /// `done` indicates the number of bytes successfully written to the buffer.
        full,
        /// Fault occurred while accessing user memory.
        fault,
    } = null,

    pub fn init(uaddr: usize, len: usize) Self {
        return .{
            .addr = uaddr,
            .len = len,
            .writer = .{ .vtable = &vtable, .buffer = &.{} },
            .done = 0,
        };
    }

    /// Returns the remaining capacity of the user-space buffer.
    pub fn capacity(self: *const Self) usize {
        return self.len - self.done;
    }

    const vtable = std.Io.Writer.VTable{
        .drain = drain,
    };

    fn drain(w: *std.Io.Writer, data: []const []const u8, _: usize) !usize {
        const self: *Self = @fieldParentPtr("writer", w);
        var written: usize = 0;
        for (data) |bytes| {
            if (self.done + bytes.len > self.len) {
                self.err = .full;
                return std.Io.Writer.Error.WriteFailed;
            }

            copyToUser(self.addr + self.done, bytes) catch {
                self.err = .fault;
                return std.Io.Writer.Error.WriteFailed;
            };
            written += bytes.len;
            self.done += bytes.len;
        }
        return written;
    }
};

/// Copies data from the user address into the kernel buffer.
///
/// Returns error if the range is invalid or a byte cannot be read.
/// On error, the contents of the destination buffer are undefined.
pub fn copyFromUser(dst: []u8, uaddr: anytype) Error!void {
    const up = userAddress(uaddr);
    if (!accessOk(up, dst.len)) return Error.Fault;
    if (dst.len == 0) return;

    const remaining = arch.uaccess.copy(
        dst.ptr,
        @as([*]allowzero const u8, @ptrFromInt(up)),
        dst.len,
    );
    if (remaining != 0) return Error.Fault;
}

/// Copies data from the kernel buffer into the user address.
///
/// Returns error if the range is invalid or a byte cannot be written.
/// On error, the contents of the user memory are undefined.
pub fn copyToUser(uaddr: anytype, src: []const u8) Error!void {
    const up = userAddress(uaddr);
    if (!accessOk(up, src.len)) return Error.Fault;
    if (src.len == 0) return;

    const remaining = arch.uaccess.copy(
        @as([*]allowzero u8, @ptrFromInt(up)),
        src.ptr,
        src.len,
    );
    if (remaining != 0) return Error.Fault;
}

/// Copies data from the source to the destination.
///
/// This function does not validate the source nor destination addresses.
pub fn copy(dst: anytype, src: anytype, len: usize) Error!void {
    const daddr = userAddress(dst);
    const saddr = userAddress(src);

    const remaining = arch.uaccess.copy(
        @as([*]allowzero u8, @ptrFromInt(daddr)),
        @as([*]allowzero const u8, @ptrFromInt(saddr)),
        len,
    );
    if (remaining != 0) return Error.Fault;
}

/// Copies a slice of `T` values from the kernel slice into the user address.
pub fn copySliceToUser(comptime T: type, uaddr: anytype, src: []const T) Error!void {
    try copyToUser(userAddress(uaddr), std.mem.sliceAsBytes(src));
}

/// Copies a slice of `T` values from the user address into the kernel slice.
pub fn copySliceFromUser(comptime T: type, dst: []T, uaddr: anytype) Error!void {
    try copyFromUser(std.mem.sliceAsBytes(dst), userAddress(uaddr));
}

/// Copies a NULL-terminated string from the user address.
///
/// Returns the string without the terminating NULL byte.
pub fn copyString(dst: []u8, uaddr: usize) Error![]u8 {
    var done: usize = 0;
    while (done < dst.len) {
        // Not cross page boundary.
        const page_size = urd.mem.page_size;
        const to_page = page_size - ((uaddr + done) & (page_size - 1));
        const want = @min(to_page, dst.len - done);

        // Copy from user space.
        try copyFromUser(dst[done .. done + want], uaddr + done);

        // Find the NULL-terminator.
        if (std.mem.indexOfScalar(u8, dst[done .. done + want], 0)) |rel| {
            return dst[0 .. done + rel];
        }
        done += want;
    }

    // NULL not found.
    return Error.Fault;
}

/// Read a single value of type `T` from user address.
pub fn getUser(comptime T: type, uptr: anytype) Error!T {
    var val: T = undefined;
    try copyFromUser(std.mem.asBytes(&val), userAddress(uptr));
    return val;
}

/// Write a single value of type `T` to user address.
pub fn putUser(comptime T: type, uptr: anytype, val: T) Error!void {
    try copyToUser(userAddress(uptr), std.mem.asBytes(&val));
}

/// Allow access to user-space memory by supervisor mode.
pub fn allowUserAccess() void {
    arch.uaccess.allowUserAccess();
}

/// Disallow access to user-space memory by supervisor mode.
pub fn disallowUserAccess() void {
    arch.uaccess.disallowUserAccess();
}

/// Convert the given value to a user pointer.
fn userAddress(uaddr: anytype) usize {
    return switch (@typeInfo(@TypeOf(uaddr))) {
        .pointer => |pointer| switch (pointer.size) {
            .one, .many, .c => @intFromPtr(uaddr),
            .slice => @intFromPtr(uaddr.ptr),
        },
        .int => uaddr,
        else => unreachable,
    };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const arch = @import("arch").impl;
const urd = @import("urthr");
