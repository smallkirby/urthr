comptime {
    _ = @import("system/getrandom.zig");
    _ = @import("system/sethostname.zig");
    _ = @import("system/syslog.zig");
    _ = @import("system/uname.zig");
}
