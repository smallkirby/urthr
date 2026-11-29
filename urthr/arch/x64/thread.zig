/// Context saved during a thread switch.
const SwitchContext = extern struct {
    fsbase: usize,
    r15: usize,
    r14: usize,
    r13: usize,
    r12: usize,
    rbx: usize,
    rbp: usize,
    link: usize,
};

/// Context saved during an interrupt or exception.
const IsrContext = isr.Context;

/// Initialize the thread stack.
pub fn initStack(stack: []u8, entry: anytype, arg: anytype) []u8 {
    const bottom: usize = @intFromPtr(stack.ptr) + stack.len;
    var addr: usize = bottom;

    addr -= @sizeOf(IsrContext);
    const ic: *align(16) IsrContext = @ptrFromInt(addr);
    addr -= @sizeOf(SwitchContext);
    const sc: *SwitchContext = @ptrFromInt(addr);

    // Construct orphan frame.
    const cs = gdt.SegSel{
        .rpl = 0,
        .index = .kernel_cs,
    };
    const ss = gdt.SegSel{
        .rpl = 0,
        .index = .kernel_ds,
    };
    const rflags = std.mem.zeroInit(regs.Rflags, .{
        .ie = true,
    });
    ic.* = std.mem.zeroInit(IsrContext, .{
        .rdi = @intFromPtr(arg),
        .rip = @intFromPtr(entry),
        .cs = @as(u16, @bitCast(cs)),
        .rflags = @as(u64, @bitCast(rflags)),
        .rsp = bottom - 8,
        .ss = @as(u16, @bitCast(ss)),
    });

    // Construct initial switch context.
    sc.* = std.mem.zeroInit(SwitchContext, .{
        .link = @intFromPtr(&trampoline),
    });

    return stack[0 .. addr - @intFromPtr(stack.ptr)];
}

/// Initialize the thread stack for a cloned child process.
pub fn initStackFork(stack: []u8, parent_ctx: *const IsrContext, user_sp: usize, tls: ?usize) []u8 {
    var addr: usize = @intFromPtr(stack.ptr) + stack.len;

    addr -= @sizeOf(IsrContext);
    const ic: *align(16) IsrContext = @ptrFromInt(addr);
    addr -= @sizeOf(SwitchContext);
    const sc: *SwitchContext = @ptrFromInt(addr);

    // Copy parent's ISR context.
    ic.* = parent_ctx.*;
    ic.rax = 0; // return value for the child.
    ic.rsp = user_sp;

    // Construct initial switch context for the child.
    sc.* = std.mem.zeroInit(SwitchContext, .{
        .link = @intFromPtr(&trampoline),
        .fsbase = tls orelse am.rdmsr(.fs_base).addr,
    });

    return stack[0 .. addr - @intFromPtr(stack.ptr)];
}

/// Initialize FPU state.
///
/// Returns the pointer to the initialized FPU state.
pub fn initFpu(allocator: Allocator) Allocator.Error!*anyopaque {
    return fpu.initState(allocator);
}

/// Release the FPU state.
pub fn deinitFpu(state: *anyopaque, allocator: Allocator) void {
    fpu.deinitState(state, allocator);
}

/// Save the FPU state of the current thread into the given XSAVE region.
pub fn saveFpu(state: *anyopaque) void {
    fpu.saveState(state);
}

/// Restore the FPU state of the current thread using the given XSAVE region.
pub fn restoreFpu(state: *anyopaque) void {
    fpu.restoreState(state);
}

/// Check if the given XSAVE region is valid.
pub fn isValidFpuState(state: []const u8) bool {
    return fpu.isValidState(state);
}

/// Get the size in bytes of the FPU state.
pub fn getFpuStateSize() usize {
    return fpu.getXsaveRegionSize();
}

/// Get the bitmap of the state components in the saved FPU state.
pub fn fpuXfeatures() u64 {
    return fpu.getXfeatures();
}

/// Get the user stack pointer recorded in the given ISR context.
///
/// Valid only when called from a syscall handler.
pub fn userStackPointerOf(ctx: *const IsrContext) usize {
    return ctx.rsp;
}

/// Get the ISR context saved on the given kernel stack.
///
/// Valid only when called from a syscall handler.
pub fn isrContextOf(kstack: []u8) *IsrContext {
    return @ptrFromInt(@intFromPtr(kstack.ptr) + kstack.len - @sizeOf(IsrContext));
}

/// Switch context from the calling thread to the new thread.
///
/// Must be called while IRQ disabled.
///
/// Returns the pointer to the previous thread's context.
pub fn switchContext(oldsp: *usize, newsp: *const usize, new_ksp: usize, th: *anyopaque, oldfpu: ?*anyopaque) *anyopaque {
    if (new_ksp != 0) gdt.setKernelStack(new_ksp);
    if (oldfpu) |f| fpu.saveState(f);
    return switchContextAsm(oldsp, newsp, th);
}
extern fn switchContextAsm(oldsp: *usize, newsp: *const usize, th: *anyopaque) callconv(.c) *anyopaque;

/// Set the thread pointer for TLS.
pub fn setThreadPointer(tp: usize) void {
    am.wrmsr(.fs_base, .{ .addr = tp });
}

/// Drop from Ring-0 to Ring-3 and start executing at the given user PC with the given user SP.
///
/// Does not return.
pub fn enterUserland(pc: usize, sp: usize, kstack: usize) noreturn {
    _ = arch.intr.maskAll();
    gdt.setKernelStack(kstack);
    enterUserlandAsm(pc, sp, kstack);
}
extern fn enterUserlandAsm(pc: usize, sp: usize, kstack: usize) callconv(.c) noreturn;

/// Thread entry trampoline function.
fn trampoline() callconv(.naked) noreturn {
    asm volatile (
        \\
        // RAX: context of switched-out thread
        \\movq %rax, %rdi
        \\call onSwitchedIn
        // Exit pseudo-exception handler using the orphan frame.
        \\jmp isrReturn
        // Unreachable.
        \\ud2
    );
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const am = @import("asm.zig");
const arch = @import("arch.zig");
const fpu = @import("fpu.zig");
const gdt = @import("gdt.zig");
const isr = @import("isr.zig");
const regs = @import("register.zig");
