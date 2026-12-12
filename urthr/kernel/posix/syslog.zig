/// syscall: syslog
pub fn sysSyslog(action: LogAction, buf: usize, len: i32) ReturnType {
    // Temporary buffer for reading log entries.
    var tmpbuf: [klog.max_text_len]u8 = undefined;

    // TODO: should check privileges for certain actions.

    switch (action) {
        .close, .open => {
            return .success(0);
        },

        .read => {
            return .err(.inval); // TODO: unsupported
        },

        // TODO: this action should read the last bytes from the log buffer.
        .read_all, .read_clear => {
            if (buf == 0) {
                return .err(.inval);
            }
            const length = std.math.cast(usize, len) orelse {
                return .err(.inval);
            };

            var uw = uaccess.Writer.init(buf, length);
            var cursor: klog.Cursor = .{};
            while (klog.read(&cursor, &tmpbuf)) |entry| {
                putLogUser(&uw, entry) catch |e| switch (e) {
                    error.Fault => return .err(.fault),
                    error.Full => break,
                };
            }

            if (action == .read_clear) {
                klog.clear();
            }
            return .success(@intCast(uw.done));
        },

        .clear => {
            klog.clear();
            return .success(0);
        },

        .console_off, .console_on => {
            return .err(.inval); // TODO: unsupported
        },

        .console_level => {
            return .err(.inval); // TODO: unsupported
        },

        .size_unread => {
            return .success(@intCast(klog.getLogSize()));
        },

        .size_buffer => {
            return .success(@intCast(klog.buffer_capacity));
        },

        _ => {
            return .err(.inval);
        },
    }
}

/// Put a kernel logging entry into the user buffer.
fn putLogUser(w: *uaccess.Writer, entry: klog.Entry) error{ Fault, Full }!void {
    const level = LogLevel.from(entry.level);

    // Check if the formatted log entry fits into the user buffer.
    const total = std.fmt.count("<{d}>[{d:0>6}.{d:0>6}] {s}\n", .{
        level.int(),
        entry.timestamp / std.time.ns_per_s,
        (entry.timestamp % std.time.ns_per_s) / 1000,
        entry.text,
    });
    if (total > w.capacity()) {
        return error.Full;
    }

    w.writer.print("<{d}>[{d:0>6}.{d:0>6}] {s}\n", .{
        level.int(),
        entry.timestamp / std.time.ns_per_s,
        (entry.timestamp % std.time.ns_per_s) / 1000,
        entry.text,
    }) catch return switch (w.err.?) {
        .fault => error.Fault,
        .full => error.Full,
    };
}

/// Saved log level for console logging.
var saved_log_level: LogLevel = .from(klog.log_level);

/// syslog action type.
const LogAction = enum(i32) {
    /// nop.
    close = 0,
    /// nop.
    open = 1,
    /// Read from the log.
    /// Bytes read from the log disappears from the log buffer and can be read only once.
    read = 2,
    /// Read all messages remaining in the ring buffer.
    read_all = 3,
    /// Read and clear all messages remaining in the ring buffer.
    read_clear = 4,
    /// Clear all messages remaining in the ring buffer.
    ///
    /// This action does not really clear the ring buffer.
    /// Rather, it sets a kernel internal variable that determines the results of `read_all` and `read_clear`.
    clear = 5,
    /// Save the current logging level and sets the value to minimum.
    console_off = 6,
    /// Restore the saved console logging level.
    console_on = 7,
    /// Sets console logging level.
    console_level = 8,
    /// Gets the number of bytes currently available to be read from the log.
    size_unread = 9,
    /// Gets the total size of the kernel log buffer.
    size_buffer = 10,

    _,
};

/// syslog log level.
const LogLevel = enum(i32) {
    /// System is unusable.
    emerg = 0,
    /// Action must be taken immediately.
    alert = 1,
    /// Critical conditions.
    crit = 2,
    /// Error conditions.
    err = 3,
    /// Warning conditions.
    warning = 4,
    /// Normal but significant condition.
    notice = 5,
    /// Informational.
    info = 6,
    /// Debug-level messages.
    debug = 7,

    _,

    pub fn from(level: klog.Level) LogLevel {
        return switch (level) {
            .err => .err,
            .warn => .warning,
            .info => .info,
            .debug => .debug,
        };
    }

    pub fn int(self: LogLevel) i32 {
        return @backingInt(self);
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const urd = @import("urthr");
const klog = urd.klog;
const uaccess = urd.uaccess;
const ReturnType = urd.syscall.ReturnType;
