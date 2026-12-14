pub const Error = error{
    /// An interrupt handler is already registered for the given vector.
    AlreadyRegistered,
    /// The given interrupt vector is invalid.
    InvalidVector,
    /// Out of memory.
    OutOfMemory,
};

/// Interrupt handler function signature.
pub const Handler = *const fn (id: Vector, ctx: ?*anyopaque) void;
/// Interrupt handler information.
pub const HandlerInfo = struct {
    /// Handler function.
    function: Handler,
    /// Context pointer passed to the handler.
    ctx: ?*anyopaque,
};

/// Interrupt vector number.
pub const Vector = u64;

/// Number of fixed vectors that have a statistic counter.
pub const num_fixed_vectors = num_interrupts;
/// Number of supported fixed-size exceptions.
const num_interrupts = 512;
/// The first interrupt vector for large interrupts.
const large_interrupts_start = 8192;

/// Interrupt handlers for fixed-size exceptions.
var handlers: [num_interrupts]?HandlerInfo = @splat(null);
/// Interrupt handlers for large exceptions.
var large_handlers: LargeIrq.Tree = .{};

/// Number of handled interrupts per fixed vector on this core.
var fixed_counts: [num_interrupts]u64 linksection(pcpu.section) = @splat(0);
/// Number of handled interrupts of large vectors on this core.
var large_count: u64 linksection(pcpu.section) = 0;

/// Initialize IRQ handling common to all CPUs.
///
/// IRQs are not enabled yet.
pub fn initGlobal() void {
    // Set console for exception handlers.
    arch.exception.setConsole(urd.console.getUnsafeConsole());

    // Set terminator function.
    arch.exception.setTerminator(urd.eol);

    // Initialize board-specific IRQ handling.
    board.irq.initGlobal(call);
}

/// Initialize local IRQ handling for the current core.
///
/// IRQs are still masked at this point.
pub fn initLocal() urd.mem.Error!void {
    try board.irq.initLocal();
}

/// Call the registered interrupt handler for the given vector.
///
/// Returns null if no handler is registered.
fn call(vector: Vector) ?void {
    switch (getExceptionType(vector)) {
        .fixed => if (handlers[vector]) |handler| {
            pcpu.ptr(&fixed_counts)[vector] += 1;
            handler.function(@intCast(vector), handler.ctx);
        } else {
            log.warn("No handler registered for interrupt vector: {}", .{vector});
            return null;
        },

        .large => if (large_handlers.find(vector)) |irq| {
            pcpu.ptr(&large_count).* += 1;
            const handler = irq.container().handler;
            handler.function(@intCast(vector), handler.ctx);
        } else {
            log.warn("No handler registered for large interrupt vector: {}", .{vector});
            return null;
        },

        .invalid => {
            log.warn("Received invalid interrupt vector: {}", .{vector});
            return null;
        },
    }
}

/// Set an interrupt handler for the given vector.
///
/// Fails if a handler is already registered for the vector.
pub fn setHandler(vector: Vector, handler: HandlerInfo) Error!void {
    switch (getExceptionType(vector)) {
        .fixed => {
            if (handlers[vector] != null) {
                return Error.AlreadyRegistered;
            }
            handlers[vector] = handler;
        },

        .large => {
            if (large_handlers.contains(vector)) {
                return Error.AlreadyRegistered;
            }
            const irq = try urd.mem.bin.create(LargeIrq);
            irq.* = .{ .vector = vector, .handler = handler };
            large_handlers.insert(irq);
        },

        .invalid => return Error.InvalidVector,
    }
}

/// Get the number of handled interrupts of the fixed vector across all cores.
pub fn countOf(vector: usize) u64 {
    var total: u64 = 0;
    for (0..board.num_cpus) |cpu| {
        total += pcpu.ptrFor(&fixed_counts, cpu)[vector];
    }
    return total;
}

/// Get the number of handled interrupts of large vectors across all cores.
pub fn countLarge() u64 {
    var total: u64 = 0;
    for (0..board.num_cpus) |cpu| {
        total += pcpu.getFor(&large_count, cpu);
    }
    return total;
}

// =============================================================
// Internals
// =============================================================

const ExceptionType = enum {
    /// Fixed-size exceptions.
    fixed,
    /// Large exceptions.
    large,
    /// Invalid vector.
    invalid,
};

/// Get the type of exception for the given vector.
fn getExceptionType(vector: Vector) ExceptionType {
    if (vector < num_interrupts) {
        return .fixed;
    } else if (large_interrupts_start <= vector) {
        return .large;
    } else {
        return .invalid;
    }
}

/// Exception that is assigned a large exception vector.
const LargeIrq = struct {
    /// Exception vector.
    vector: Vector,
    /// Interrupt handler information.
    handler: HandlerInfo,
    /// Tree node.
    _rbnode: Tree.Node = .init,

    const Tree = RbTree(LargeIrq, "_rbnode", cmp, cmpByKey);

    fn cmp(a: *const LargeIrq, b: *const LargeIrq) std.math.Order {
        if (a.vector < b.vector) return .lt;
        if (a.vector > b.vector) return .gt;
        return .eq;
    }

    fn cmpByKey(key: Vector, a: *const LargeIrq) std.math.Order {
        if (key < a.vector) return .lt;
        if (key > a.vector) return .gt;
        return .eq;
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.exception);
const RbTree = @import("common").RbTree;
const board = @import("board").impl;
const arch = @import("arch").impl;
const urd = @import("urthr");
const pcpu = urd.pcpu;
