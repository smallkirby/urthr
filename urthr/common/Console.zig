//! Console interface.

const Self = @This();

vtable: Vtable,
ctx: *anyopaque,

pub const Vtable = struct {
    /// Print a single character to the console.
    putc: *const fn (ctx: *anyopaque, c: u8) void,
    /// Print a string to the console.
    ///
    /// When not provided, each character is printed using `putc`.
    write: ?*const fn (ctx: *anyopaque, s: []const u8) void = null,
    /// Ensure that all previous output has been transmitted.
    flush: *const fn (ctx: *anyopaque) void,
    /// Periodic housekeeping callback.
    tick: ?*const fn (ctx: *anyopaque) void = null,
};

/// Print a string to the console.
pub fn print(self: *Self, s: []const u8) usize {
    if (self.vtable.write) |f| {
        f(self.ctx, s);
        return s.len;
    }

    for (s) |b| {
        self.vtable.putc(self.ctx, b);
    }

    return s.len;
}

/// Print a string followed by a newline to the console.
pub fn println(self: *Self, s: []const u8) usize {
    const n = self.print(s);
    self.vtable.putc(self.ctx, '\n');
    return n + 1;
}

/// Run backend's periodic housekeeping.
pub fn tick(self: *Self) void {
    if (self.vtable.tick) |f| f(self.ctx);
}
