//! Device drivers.
//!
//! Drivers don't know about the board layout and cannot rely on any board-specific information.

pub const fake_rng = @import("dd/fake_rng.zig");
pub const fwcfg = @import("dd/fwcfg.zig");
pub const i2c = @import("dd/i2c.zig");
pub const iommu = @import("dd/iommu.zig");
pub const net = @import("dd/net.zig");
pub const pci = @import("dd/pci.zig");
pub const rtc = @import("dd/rtc.zig");
pub const sdhc = @import("dd/sdhc.zig");
pub const uart = @import("dd/uart.zig");
pub const usb = @import("dd/usb.zig");
pub const video = @import("dd/video.zig");
pub const virtio = @import("dd/virtio.zig");
pub const VirtioBlk = @import("dd/VirtioBlk.zig");
pub const VirtioGpu = @import("dd/VirtioGpu.zig");
pub const VirtioRng = @import("dd/VirtioRng.zig");

// =============================================================
// Tests
// =============================================================

test {
    _ = usb;
    _ = video;
}
