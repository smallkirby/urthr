//! Ring buffer of log records.
//!
//! This type does not synchronize. Callers must serialize all accesses.

/// Log level.
pub const Level = std.log.Level;

/// Maximum length of the text of one record.
pub const max_text_len = 1024;

/// Position in the stream of records.
pub const Cursor = struct {
    /// Absolute position in the stream of records.
    ///
    /// This position increases monotonically as new records are added.
    pos: u64 = 0,
};

/// Record data that can be read from the log buffer.
pub const Entry = struct {
    /// Sequence number.
    ///
    /// Monotonically increasing for records that were not discarded.
    seq: u64,
    /// Timestamp in nanoseconds since boot.
    timestamp: u64,
    /// Logging level.
    level: Level,
    /// Text of the record
    ///
    /// Might be truncated to fit the output buffer.
    text: []const u8,
};

/// Ring buffer of log records.
pub fn LogBuffer(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        /// Committed records.
        ring: RingBuffer(u8, capacity) = .{},
        /// Position of the oldest record in the ring.
        ///
        /// Tracks the start of the valid records in the ring buffer.
        /// When records are discarded, this value is advanced accordingly.
        start: u64 = 0,
        /// Sequence number of the next record.
        next_seq: u64 = 0,

        /// Record being written and not yet committed to the buffer.
        staging: Staging = .{},
        /// Whether we have an in-progress record not yet committed.
        writing: bool = false,

        /// In-flight record status.
        const Staging = struct {
            /// Text of the record being written.
            text: [max_text_len]u8 = undefined,
            /// Length of the text of the record being written.
            tlen: usize = 0,
            /// Level of the record being written.
            level: Level = .debug,
            /// Timestamp of the record being written.
            timestamp: u64 = 0,

            pub fn init(self: *Staging, level: Level, timestamp: u64) void {
                self.tlen = 0;
                self.level = level;
                self.timestamp = timestamp;
            }

            /// Trim the trailing line breaks from the staged text.
            pub fn trim(self: *Staging) void {
                var tlen = self.tlen;
                while (tlen > 0 and (self.text[tlen - 1] == '\n' or self.text[tlen - 1] == '\r')) {
                    tlen -= 1;
                }
                self.tlen = tlen;
            }

            /// Get the total length of the staged record including the header.
            pub fn len(self: *const Staging) usize {
                return LogHeader.size + self.tlen;
            }

            /// Capacity remaining for the staged text.
            pub fn tcapacity(self: *const Staging) usize {
                return max_text_len - self.tlen;
            }
        };

        /// Start a new record.
        pub fn begin(self: *Self, level: Level, timestamp: u64) void {
            rtt.expect(!self.writing);
            self.writing = true;
            self.staging.init(level, timestamp);
        }

        /// Append text to the record being written.
        ///
        /// Text beyond `max_text_len` is dropped.
        pub fn append(self: *Self, text: []const u8) void {
            if (!self.writing) return;

            const staging = &self.staging;
            const n = @min(text.len, staging.tcapacity());
            @memcpy(staging.text[staging.tlen..][0..n], text[0..n]);
            self.staging.tlen += n;
        }

        /// Finish the record being written.
        ///
        /// Trailing line breaks are removed.
        pub fn commit(self: *Self) void {
            if (!self.writing) return;
            self.writing = false;
            self.staging.trim();

            const staging = &self.staging;
            const header: LogHeader = .{
                .seq = self.next_seq,
                .timestamp = staging.timestamp,
                .tlen = @intCast(staging.tlen),
                .level = @backingInt(staging.level),
            };

            // Ensure there's enough space for the entire staged record.
            while (self.ring.space() < staging.len()) {
                self.discardOldest();
            }
            // Push the header and text.
            _ = self.ring.pushSlice(header.asBytes());
            _ = self.ring.pushSlice(staging.text[0..staging.tlen]);

            self.next_seq += 1;
        }

        /// Read the record at the cursor and advance the cursor.
        ///
        /// Text length is limited by the length of the given buffer,
        /// and might be truncated to fit the buffer.
        ///
        /// Returns null if there is no more record.
        pub fn read(self: *const Self, cursor: *Cursor, out: []u8) ?Entry {
            const offset: usize = @intCast(@max(cursor.pos, self.start) - self.start);

            // Read record header.
            var hdr: LogHeader = undefined;
            if (self.ring.peekSlice(offset, hdr.asBytes()) < LogHeader.size) {
                return null;
            }
            // Read as much text as fits in the output buffer.
            const n = self.ring.peekSlice(
                offset + LogHeader.size,
                out[0..@min(hdr.tlen, out.len)],
            );
            cursor.pos = self.start + offset + LogHeader.size + hdr.tlen;

            return .{
                .seq = hdr.seq,
                .timestamp = hdr.timestamp,
                .level = @fromBackingInt(@intCast(hdr.level)),
                .text = out[0..n],
            };
        }

        /// Discard all committed records.
        pub fn clear(self: *Self) void {
            self.start += self.ring.len();
            self.ring.clear();
        }

        /// Total number of bytes of the committed records including headers.
        pub fn used(self: *const Self) usize {
            return self.ring.len();
        }

        /// Discard single oldest record.
        fn discardOldest(self: *Self) void {
            var hdr: LogHeader = undefined;
            const hlen = self.ring.peekSlice(0, hdr.asBytes());
            const tlen = if (hlen < LogHeader.size) 0 else hdr.tlen;

            const size = hlen + tlen;
            self.ring.discard(size);
            self.start += size;
        }
    };
}

/// Byte layout of the serialized log header.
const LogHeader = extern struct {
    /// Sequence number of the record.
    seq: u64,
    /// Timestamp in nanoseconds since boot.
    timestamp: u64,
    /// Length of the text of the record.
    tlen: u16,
    /// Logging level.
    level: u8,

    /// Text data follows the header.
    _text: void = {},

    /// Header size in bytes.
    pub const size = @offsetOf(LogHeader, "_text");

    /// Get byte slice of the header.
    ///
    /// If the input is const, returned slice also has a const attribute.
    pub fn asBytes(self: anytype) AsByteReturnType(@TypeOf(self)) {
        return std.mem.asBytes(self)[0..size];
    }

    fn AsByteReturnType(T: type) type {
        return switch (@typeInfo(T)) {
            .pointer => |p| if (p.attrs.@"const") []const u8 else []u8,
            else => unreachable,
        };
    }

    comptime {
        std.debug.assert(size == 19);
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const rtt = @import("rtt.zig");
const RingBuffer = @import("ring.zig").RingBuffer;
