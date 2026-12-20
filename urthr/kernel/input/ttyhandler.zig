//! Key event handler for the terminal.
//!
//! Translates key events into characters and feeds them to the line discipline.

pub const handler = Handler{
    .onKey = onKey,
};

fn onKey(dev: *Device, key: Key, state: Device.KeyState) void {
    if (state == .release) return;

    const mods = keymap.Modifiers{
        .shift = dev.isPressed(.leftshift) or dev.isPressed(.rightshift),
        .ctrl = dev.isPressed(.leftctrl) or dev.isPressed(.rightctrl),
        .alt = dev.isPressed(.leftalt) or dev.isPressed(.rightalt),
    };
    var buf: [keymap.max_chars]u8 = undefined;
    for (keymap.toChars(key, mods, &buf)) |c| {
        urd.dev.console.pushChar(c);
    }
}

// =============================================================
// Imports
// =============================================================

const common = @import("common");
const urd = @import("urthr");
const Key = common.input_codes.Key;
const Device = @import("Device.zig");
const Handler = @import("Handler.zig");
const keymap = @import("keymap.zig");
