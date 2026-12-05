//! Physical memory map of QEMU RISC-V virt machine.
//!
//! This file is referenced by mkconst tool.

/// Available DRAM regions.
///
/// The MROM (Open SBI) occupies the first 2 MiB of DRAM.
pub const drams = [_]Range{
    .{
        .start = 0x8020_0000,
        .end = 0x1_0000_0000,
    },
};

/// Open SBI firmware region.
pub const mrom = Range{
    .start = 0x8000_0000,
    .end = 0x8020_0000,
};

/// Timer frequency in Hz.
///
/// TODO: should be read from DTB.
pub const timer_freq: u32 = 10_000_000;

// =============================================================
// Kernel
// =============================================================

/// Physical load address of the kernel image.
///
/// The MROM (Open SBI) occupies the first 2 MiB of DRAM.
pub const kernel = 0x8020_0000;

/// Physical address of the work area used by the early allocator.
pub const boot_work = 0x8400_0000;

comptime {
    if (kernel >= boot_work) {
        @compileError("Condition not met: kernel < boot_work");
    }
    if (boot_work >= drams[0].end) {
        @compileError("Condition not met: boot_work < drams[0].end");
    }
}

// =============================================================
// Peripherals
// =============================================================

/// SiFive test device.
pub const sifive_test = Range{
    .start = 0x0010_0000,
    .end = 0x0010_1000,
};

/// Goldfish RTC.
pub const goldfish_rtc = Range{
    .start = 0x0010_1000,
    .end = 0x0010_2000,
};

/// Platform-Level Interrupt Controller.
pub const plic = Range{
    .start = 0x0C00_0000,
    .end = 0x0C40_0000,
};

/// NS16550 UART.
pub const uart = Range{
    .start = 0x1000_0000,
    .end = 0x1000_1000,
};

/// Virtio MMIO devices.
///
/// QEMU virt machine has 8 virtio-mmio devices.
pub const virtio = Range{
    .start = 0x1000_1000,
    .end = 0x1000_9000,
};
/// Interval of the virtio MMIO devices.
pub const virtio_stride: usize = 0x1000;
/// PLIC interrupt source of the first virtio MMIO device.
pub const virtio_first_source: usize = 1;

/// fw_cfg device.
pub const fw_cfg = Range{
    .start = 0x1010_0000,
    .end = 0x1010_1000,
};

// =============================================================
// Imports
// =============================================================

const Range = @import("common").Range;
