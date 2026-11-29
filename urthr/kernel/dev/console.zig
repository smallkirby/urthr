//! Console character device.
//!
//! TODO: instance should be routed by kernel command line argument.

pub const name = "console";

pub const fops = tty.fops;

// =============================================================
// Imports
// =============================================================

const tty = @import("tty.zig");
