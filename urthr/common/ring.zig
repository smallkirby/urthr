/// Ring buffer.
///
/// When the size of initial buffer is specified,
/// a fixed-size buffer is statically allocated.
/// Initial buffer contents are undefined in that case.
///
/// When the size of initial buffer is not specified,
/// user must provide an underlying buffer by calling `init()`.
/// Caller is responsible for freeing the underlying buffer if necessary.
///
/// Ring operations are not protected by any synchronization mechanism.
/// Caller is responsible for ensuring proper synchronization.
pub fn RingBuffer(comptime T: type, comptime static: ?usize) type {
    return struct {
        const Self = @This();

        pub const Error = error{
            /// The ring buffer is full.
            Full,
        };

        /// Underlying buffer.
        data: if (static) |n| [n]T else []T = undefined,
        /// Head pointer.
        _head: usize = 0,
        /// Tail pointer.
        _tail: usize = 0,

        /// Initializes the ring buffer using the given underlying buffer.
        pub fn init(buffer: []T) Self {
            comptime std.debug.assert(static == null);
            return .{ .data = buffer };
        }

        /// Gets the capacity of the ring buffer.
        pub inline fn capacity(self: *const Self) usize {
            return if (static) |n| n else self.data.len;
        }

        /// Returns the total number of elements ever removed from the buffer.
        pub fn headPos(self: *const Self) usize {
            return self._head;
        }

        /// Returns the total number of elements ever added to the buffer.
        pub fn tailPos(self: *const Self) usize {
            return self._tail;
        }

        /// Returns the number of elements in the buffer.
        pub fn len(self: *const Self) usize {
            return self._tail - self._head;
        }

        /// Returns the size of available space in the buffer.
        pub fn space(self: *const Self) usize {
            return self.capacity() - self.len();
        }

        /// Check if the ring buffer is full.
        pub fn isFull(self: *const Self) bool {
            return self.len() >= self.capacity();
        }

        /// Check if the ring buffer is empty.
        pub fn isEmpty(self: *const Self) bool {
            return self.len() == 0;
        }

        /// Pushes a value into the ring buffer.
        pub fn push(self: *Self, value: T) Error!void {
            if (self.isFull()) {
                return Error.Full;
            }
            self.data[self._tail % self.capacity()] = value;
            self._tail += 1;
        }

        /// Pushes a value into the ring buffer.
        ///
        /// Caller must ensure that there is enough space,
        /// otherwise the behavior is undefined.
        pub fn pushEnsured(self: *Self, value: T) void {
            self.push(value) catch unreachable;
        }

        /// Pushes a value into the ring buffer.
        ///
        /// When the ring buffer is full, the oldest element is discarded.
        pub fn pushForce(self: *Self, value: T) void {
            if (self.isFull()) {
                self._head += 1;
            }
            self.data[self._tail % self.capacity()] = value;
            self._tail += 1;
        }

        /// Pushes a slice of values into the ring buffer as much as possible.
        ///
        /// Returns the number of elements successfully pushed.
        pub fn pushSlice(self: *Self, data: []const T) usize {
            const n = @min(data.len, self.space());
            const start = self._tail % self.capacity();
            const size_first = @min(n, self.capacity() - start);
            const size_second = n - size_first;

            @memcpy(self.data[start..][0..size_first], data[0..size_first]);
            @memcpy(self.data[0..self.capacity()][0..size_second], data[size_first..n]);
            self._tail += n;
            return n;
        }

        /// Pops a value from the ring buffer.
        pub fn pop(self: *Self) ?T {
            if (self.isEmpty()) {
                return null;
            }
            defer self._head += 1;
            return self.data[self._head % self.capacity()];
        }

        /// Pops a slice of values from the ring buffer to the given buffer as much as possible.
        ///
        /// Returns the number of elements successfully popped.
        pub fn popSlice(self: *Self, out: []T) usize {
            const n = @min(out.len, self.len());
            const start = self._head % self.capacity();
            const size_first = @min(n, self.capacity() - start);
            const size_second = n - size_first;

            @memcpy(out[0..size_first], self.data[start..self.capacity()][0..size_first]);
            @memcpy(out[size_first..n], self.data[0..self.capacity()][0..size_second]);
            self._head += n;
            return n;
        }

        /// Copies values to the given buffer as much as possible without removing them.
        ///
        /// The first `offset` elements from the front are skipped.
        /// Returns the number of elements successfully copied.
        pub fn peekSlice(self: *const Self, offset: usize, out: []T) usize {
            if (offset >= self.len()) {
                return 0;
            }

            const n = @min(out.len, self.len() - offset);
            const start = (self._head + offset) % self.capacity();
            const size_first = @min(n, self.capacity() - start);
            const size_second = n - size_first;

            @memcpy(out[0..size_first], self.data[start..self.capacity()][0..size_first]);
            @memcpy(out[size_first..n], self.data[0..self.capacity()][0..size_second]);
            return n;
        }

        /// Discards up to `n` elements from the front of the ring buffer.
        pub fn discard(self: *Self, n: usize) void {
            self._head += @min(n, self.len());
        }

        /// Returns the front element of the ring buffer without removing it.
        pub fn front(self: *const Self) ?T {
            if (self.isEmpty()) {
                return null;
            }
            return self.data[self._head % self.capacity()];
        }

        /// Returns a pointer to the front element of the ring buffer without removing it.
        pub fn frontptr(self: *const Self) ?*const T {
            if (self.isEmpty()) {
                return null;
            }
            return &self.data[self._head % self.capacity()];
        }

        /// Discards the front element of the ring buffer.
        ///
        /// Does nothing if the ring buffer is empty.
        pub fn discardFront(self: *Self) void {
            if (!self.isEmpty()) {
                self._head += 1;
            }
        }

        /// Discards all elements in the ring buffer.
        pub fn clear(self: *Self) void {
            self._head = 0;
            self._tail = 0;
        }
    };
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
