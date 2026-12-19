/// Exception table defined in `isr.S`.
extern const exception_table: *void;

/// Whether we are currently handling an exception.
var in_handling: bool linksection(common.pcpu.section) = false;

/// Context of the interrupt being handled on this core.
var irq_ctx: ?*const Context linksection(common.pcpu.section) = null;

/// Called when an exception handler reaches the end.
var terminator: ?*const fn (u8) void = null;

/// Function pointer to the registered exception handler.
var handler: ?HandlerSignature = null;

/// Function pointer to the registered page fault handler.
var pagefault_handler: ?PageFaultHandler = null;

/// Function pointer to the registered user fault handler.
var userfault_handler: ?UserFaultHandler = null;

/// Exception handler function signature.
///
/// Returns null if the exception cannot be handled.
pub const HandlerSignature = *const fn () ?void;

/// Page fault handler function signature.
///
/// Returns true if the fault was handled.
/// In that case, the faulting instruction can be safely retried,
/// or a signal has been queued for delivery).
///
/// Returns false if the fault is unrecoverable.
pub const PageFaultHandler = *const fn (far: usize, access: common.mem.AccessType, user: bool) bool;

/// User mode fault kinds.
pub const UserFault = enum {
    /// Segmentation fault.
    segv,
    /// Illegal instruction.
    ill,
    /// Floating point exception.
    fpe,
    /// Bus error.
    bus,
    /// Trap.
    trap,
};
/// User fault handler function signature.
///
/// Called for synchronous exceptions taken from EL0, other than data aborts and SVC.
pub const UserFaultHandler = *const fn (kind: UserFault, addr: usize) void;

/// ERET hook function signature.
pub const EreturnHook = *const fn (ctx: *Context) void;
/// Hook called before returning to EL0.
var eret_hook: ?EreturnHook = null;

/// Initialize exception handling for this CPU.
pub fn initLocal() void {
    am.msr(.vbar_el1, .{ .addr = @intFromPtr(&exception_table) });

    am.isb();
}

/// Set the console used to print exception information.
pub fn setConsole(c: Console) void {
    console = c;
}

/// Set the terminator function called at the end of exception handlers.
pub fn setTerminator(f: @TypeOf(terminator)) void {
    terminator = f;
}

/// Set the exception handler function.
pub fn setHandler(h: HandlerSignature) void {
    handler = h;
}

/// Set the page fault handler function.
pub fn setPageFaultHandler(h: PageFaultHandler) void {
    pagefault_handler = h;
}

/// Set the user fault handler function.
pub fn setUserFaultHandler(h: UserFaultHandler) void {
    userfault_handler = h;
}

/// Set hook called before every return to EL0.
pub fn setEreturnHook(f: EreturnHook) void {
    eret_hook = f;
}

/// Call the ERET hook if registered.
pub fn callEreturnHook(ctx: *Context) void {
    if (eret_hook) |f| f(ctx);
}

// =============================================================
// Exception handlers
// =============================================================

/// Console instance used to print exception information.
///
/// Must be set by the kernel before any exception occurs.
var console: Console = undefined;

fn defaultHandler(ctx: *Context, comptime kind: []const u8) void {
    var w = UnsafeWriter.init(console);
    const mpidr = am.mrsi(.mpidr_el1);

    w.log("", .{});
    w.log("=== Oops! ===============================", .{});
    w.log("Core: 0x{X:0>16}", .{mpidr});
    w.log("Type: {s}", .{kind});
    w.log("", .{});

    if (percpu(&in_handling).*) {
        w.log("!!! Double fault detected !!!", .{});

        // Call the terminator if set.
        if (terminator) |term_fn| {
            term_fn(99);
        }

        // Halt the CPU.
        while (true) {
            am.wfe();
        }
    }
    percpu(&in_handling).* = true;

    // Print system registers.
    const esr = am.mrs(.esr_el1);
    const sp = asm volatile ("mov %[ret], sp"
        : [ret] "=r" (-> usize),
    );
    w.log(" ESR_EL1 : 0x{X:0>16}", .{am.mrsi(.esr_el1)});
    w.log("   Class : {X:0>2} ({s})", .{ @backingInt(esr.ec), std.enums.tagName(@TypeOf(esr.ec), esr.ec) orelse "?" });
    w.log("    ISS1 : {X:0>7}", .{esr.iss});
    w.log("    ISS2 : {X:0>7}", .{esr.iss2});
    w.log(" ELR_EL1 : 0x{X:0>16}", .{am.mrsi(.elr_el1)});
    w.log("SPSR_EL1 : 0x{X:0>16}", .{am.mrsi(.spsr_el1)});
    w.log(" FAR_EL1 : 0x{X:0>16}", .{am.mrsi(.far_el1)});
    w.log("      SP : 0x{X:0>16}", .{sp});

    w.log("", .{});

    // Print general-purpose registers.
    w.log("Register context:", .{});
    w.log("  x0: 0x{X:0>16}", .{ctx.x0});
    w.log("  x1: 0x{X:0>16}", .{ctx.x1});
    w.log("  x2: 0x{X:0>16}", .{ctx.x2});
    w.log("  x3: 0x{X:0>16}", .{ctx.x3});
    w.log("  x4: 0x{X:0>16}", .{ctx.x4});
    w.log("  x5: 0x{X:0>16}", .{ctx.x5});
    w.log("  x6: 0x{X:0>16}", .{ctx.x6});
    w.log("  x7: 0x{X:0>16}", .{ctx.x7});
    w.log("  x8: 0x{X:0>16}", .{ctx.x8});
    w.log("  x9: 0x{X:0>16}", .{ctx.x9});
    w.log(" x10: 0x{X:0>16}", .{ctx.x10});
    w.log(" x11: 0x{X:0>16}", .{ctx.x11});
    w.log(" x12: 0x{X:0>16}", .{ctx.x12});
    w.log(" x13: 0x{X:0>16}", .{ctx.x13});
    w.log(" x14: 0x{X:0>16}", .{ctx.x14});
    w.log(" x15: 0x{X:0>16}", .{ctx.x15});
    w.log(" x16: 0x{X:0>16}", .{ctx.x16});
    w.log(" x17: 0x{X:0>16}", .{ctx.x17});
    w.log(" x18: 0x{X:0>16}", .{ctx.x18});
    w.log(" x19: 0x{X:0>16}", .{ctx.x19});
    w.log(" x20: 0x{X:0>16}", .{ctx.x20});
    w.log(" x21: 0x{X:0>16}", .{ctx.x21});
    w.log(" x22: 0x{X:0>16}", .{ctx.x22});
    w.log(" x23: 0x{X:0>16}", .{ctx.x23});
    w.log(" x24: 0x{X:0>16}", .{ctx.x24});
    w.log(" x25: 0x{X:0>16}", .{ctx.x25});
    w.log(" x26: 0x{X:0>16}", .{ctx.x26});
    w.log(" x27: 0x{X:0>16}", .{ctx.x27});
    w.log(" x28: 0x{X:0>16}", .{ctx.x28});
    w.log(" x29: 0x{X:0>16}", .{ctx.x29});
    w.log(" x30: 0x{X:0>16}", .{ctx.x30});

    w.log("", .{});

    // Print the stack trace.
    w.log("Stack Trace:", .{});
    var it = StackIterator.init(ctx.x29);
    var ix: usize = 0;
    while (it.next()) |frame| : (ix += 1) {
        w.log("#{d:0>2}: 0x{X:0>16}", .{ ix, frame });
    }

    // Call the terminator if set.
    if (terminator) |term_fn| {
        term_fn(3);
    }

    // Halt the CPU.
    while (true) {
        am.wfe();
    }
}

/// Get the address of a per-CPU variable for the current core.
inline fn percpu(comptime v: anytype) @TypeOf(v) {
    return common.pcpu.ptrAt(am.mrs(.tpidr_el1), v);
}

// =============================================================
// Exceptions stubs
// =============================================================

export fn syncCurElSp0(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "Synchronous, Current EL, SP_EL0");
}

export fn irqCurElSp0(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "IRQ, Current EL, SP_EL0");
}

export fn fiqCurElSp0(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "FIQ, Current EL, SP_EL0");
}

export fn serrorCurElSp0(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "SError, Current EL, SP_EL0");
}

export fn syncCurElSpx(ctx: *Context) callconv(.c) void {
    switch (am.mrs(.esr_el1).ec) {
        .dabort_cur => return handleDataAbortKernel(ctx),
        else => return defaultHandler(ctx, "Synchronous, Current EL, SP_ELx"),
    }
}

export fn irqCurElSpx(ctx: *Context) callconv(.c) void {
    const prev = setIrqContext(ctx);
    defer _ = setIrqContext(prev);

    if (handler) |f| {
        if (f()) |_| {
            return;
        }
    }
    return defaultHandler(ctx, "IRQ, Current EL, SP_ELx");
}

export fn fiqCurElSpx(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "FIQ, Current EL, SP_ELx");
}

export fn serrorCurElSpx(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "SError, Current EL, SP_ELx");
}

export fn syncLowerElA64(ctx: *Context) callconv(.c) void {
    const esr = am.mrs(.esr_el1);
    const far = am.mrsi(.far_el1);

    switch (esr.ec) {
        // System call.
        .svc_a64 => {
            maskIrq(false);
            defer maskIrq(true);
            return svc.svc(ctx);
        },

        // Data abort.
        .dabort_lower => {
            maskIrq(false);
            defer maskIrq(true);
            return handleDataAbortUser(ctx, esr, far);
        },

        // Other faults caused by the user program.
        .iabort_lower, .unknown, .illegal_exec_state, .simd, .bti, .pc_align, .sp_align, .brk_a64 => {
            maskIrq(false);
            defer maskIrq(true);
            return handleUserFault(ctx, esr, far);
        },

        // Unhandled.
        else => return defaultHandler(ctx, "Synchronous, Lower EL, A64"),
    }
}

/// Enable or disable IRQs.
fn maskIrq(mask: bool) void {
    var daif = am.mrs(.daif);
    daif.i = mask;
    am.msr(.daif, daif);
}

/// Handle a data abort taken from EL0.
fn handleDataAbortUser(ctx: *Context, esr: regs.Esr, far: usize) void {
    const iss: regs.Esr.IssDabort = @bitCast(esr.iss);

    if (iss.dfsc == .alignment) {
        if (userfault_handler) |uf| {
            uf(.bus, far);
            callEreturnHook(ctx);
            return;
        }
    } else if (pagefault_handler) |pf| {
        if (pf(
            far,
            if (iss.wnr == .write) .write else .read,
            true,
        )) {
            callEreturnHook(ctx);
            return;
        }
    }
    return defaultHandler(ctx, "Synchronous, Lower EL, A64 (Data Abort)");
}

/// Call user-mode exception handler.
fn handleUserFault(ctx: *Context, esr: regs.Esr, far: usize) void {
    const ec = esr.ec;

    // Call page fault handler if the fault was a translation fault on instruction fetch.
    const fsc: regs.Esr.Dfsc = @fromBackingInt(@truncate(esr.iss));
    if (ec == .iabort_lower and isTranslationFault(fsc)) {
        if (pagefault_handler) |pf| {
            if (pf(far, .read, true)) {
                callEreturnHook(ctx);
                return;
            }
        }
    }

    // Call user-mode exception handler.
    if (userfault_handler) |uf| {
        switch (ec) {
            .iabort_lower => uf(.segv, far),
            .pc_align => uf(.bus, ctx.pc),
            .sp_align => uf(.bus, ctx.sp_el0),
            .brk_a64 => uf(.trap, ctx.pc),
            else => uf(.ill, ctx.pc),
        }
        callEreturnHook(ctx);
        return;
    }
    return defaultHandler(ctx, "Synchronous, Lower EL, A64");
}

/// Handle a data abort taken while running in EL1.
fn handleDataAbortKernel(ctx: *Context) void {
    const esr = am.mrs(.esr_el1);
    const iss: regs.Esr.IssDabort = @bitCast(esr.iss);
    const far = am.mrsi(.far_el1);

    // PAN violation is unrecoverable.
    const spsr: regs.Spsr = @bitCast(ctx.pstate);
    const pan_violation =
        spsr.pan and
        isPermissionFault(iss.dfsc) and
        uaccess.fixupFor(ctx.pc) == null;

    // Handle recoverable page faults.
    if (!pan_violation) {
        if (pagefault_handler) |pf| {
            const handled = inner: {
                if (!spsr.i) maskIrq(false);
                defer maskIrq(true);
                break :inner pf(
                    far,
                    if (iss.wnr == .write) .write else .read,
                    false,
                );
            };

            if (handled) return;
        }

        if (uaccess.fixupFor(ctx.pc)) |fixup| {
            ctx.pc = fixup;
            return;
        }
    }

    return defaultHandler(ctx, "Synchronous, Current EL, SP_ELx (Data Abort)");
}

/// Whether the given data abort fault status code denotes a permission fault.
fn isPermissionFault(dfsc: regs.Esr.Dfsc) bool {
    return switch (dfsc) {
        .perm_lvl0, .perm_lvl1, .perm_lvl2, .perm_lvl3 => true,
        else => false,
    };
}

/// Whether the given fault status code denotes a translation fault.
fn isTranslationFault(fsc: regs.Esr.Dfsc) bool {
    return switch (fsc) {
        .trans_lvl0, .trans_lvl1, .trans_lvl2, .trans_lvl3 => true,
        else => false,
    };
}

export fn irqLowerElA64(ctx: *Context) callconv(.c) void {
    const prev = setIrqContext(ctx);
    defer _ = setIrqContext(prev);

    if (handler) |f| {
        if (f()) |_| {
            callEreturnHook(ctx);
            return;
        }
    }
    return defaultHandler(ctx, "IRQ, Lower EL, A64");
}

export fn fiqLowerElA64(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "FIQ, Lower EL, A64");
}

export fn serrorLowerElA64(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "SError, Lower EL, A64");
}

export fn syncLowerElA32(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "Synchronous, Lower EL, A32");
}

export fn irqLowerElA32(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "IRQ, Lower EL, A32");
}

export fn fiqLowerElA32(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "FIQ, Lower EL, A32");
}

export fn serrorLowerElA32(ctx: *Context) callconv(.c) void {
    return defaultHandler(ctx, "SError, Lower EL, A32");
}

/// Get the state of the thread interrupted by an IRQ.
///
/// Available only while handling an IRQ.
pub fn getInterruptedInfo() ?InterruptedInfo {
    const ctx = getIrqContext() orelse return null;
    return .{
        .pc = ctx.pc,
        .fp = ctx.x29,
        .user = ctx.isFromUserMode(),
    };
}

inline fn getIrqContext() ?*const Context {
    return percpu(&irq_ctx).*;
}

inline fn setIrqContext(ctx: ?*const Context) ?*const Context {
    const prev = getIrqContext();
    percpu(&irq_ctx).* = ctx;
    return prev;
}

/// Register context.
pub const Context = extern struct {
    x0: u64,
    x1: u64,
    x2: u64,
    x3: u64,
    x4: u64,
    x5: u64,
    x6: u64,
    x7: u64,
    x8: u64,
    x9: u64,
    x10: u64,
    x11: u64,
    x12: u64,
    x13: u64,
    x14: u64,
    x15: u64,
    x16: u64,
    x17: u64,
    x18: u64,
    x19: u64,
    x20: u64,
    x21: u64,
    x22: u64,
    x23: u64,
    x24: u64,
    x25: u64,
    x26: u64,
    x27: u64,
    x28: u64,
    x29: u64,
    x30: u64,
    _pad: u64,
    pc: u64,
    pstate: u64,
    sp_el0: u64,
    tpidr_el0: u64,

    /// Check if the exception was taken from user mode.
    pub fn isFromUserMode(self: Context) bool {
        const spsr: regs.Spsr = @bitCast(self.pstate);
        return spsr.m_elsp == .el0;
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const Console = common.Console;
const UnsafeWriter = common.UnsafeWriter;
const InterruptedInfo = @import("arch").InterruptedInfo;
const am = @import("asm.zig");
const regs = @import("register.zig");
const StackIterator = @import("StackIterator.zig");
const svc = @import("svc.zig");
const uaccess = @import("uaccess.zig");
