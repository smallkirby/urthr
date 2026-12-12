/// Logger function type
pub const LogFn = *const fn (comptime format: []const u8, args: anytype) void;

/// Log level.
///
/// Can be configured by compile-time options. See build.zig.
pub const log_level: Level = switch (options.log_level) {
    .debug => .debug,
    .info => .info,
    .warn => .warn,
    .err => .err,
};

/// Logging level.
pub const Level = log_buffer.Level;
/// Log buffer cursor.
pub const Cursor = log_buffer.Cursor;
/// Log buffer entry.
pub const Entry = log_buffer.Entry;

/// Log implementation.
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    anyLog(switch (level) {
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
    }, scope, fmt, args);
}

/// Generic log implementation with scope.
pub fn anyLog(
    comptime level: []const u8,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (level.len > 5) {
        @compileError("Log level name too long: " ++ level);
    }
    const level_str = std.fmt.comptimePrint("[{s: <5}]", .{level});

    const scope_str = if (@tagName(scope).len <= 8) b: {
        break :b std.fmt.comptimePrint(
            "{s: <8}| ",
            .{@tagName(scope)},
        );
    } else b: {
        break :b std.fmt.comptimePrint(
            "{s: <7}-| ",
            .{@tagName(scope)[0..7]},
        );
    };

    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);

    const ts: u64 = getTimestamp();
    buffer.begin(tolevel(level), ts);
    defer buffer.commit();

    // Level prefix is printed only to system console.
    console.write(level_str ++ " ");
    // Content is written to both the console and the log buffer.
    writer.print(scope_str ++ fmt ++ "\r\n", args) catch {};
}

/// Serializes logging.
var lock: SpinLock = .{};

/// I/O writer instance.
var writer = std.Io.Writer{
    .vtable = &writer_vtable,
    .buffer = &.{},
};

const writer_vtable = std.Io.Writer.VTable{
    .drain = drain,
};

/// Write data to the console and the log buffer.
fn drain(_: *std.Io.Writer, data: []const []const u8, _: usize) !usize {
    var written: usize = 0;
    for (data) |bytes| {
        // Write to the console first.
        console.write(bytes);
        // Also write to the log buffer.
        buffer.append(bytes);

        written += bytes.len;
    }

    return written;
}

// =============================================================
// Log buffer

/// Maximum length in bytes of single log text.
pub const max_text_len = log_buffer.max_text_len;
/// Capacity of the kernel log buffer in bytes.
pub const buffer_capacity = 64 * units.kib;
/// Kernel log buffer.
var buffer: log_buffer.LogBuffer(buffer_capacity) = .{};
/// Whether the timestamp source is available.
var time_ready: bool = false;

/// Start recording timestamps in log records.
///
/// Log entries before this call will have no timestamp.
pub fn enableTimestamp() void {
    @atomicStore(bool, &time_ready, true, .release);
}

/// Read a record from the kernel log buffer.
///
/// Cursor is advanced as records are read.
pub fn read(cursor: *Cursor, out: []u8) ?Entry {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);
    return buffer.read(cursor, out);
}

/// Discard all records in the kernel log buffer.
pub fn clear() void {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);
    buffer.clear();
}

/// Get the size of the written log entries in bytes.
pub fn getLogSize() usize {
    const ie = lock.lockDisableIrq();
    defer lock.unlockRestoreIrq(ie);
    return buffer.used();
}

/// Convert a string representation of log level to the corresponding level enum.
fn tolevel(comptime level: []const u8) Level {
    return if (std.mem.eql(u8, level, "ERROR"))
        .err
    else if (std.mem.eql(u8, level, "WARN"))
        .warn
    else if (std.mem.eql(u8, level, "INFO"))
        .info
    else
        .debug;
}

/// Get the current timestamp in nanoseconds since boot.
///
/// If the time subsystem is not ready, returns 0.
inline fn getTimestamp() u64 {
    return if (@atomicLoad(bool, &time_ready, .acquire))
        urd.time.getMonotonic()
    else
        0;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const options = @import("options");
const urd = @import("urthr");
const SpinLock = urd.sync.SpinLock;
const common = @import("common");
const units = common.units;
const log_buffer = common.log_buffer;
const console = @import("console.zig");
