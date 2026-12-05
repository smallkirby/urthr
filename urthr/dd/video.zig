pub const edid = @import("video/edid.zig");
pub const hdmi = @import("video/hdmi.zig");
pub const Mode = @import("video/Mode.zig");
pub const VirtioGpu = @import("video/VirtioGpu.zig");

// =============================================================
// Tests
// =============================================================

test {
    _ = edid;
}
