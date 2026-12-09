//! PTY multiplexer /dev/ptmx.

pub const name = "ptmx";

pub const fops = pty.master_fops;

// =============================================================
// Imports
// =============================================================

const pty = @import("pty.zig");
