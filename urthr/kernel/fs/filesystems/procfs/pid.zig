//! /proc/<pid>/

/// Tree under each PID directory.
pub const node: Node = .unnamed(&.{
    @import("pid/cmdline.zig").node,
    @import("pid/cwd.zig").node,
    @import("pid/exe.zig").node,
    @import("pid/fd.zig").node,
    @import("pid/mounts.zig").node,
    @import("pid/stat.zig").node,
});

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
