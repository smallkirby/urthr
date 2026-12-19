//! IDT construction and interrupt dispatch.

/// Number of gates in the IDT.
const num_gates = 256;
/// Alignment of the IDT.
const idt_align = 4 * units.kib;
/// Number of vectors reserved by the CPU for exceptions.
const num_reserved_exceptions = 32;

/// Interrupt handler function signature.
///
/// Returns null if the interrupt cannot be handled.
pub const Handler = *const fn (vector: u64) ?void;
/// ERET hook function signature.
pub const EreturnHook = *const fn (ctx: *Context) void;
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
/// Called for exceptions taken from Ring-3, other than #PF.
pub const UserFaultHandler = *const fn (kind: UserFault, addr: usize) void;

/// Interrupt Descriptor Table.
var idt: Idt align(idt_align) = undefined;
/// Function pointer to the registered interrupt handler.
var handler: ?Handler = null;
/// Called when an exception handler reaches the end.
var terminator: ?*const fn (u8) void = null;
/// Hook called before returning to Ring-3.
var eret_hook: ?EreturnHook = null;
/// Function pointer to the registered page fault handler.
var pagefault_handler: ?PageFaultHandler = null;
/// Function pointer to the registered user fault handler.
var userfault_handler: ?UserFaultHandler = null;

/// Whether we are currently handling an exception.
var in_handling: bool linksection(common.pcpu.section) = false;
/// Context of the interrupt or exception being handled on this core.
var irq_ctx: ?*const Context linksection(common.pcpu.section) = null;
/// Whether the shared IDT has been initialized.
var initialized: std.atomic.Value(bool) = .init(false);

/// Initialize the IDT for this CPU.
pub fn initLocal() void {
    if (!initialized.swap(true, .acq_rel)) {
        idt.init();

        // Use the dedicated interrupt stack for the double fault handler
        // so that a stack overflow does not turn into a triple fault.
        idt.setIst(@backingInt(Exception.df), 1);
    }

    idt.load();
}

/// Set the console used to print exception information.
pub fn setConsole(c: Console) void {
    console = c;
}

/// Set the terminator function called at the end of exception handlers.
pub fn setTerminator(f: @TypeOf(terminator)) void {
    terminator = f;
}

/// Set the interrupt handler function.
pub fn setHandler(h: Handler) void {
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

/// Set the hook called before returning to Ring-3.
pub fn setEreturnHook(f: EreturnHook) void {
    eret_hook = f;
}

/// Call the registered ERET hook, if any.
pub fn callEreturnHook(ctx: *Context) void {
    if (eret_hook) |f| f(ctx);
}

/// Dispatch an interrupt to the registered handler.
///
/// Called from the ISR common stub.
pub fn dispatch(ctx: *Context) void {
    const rflags: regs.Rflags = @bitCast(ctx.rflags);
    const prev = setIrqContext(ctx);
    defer _ = setIrqContext(prev);

    // Handle page fault exceptions specially.
    if (ctx.vector == @backingInt(Exception.pf)) blk: {
        const ec: PfErrorCode = @bitCast(@as(u32, @truncate(ctx.ec)));
        const far = am.readCr2();

        // SMAP violation is unrecoverable.
        const ac_set = @as(regs.Rflags, @bitCast(ctx.rflags)).ac;
        const smap_violation = ec.present and !ec.user and !ac_set and
            uaccess.fixupFor(ctx.rip) == null;
        if (smap_violation) break :blk;

        // Handle recoverable page faults, with interrupts mask restored.
        if (pagefault_handler) |pf| {
            const handled = inner: {
                if (rflags.ie) am.sti();
                defer am.cli();
                break :inner pf(
                    far,
                    if (ec.write) .write else .read,
                    ec.user,
                );
            };

            if (handled) {
                callEreturnHook(ctx);
                return;
            }
        }

        if (uaccess.fixupFor(ctx.rip)) |fixup| {
            ctx.rip = fixup;
            return;
        }
    }

    // Call user-mode exception handler.
    if (ctx.isFromUserMode()) {
        const exception: Exception = @fromBackingInt(@intCast(ctx.vector));
        if (exception.asUserFault()) |kind| {
            if (userfault_handler) |uf| {
                uf(kind, switch (exception) {
                    .de, .db, .bp, .ud, .nm, .mf, .xm => ctx.rip,
                    else => 0,
                });
                callEreturnHook(ctx);
                return;
            }
        }
    }

    // Dispatch to the registered handler.
    if (ctx.vector >= num_reserved_exceptions) {
        if (handler) |f| {
            if (f(ctx.vector)) |_| {
                callEreturnHook(ctx);
                return;
            }
        }
    }

    defaultHandler(ctx);
}

/// Page fault error code layout.
const PfErrorCode = packed struct(u32) {
    /// If false, the fault was caused by a non-present page.
    present: bool,
    /// The access causing the fault was a write.
    write: bool,
    /// A used-mode access caused the fault.
    user: bool,
    /// The fault was caused by a reserved bit set in a page directory.
    rsvd: bool,
    /// The fault was caused by an instruction fetch.
    inst: bool,
    /// Reserved.
    _u5: u27,
};

/// Get the state of the thread interrupted by an IRQ.
///
/// Available only while handling an IRQ.
pub fn getInterruptedInfo() ?InterruptedInfo {
    const ctx = getIrqContext() orelse return null;
    return .{
        .pc = ctx.rip,
        .fp = ctx.rbp,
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

// =============================================================
// Default handler
// =============================================================

/// Console instance used to print exception information.
///
/// Must be set by the kernel before any exception occurs.
var console: Console = undefined;

fn defaultHandler(ctx: *Context) void {
    var w = UnsafeWriter.init(console);
    const exception: Exception = @fromBackingInt(@intCast(ctx.vector));

    w.log("", .{});
    w.log("=== Oops! ===============================", .{});
    w.log("Vector: {d} ({s})", .{ ctx.vector, exception.name() });
    w.log("", .{});

    if (percpu(&in_handling).*) {
        w.log("!!! Double fault detected !!!", .{});

        if (terminator) |term_fn| {
            term_fn(99);
        }

        while (true) {
            am.hlt();
        }
    }
    percpu(&in_handling).* = true;

    // Print exception context.
    w.log("Error Code: 0x{X:0>16}", .{ctx.ec});
    w.log("       RIP: 0x{X:0>16}", .{ctx.rip});
    w.log("        CS: 0x{X:0>16}", .{ctx.cs});
    w.log("    RFLAGS: 0x{X:0>16}", .{ctx.rflags});
    if (ctx.isFromUserMode()) {
        w.log("       RSP: 0x{X:0>16}", .{ctx.rsp});
        w.log("        SS: 0x{X:0>16}", .{ctx.ss});
    }

    w.log("", .{});

    // Print general-purpose registers.
    w.log("Register context:", .{});
    w.log(" RAX: 0x{X:0>16}", .{ctx.rax});
    w.log(" RBX: 0x{X:0>16}", .{ctx.rbx});
    w.log(" RCX: 0x{X:0>16}", .{ctx.rcx});
    w.log(" RDX: 0x{X:0>16}", .{ctx.rdx});
    w.log(" RSI: 0x{X:0>16}", .{ctx.rsi});
    w.log(" RDI: 0x{X:0>16}", .{ctx.rdi});
    w.log(" RBP: 0x{X:0>16}", .{ctx.rbp});
    w.log(" R8 : 0x{X:0>16}", .{ctx.r8});
    w.log(" R9 : 0x{X:0>16}", .{ctx.r9});
    w.log(" R10: 0x{X:0>16}", .{ctx.r10});
    w.log(" R11: 0x{X:0>16}", .{ctx.r11});
    w.log(" R12: 0x{X:0>16}", .{ctx.r12});
    w.log(" R13: 0x{X:0>16}", .{ctx.r13});
    w.log(" R14: 0x{X:0>16}", .{ctx.r14});
    w.log(" R15: 0x{X:0>16}", .{ctx.r15});

    w.log("", .{});

    // Print the stack trace.
    w.log("Stack Trace:", .{});
    var it = StackIterator.init(ctx.rbp);
    var ix: usize = 0;
    while (it.next()) |frame| : (ix += 1) {
        w.log("#{d:0>2}: 0x{X:0>16}", .{ ix, frame });
    }

    // Call the terminator if set.
    if (terminator) |term_fn| {
        term_fn(@truncate(ctx.vector));
    }

    // Halt the CPU.
    while (true) {
        am.hlt();
    }
}

/// Get the address of a per-CPU variable for the current core.
inline fn percpu(comptime v: anytype) @TypeOf(v) {
    return common.pcpu.ptrAt(arch.getPerCpuBase(), v);
}

// =============================================================
// IDT
// =============================================================

/// Protected-Mode Exceptions.
const Exception = enum(usize) {
    de = 0,
    db = 1,
    nmi = 2,
    bp = 3,
    of = 4,
    br = 5,
    ud = 6,
    nm = 7,
    df = 8,
    co = 9,
    ts = 10,
    np = 11,
    ss = 12,
    gp = 13,
    pf = 14,
    mf = 16,
    ac = 17,
    mc = 18,
    xm = 19,
    ve = 20,
    cp = 21,

    _,

    /// Get the name of an exception.
    fn name(self: Exception) []const u8 {
        return switch (self) {
            .de => "#DE: Divide by zero",
            .db => "#DB: Debug",
            .nmi => "NMI: Non-maskable interrupt",
            .bp => "#BP: Breakpoint",
            .of => "#OF: Overflow",
            .br => "#BR: Bound range exceeded",
            .ud => "#UD: Invalid opcode",
            .nm => "#NM: Device not available",
            .df => "#DF: Double fault",
            .co => "Coprocessor segment overrun",
            .ts => "#TS: Invalid TSS",
            .np => "#NP: Segment not present",
            .ss => "#SS: Stack-segment fault",
            .gp => "#GP: General protection fault",
            .pf => "#PF: Page fault",
            .mf => "#MF: Floating-point exception",
            .ac => "#AC: Alignment check",
            .mc => "#MC: Machine check",
            .xm => "#XM: SIMD exception",
            .ve => "#VE: Virtualization exception",
            .cp => "#CP: Control protection exception",
            _ => "External interrupt",
        };
    }

    /// Get the corresponding user fault kind.
    ///
    /// Returns null if the exception does not have a corresponding user fault.
    fn asUserFault(self: Exception) ?UserFault {
        return switch (self) {
            .de, .mf, .xm => .fpe,
            .db, .bp => .trap,
            .ud, .nm => .ill,
            .of, .br, .ts, .gp, .cp => .segv,
            .np, .ss, .ac => .bus,
            else => null,
        };
    }
};

/// Interrupt Descriptor Table.
const Idt = extern struct {
    _data: [num_gates]GateDesc,

    /// Set all entries to their ISR stub.
    fn init(self: *Idt) void {
        inline for (0..num_gates) |i| {
            self._data[i] = GateDesc.new(
                @intFromPtr(&isr.generateIsr(i)),
                .kernel_cs,
                .interrupt_gate,
                // Allow INT3 from Ring-3.
                if (i == @backingInt(Exception.bp)) 3 else 0,
            );
        }
    }

    /// Set the interrupt stack table index for the given vector.
    fn setIst(self: *Idt, vector: usize, ist_index: u3) void {
        self._data[vector].ist = ist_index;
    }

    /// Load this IDT into the IDTR.
    fn load(self: *Idt) void {
        const idtr = Idtr{
            .limit = @sizeOf(@TypeOf(self._data)) - 1,
            .base = &self._data,
        };
        am.lidt(@intFromPtr(&idtr));
    }

    comptime {
        if (@sizeOf(Idt) != 4096) {
            @compileError("IDT size must be 4096 bytes");
        }
    }
};

/// 64-bit mode interrupt/trap gate descriptor.
const GateDesc = packed struct(u128) {
    /// Lower 16 bits of the ISR offset.
    offset_low: u16,
    /// Segment selector, must point to a valid code segment in the GDT.
    seg_selector: u16,
    /// Interrupt Stack Table index. If 0, the processor does not switch stacks.
    ist: u3 = 0,
    /// Reserved.
    _35: u5 = 0,
    /// Gate type.
    gate_type: Type,
    /// Reserved.
    _44: u1 = 0,
    /// Descriptor Privilege Level required to call the ISR via the INT instruction.
    ///
    /// Hardware interrupts ignore this field.
    dpl: u2,
    /// Present flag. Must be 1.
    present: bool = true,
    /// Middle 16 bits of the ISR offset.
    offset_middle: u16,
    /// Higher 32 bits of the ISR offset.
    offset_high: u32,
    /// Reserved.
    _96: u32 = 0,

    /// Gate type.
    const Type = enum(u4) {
        /// Interrupt gate. Clears the IF flag when called.
        interrupt_gate = 0b1110,
        /// Trap gate. Does not clear the IF flag when called.
        trap_gate = 0b1111,
        _,
    };

    fn new(offset: u64, index: gdt.SegIndex, gate_type: Type, dpl: u2) GateDesc {
        return .{
            .offset_low = @truncate(offset),
            .seg_selector = @bitCast(gdt.SegSel{ .rpl = 0, .index = index }),
            .gate_type = gate_type,
            .dpl = dpl,
            .offset_middle = @truncate(offset >> 16),
            .offset_high = @truncate(offset >> 32),
        };
    }
};

/// IDT Register.
const Idtr = extern struct {
    /// The size of the IDT in bytes minus 1.
    limit: u16,
    /// The physical base address of the IDT.
    base: *[num_gates]GateDesc align(1),
};

// =============================================================
// Register context
// =============================================================

/// Register context saved by the ISR common stub on interrupt entry.
///
/// Layout must match the push order in `isr.zig`.
pub const Context = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    rbp: u64,
    rbx: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rax: u64,
    rcx: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,

    /// Interrupt vector, pushed by the ISR stub.
    vector: u64,
    /// Error code, pushed by the CPU or the ISR stub.
    ec: u64,

    // =============================================================
    // Pushed by the CPU on interrupt entry.

    rip: u64,
    cs: u64,
    rflags: u64,

    // =============================================================
    /// Valid only when the interrupt was taken from user mode.
    ///
    rsp: u64,
    ss: u64,

    /// Check if the interrupt was taken from user mode.
    pub fn isFromUserMode(self: Context) bool {
        return (self.cs & 0b11) == 0b11;
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const common = @import("common");
const units = common.units;
const Console = common.Console;
const UnsafeWriter = common.UnsafeWriter;
const InterruptedInfo = @import("arch").InterruptedInfo;
const am = @import("asm.zig");
const arch = @import("arch.zig");
const gdt = @import("gdt.zig");
const isr = @import("isr.zig");
const regs = @import("register.zig");
const uaccess = @import("uaccess.zig");
const StackIterator = @import("StackIterator.zig");
