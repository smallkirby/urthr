//! Text-mode console backed by a raw pixel buffer.
//!
//! This struct implements `Console` interface.

const Self = @This();

/// State of the ANSI/VT100 escape sequence parser.
const CsiParser = struct {
    /// Maximum number of `;`-separated parameters tracked in a CSI sequence.
    const max_params = 6;

    const State = enum {
        /// Not inside an escape sequence.
        normal,
        /// Just encountered ESC and waiting for `[` to start a CSI sequence.
        esc,
        /// Inside a CSI sequence.
        csi,
        /// Just encountered `ESC (` or `ESC )` and waiting for the charset.
        charset,
        /// Just encountered `ESC ]`.
        osc_start,
        /// Inside a palette definition of the Linux console.
        osc_palette,
        /// Inside an other OSC string.
        osc_string,
        /// Encountered ESC inside an OSC string.
        osc_esc,
    };

    /// Parser state.
    state: State = .normal,
    /// Parameters accumulated for the CSI sequence currently being parsed.
    params: [max_params]u16 = undefined,
    /// Number of parameters accumulated so far.
    nparams: u8 = 0,
    /// Value of the CSI parameter currently being accumulated.
    cur: u16 = 0,
    /// Whether the sequence has a `?` DEC private mode prefix.
    private: bool = false,
    /// Character set slot currently targeted by `ESC (` or `ESC )`.
    slot: u1 = 0,
    /// Number of remaining bytes of the OSC palette definition.
    palette_remaining: u8 = 0,

    /// Append the currently accumulated parameter.
    fn commitParam(self: *CsiParser) void {
        if (self.nparams < max_params) {
            self.params[self.nparams] = self.cur;
            self.nparams += 1;
        }
        self.cur = 0;
    }
};

/// Cursor state saved by DECSC and restored by DECRC.
const SavedCursor = struct {
    /// Cursor column in glyph units.
    col: u32,
    /// Cursor row in glyph units.
    row: u32,
    /// Foreground color.
    fg: u32,
    /// Background color.
    bg: u32,
    /// Whether bold output is active.
    bold: bool,
    /// Whether foreground and background colors are swapped.
    reverse: bool,
    /// Whether underline is active.
    underline: bool,
    /// Character sets G0 and G1.
    charsets: [2]Charset,
    /// Index of the character set in use.
    charset: usize,
};

/// Target rows for scrolling operations.
const ScrollRegion = struct {
    /// First row of the scrolling region.
    top: u32,
    /// Last row of the scrolling region.
    bottom: u32,

    pub fn set(self: *ScrollRegion, top: u32, bottom: u32) void {
        self.top = top;
        self.bottom = bottom;
    }
};

/// Framebuffer to render on.
fb: Framebuffer,
/// Index of the line of the buffer shown at the top of the screen.
origin: u32,

/// Cursor column in glyph units.
col: u32,
/// Cursor row in glyph units.
row: u32,
/// Number of text columns.
cols: u32,
/// Number of text rows.
rows: u32,
/// Target rows for scrolling operations.
scregion: ScrollRegion,

/// Foreground color packed as a raw pixel word.
fg: u32,
/// Background color packed as a raw pixel word.
bg: u32,
/// Whether bold output is active.
bold: bool,
/// Whether foreground and background colors are swapped.
reverse: bool,
/// Whether underline is active.
underline: bool,
/// Character sets G0 and G1.
charsets: [2]Charset,
/// Index of the character set in use.
charset: usize,
/// Whether the cursor is currently rendered on screen.
cursor_shown: bool,
/// Whether the cursor is allowed to be shown.
cursor_enabled: bool,
/// Whether characters are inserted instead of overwriting.
insert: bool,
/// Saved cursor state.
saved: SavedCursor,

/// ANSI/VT100 escape sequence parser state.
csi: CsiParser,

/// Initialize the framebuffer console.
pub fn init(fb: Framebuffer) Self {
    var self = Self{
        .fb = fb,
        .origin = 0,

        .col = 0,
        .row = 0,
        .cols = @intCast(fb.width / font.glyph_width),
        .rows = @intCast(fb.height / font.glyph_height),
        .scregion = .{
            .top = 0,
            .bottom = @intCast(fb.height / font.glyph_height - 1),
        },

        .fg = pack(fb.format, 0xFF, 0xFF, 0xFF),
        .bg = pack(fb.format, 0x00, 0x00, 0x00),
        .bold = false,
        .reverse = false,
        .underline = false,
        .charsets = @splat(.ascii),
        .charset = 0,
        .cursor_shown = false,
        .cursor_enabled = true,
        .insert = false,
        .saved = undefined,

        .csi = .{},
    };
    self.saveCursor();

    // Clear the whole buffer.
    self.fillLines(0, self.getBufferHeight());

    return self;
}

/// Pack a logical RGB color into a raw pixel word.
fn pack(format: PixelFormat, r: u8, g: u8, b: u8) u32 {
    return switch (format) {
        .rgbx8888 => (@as(u32, 0xFF) << 24) | (@as(u32, b) << 16) | (@as(u32, g) << 8) | @as(u32, r << 0),
        .bgrx8888 => (@as(u32, 0xFF) << 24) | (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b << 0),
        .rgb565 => (@as(u32, r >> 3) << 11) | (@as(u32, g >> 2) << 5) | @as(u32, b >> 3),
    };
}

// =============================================================
// Console interface
// =============================================================

/// Return a `Console` interface backed by this framebuffer console.
pub fn interface(self: *Self) Console {
    return .{
        .vtable = vtable,
        .ctx = self,
    };
}

const vtable = Console.Vtable{
    .putc = putc,
    .write = write,
    .flush = flush,
    .tick = tick,
    .getSize = getSize,
};

/// Put a single character.
fn putc(ctx: *anyopaque, c: u8) void {
    write(ctx, &.{c});
}

/// Put a string.
fn write(ctx: *anyopaque, s: []const u8) void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    // Hide the cursor before touching the screen.
    self.setCursorVisible(false);
    defer self.setCursorVisible(true);

    for (s) |c| self.putcRaw(c);
}

/// Put a single character while the cursor is hidden.
fn putcRaw(self: *Self, c: u8) void {
    switch (self.csi.state) {
        .normal => self.putcNormal(c),
        .esc => self.putcEsc(c),
        .csi => self.putcCsi(c),
        .charset => {
            self.charsets[self.csi.slot] = .from(c);
            self.csi.state = .normal;
        },
        .osc_start => switch (c) {
            // Reset the palette (no terminator).
            'R' => self.csi.state = .normal,
            // `ESC ] P nrrggbb` sets a palette entry (no terminator).
            'P' => {
                self.csi.state = .osc_palette;
                self.csi.palette_remaining = "nrrggbb".len;
            },
            // Terminator.
            0x07 => self.csi.state = .normal,
            // Escape.
            0x1B => self.csi.state = .osc_esc,
            // Inside unhandled OSC string.
            else => self.csi.state = .osc_string,
        },
        .osc_palette => {
            self.csi.palette_remaining -= 1;
            if (self.csi.palette_remaining == 0) {
                self.csi.state = .normal; // TODO: not handled
            }
        },
        .osc_string => switch (c) {
            0x07 => self.csi.state = .normal,
            0x1B => self.csi.state = .osc_esc,
            else => {}, // TODO: not handled
        },
        .osc_esc => self.csi.state = if (c == '\\') .normal else .osc_string,
    }
}

/// Periodic housekeeping hook.
fn tick(ctx: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.setCursorVisible(!self.cursor_shown);
}

/// Get the screen size in glyph units.
fn getSize(ctx: *anyopaque) Console.Size {
    const self: *Self = @ptrCast(@alignCast(ctx));
    return .{ .rows = @intCast(self.rows), .cols = @intCast(self.cols) };
}

/// Handle a byte outside of any escape sequence.
fn putcNormal(self: *Self, c: u8) void {
    switch (c) {
        0x1B => self.csi.state = .esc,
        '\n' => {
            self.col = self.cursorCol();
            self.advanceRow();
        },
        '\r' => {
            self.col = 0;
        },
        0x08 => {
            self.col = self.cursorCol() -| 1;
        },
        '\t' => self.tab(),
        0x0E => self.charset = 1,
        0x0F => self.charset = 0,
        else => {
            if (self.col == self.cols) {
                self.col = 0;
                self.advanceRow();
            }
            if (self.insert) {
                self.insertChars(1);
            }
            self.drawGlyph(self.col, self.row, self.charsets[self.charset].map(c));
            self.col += 1; // wrapping is deferred until the next character.
        },
    }
}

/// Handle a byte right after ESC.
fn putcEsc(self: *Self, c: u8) void {
    switch (c) {
        // CSI
        '[' => {
            self.csi.state = .csi;
            self.csi.nparams = 0;
            self.csi.cur = 0;
            self.csi.private = false;
        },
        // Charset
        '(', ')' => {
            self.csi.state = .charset;
            self.csi.slot = @intFromBool(c == ')');
        },
        // OSC
        ']' => self.csi.state = .osc_start,
        // Reset to the initial state.
        'c' => {
            self.reset();
            self.csi.state = .normal;
        },
        // Reverse index
        'M' => {
            self.reverseIndex();
            self.csi.state = .normal;
        },
        // DECSC
        '7' => {
            self.saveCursor();
            self.csi.state = .normal;
        },
        // DECRC
        '8' => {
            self.restoreCursor();
            self.csi.state = .normal;
        },
        else => self.csi.state = .normal,
    }
}

/// Character set.
const Charset = enum(u8) {
    /// DEC special graphics.
    line_drawing = '0',
    /// US-ASCII.
    ascii = 'B',

    /// Get the charset from the designator byte.
    ///
    /// Unsupported designators fall back to US-ASCII.
    fn from(designator: u8) Charset {
        return std.enums.fromInt(Charset, designator) orelse .ascii;
    }

    /// Map a byte to the character to draw in this charset.
    fn map(self: Charset, c: u8) u8 {
        return switch (self) {
            .ascii => c,

            // TODO: no corresponding glyphs.
            .line_drawing => switch (c) {
                0x71 => '-',
                0x78 => '|',
                0x6A, 0x6B, 0x6C, 0x6D, 0x74, 0x75, 0x76, 0x77, 0x6E => '+',
                else => c,
            },
        };
    }
};

/// Handle a byte inside a CSI sequence.
fn putcCsi(self: *Self, c: u8) void {
    switch (c) {
        '?' => self.csi.private = true,
        '0'...'9' => self.csi.cur = self.csi.cur *| 10 +| @as(u16, c - '0'),
        ';' => self.csi.commitParam(),
        else => {
            self.csi.commitParam();
            if (self.csi.private) {
                self.handlePrivateCsi(c);
            } else {
                self.handleCsi(c);
            }
            self.csi.state = .normal;
        },
    }
}

/// Dispatch a CSI sequence by its final byte.
fn handleCsi(self: *Self, final: u8) void {
    const param0: u16 = if (self.csi.nparams > 0) self.csi.params[0] else 0;
    const param1: u16 = if (self.csi.nparams > 1) self.csi.params[1] else 0;
    switch (final) {
        'm' => self.applySgr(),
        'K' => self.eraseInLine(param0),
        'J' => self.eraseInDisplay(param0),
        'A' => self.moveCursor(0, -@as(i32, @max(param0, 1))),
        'B' => self.moveCursor(0, @as(i32, @max(param0, 1))),
        'C' => self.moveCursor(@as(i32, @max(param0, 1)), 0),
        'D' => self.moveCursor(-@as(i32, @max(param0, 1)), 0),
        'H', 'f' => self.setCursor(
            if (self.csi.nparams > 0) self.csi.params[0] else 1,
            if (self.csi.nparams > 1) self.csi.params[1] else 1,
        ),
        'G' => self.setCursor(@intCast(self.row + 1), @max(param0, 1)),
        'd' => self.setCursor(@max(param0, 1), @intCast(self.col + 1)),
        'r' => self.setScrollRegion(param0, param1),
        'L' => self.insertLines(@max(param0, 1)),
        'M' => self.deleteLines(@max(param0, 1)),
        '@' => self.insertChars(@max(param0, 1)),
        'P' => self.deleteChars(@max(param0, 1)),
        'X' => self.eraseChars(@max(param0, 1)),
        'h', 'l' => if (param0 == 4) {
            self.insert = final == 'h';
        },
        else => {},
    }
}

/// Dispatch a CSI sequence having the `?` prefix.
fn handlePrivateCsi(self: *Self, final: u8) void {
    const param0: u16 = if (self.csi.nparams > 0) self.csi.params[0] else 0;
    switch (final) {
        'h', 'l' => if (param0 == 25) {
            self.cursor_enabled = final == 'h';
        },
        else => {},
    }
}

/// Reset the terminal to the initial state and clear the screen.
fn reset(self: *Self) void {
    self.resetColors();
    self.charsets = @splat(.ascii);
    self.charset = 0;
    self.cursor_enabled = true;
    self.insert = false;
    self.scregion.set(0, self.rows - 1);
    self.setCursor(1, 1);
    self.saveCursor();
    self.clear();
}

/// Insert `n` blank rows at the cursor row, shifting the following rows down.
fn insertLines(self: *Self, n: u32) void {
    if (self.row < self.scregion.top or self.row > self.scregion.bottom) {
        return;
    }
    self.scrollDown(self.row, n);
}

/// Delete `n` rows from the cursor row, shifting the following rows up.
fn deleteLines(self: *Self, n: u32) void {
    if (self.row < self.scregion.top or self.row > self.scregion.bottom) {
        return;
    }
    self.scrollUp(self.row, n);
}

/// Insert `n` blank characters at the cursor, shifting the rest of the row right.
fn insertChars(self: *Self, n: u32) void {
    const col = self.cursorCol();
    const count = @min(n, self.cols - col);
    self.copyColumns(col + count, col, self.cols - (col + count));
    self.clearRowRange(self.row, col, col + count);
}

/// Delete `n` characters at the cursor, shifting the rest of the row left.
fn deleteChars(self: *Self, n: u32) void {
    const col = self.cursorCol();
    const count = @min(n, self.cols - col);
    self.copyColumns(col, col + count, self.cols - col - count);
    self.clearRowRange(self.row, self.cols - count, self.cols);
}

/// Erase `n` characters from the cursor without shifting.
fn eraseChars(self: *Self, n: u32) void {
    const col = self.cursorCol();
    const count = @min(n, self.cols - col);
    self.clearRowRange(self.row, col, col + count);
}

/// Move the cursor to the 1-based `(row, col)` position.
fn setCursor(self: *Self, row: u32, col: u32) void {
    self.row = @min(if (row > 0) row - 1 else 0, self.rows - 1);
    self.col = @min(if (col > 0) col - 1 else 0, self.cols - 1);
}

/// Move the cursor by a relative `(dcol, drow)` offset.
fn moveCursor(self: *Self, dcol: i32, drow: i32) void {
    const col = std.math.clamp(
        @as(i32, @intCast(self.col)) + dcol,
        0,
        @as(i32, @intCast(self.cols - 1)),
    );
    const row = std.math.clamp(
        @as(i32, @intCast(self.row)) + drow,
        0,
        @as(i32, @intCast(self.rows - 1)),
    );
    self.col = @intCast(col);
    self.row = @intCast(row);
}

/// Save the current cursor position and attributes.
fn saveCursor(self: *Self) void {
    self.saved = .{
        .col = self.col,
        .row = self.row,
        .fg = self.fg,
        .bg = self.bg,
        .bold = self.bold,
        .reverse = self.reverse,
        .underline = self.underline,
        .charsets = self.charsets,
        .charset = self.charset,
    };
}

/// Restore the cursor position and attributes.
fn restoreCursor(self: *Self) void {
    self.col = self.saved.col;
    self.row = self.saved.row;
    self.fg = self.saved.fg;
    self.bg = self.saved.bg;
    self.bold = self.saved.bold;
    self.reverse = self.saved.reverse;
    self.underline = self.saved.underline;
    self.charsets = self.saved.charsets;
    self.charset = self.saved.charset;
}

/// Set the scrolling region to the 1-based rows `(top, bottom)`.
///
/// Zero selects the edge of the screen.
/// Invalid regions are ignored.
fn setScrollRegion(self: *Self, top: u32, bottom: u32) void {
    const first = @max(top, 1) - 1;
    const last = if (bottom == 0) self.rows - 1 else @min(bottom, self.rows) - 1;
    if (first >= last) {
        return;
    }

    self.scregion.set(first, last);
    self.setCursor(1, 1);
}

/// Advance the cursor to the next tab stop.
fn tab(self: *Self) void {
    const tab_stop = 8;
    self.col = @min(util.roundup(self.col + 1, tab_stop), self.cols);
    if (self.col >= self.cols) {
        self.col = 0;
        self.advanceRow();
    }
}

/// ANSI 8-color palette (SGR 30-37 / 40-47).
const ansi_palette = [8][3]u8{
    .{ 0, 0, 0 },
    .{ 170, 0, 0 },
    .{ 0, 170, 0 },
    .{ 170, 85, 0 },
    .{ 0, 0, 170 },
    .{ 170, 0, 170 },
    .{ 0, 170, 170 },
    .{ 170, 170, 170 },
};

/// Bright ANSI 8-color palette.
const ansi_palette_bright = [8][3]u8{
    .{ 85, 85, 85 },
    .{ 255, 85, 85 },
    .{ 85, 255, 85 },
    .{ 255, 255, 85 },
    .{ 85, 85, 255 },
    .{ 255, 85, 255 },
    .{ 85, 255, 255 },
    .{ 255, 255, 255 },
};

/// Apply a SGR color.
fn applySgr(self: *Self) void {
    if (self.csi.nparams == 0) {
        self.resetColors();
        return;
    }

    for (self.csi.params[0..self.csi.nparams]) |p| {
        switch (p) {
            0 => self.resetColors(),
            1 => self.bold = true,
            4 => self.underline = true,
            7 => self.reverse = true,
            22 => self.bold = false,
            24 => self.underline = false,
            27 => self.reverse = false,
            30...37 => self.fg = self.ansiColor(@intCast(p - 30), self.bold),
            39 => self.fg = pack(self.fb.format, 0xFF, 0xFF, 0xFF),
            40...47 => self.bg = self.ansiColor(@intCast(p - 40), false),
            49 => self.bg = pack(self.fb.format, 0x00, 0x00, 0x00),
            90...97 => self.fg = self.ansiColor(@intCast(p - 90), true),
            100...107 => self.bg = self.ansiColor(@intCast(p - 100), true),
            else => {},
        }
    }
}

/// Pack an ANSI palette entry into a raw pixel word.
fn ansiColor(self: *Self, idx: u3, bright: bool) u32 {
    const rgb = if (bright) ansi_palette_bright[idx] else ansi_palette[idx];
    return pack(self.fb.format, rgb[0], rgb[1], rgb[2]);
}

/// Reset colors and attributes to initial state.
fn resetColors(self: *Self) void {
    self.bold = false;
    self.reverse = false;
    self.underline = false;
    self.fg = pack(self.fb.format, 0xFF, 0xFF, 0xFF);
    self.bg = pack(self.fb.format, 0x00, 0x00, 0x00);
}

/// Erase part of the current line.
fn eraseInLine(self: *Self, mode: u16) void {
    switch (mode) {
        // Cursor to end of line.
        0 => self.clearRowRange(self.row, self.cursorCol(), self.cols),
        // Start to cursor.
        1 => self.clearRowRange(self.row, 0, self.cursorCol() + 1),
        // Entire line.
        2 => self.clearRowRange(self.row, 0, self.cols),
        else => {},
    }
}

/// Erase part of the screen.
fn eraseInDisplay(self: *Self, mode: u16) void {
    switch (mode) {
        // Cursor to end of screen.
        0 => {
            self.clearRowRange(self.row, self.cursorCol(), self.cols);
            var r = self.row + 1;
            while (r < self.rows) : (r += 1) self.clearRow(r);
        },
        // Start to cursor.
        1 => {
            var r: u32 = 0;
            while (r < self.row) : (r += 1) self.clearRow(r);
            self.clearRowRange(self.row, 0, self.cursorCol() + 1);
        },
        // Entire screen.
        2, 3 => self.clear(),
        else => {},
    }
}

/// Ensure that all previous output has been transmitted.
fn flush(_: *anyopaque) void {
    // No-op: framebuffer writes are immediately visible.
}

// =============================================================
// Internals
// =============================================================

/// Mask to invert all color bits of a pixel.
inline fn invertMask(format: PixelFormat) u32 {
    return switch (format) {
        .rgbx8888, .bgrx8888 => 0x00FFFFFF,
        .rgb565 => 0xFFFF,
    };
}

/// Store a raw pixel word at the pixel index.
inline fn storePixel(self: *const Self, idx: usize, color: u32) void {
    switch (self.fb.format.bytesPerPixel()) {
        2 => @as([*]u16, @ptrFromInt(self.fb.base))[idx] = @intCast(color),
        else => @as([*]u32, @ptrFromInt(self.fb.base))[idx] = color,
    }
}

/// Store pixel words starting from the pixel index.
inline fn fillPixels(self: *const Self, idx: usize, count: usize, color: u32) void {
    switch (self.fb.format.bytesPerPixel()) {
        2 => @memset(@as([*]u16, @ptrFromInt(self.fb.base))[idx..][0..count], @intCast(color)),
        else => @memset(@as([*]u32, @ptrFromInt(self.fb.base))[idx..][0..count], color),
    }
}

/// Invert the pixel at the pixel index.
inline fn invertPixel(self: *const Self, idx: usize) void {
    const mask = invertMask(self.fb.format);
    switch (self.fb.format.bytesPerPixel()) {
        2 => @as([*]u16, @ptrFromInt(self.fb.base))[idx] ^= @intCast(mask),
        else => @as([*]u32, @ptrFromInt(self.fb.base))[idx] ^= mask,
    }
}

/// Draws a single character glyph at the given text position.
fn drawGlyph(self: *Self, col: u32, row: u32, ch: u8) void {
    const glyph = font.glyphs[ch];

    const x0 = col * font.glyph_width;
    const y0 = self.origin + row * font.glyph_height;
    const stride = self.fb.pitch / self.fb.format.bytesPerPixel();
    const fg = if (self.reverse) self.bg else self.fg;
    const bg = if (self.reverse) self.fg else self.bg;

    for (glyph, 0..) |row_bytes, dy| {
        const underline = self.underline and dy == font.glyph_height - 1;

        var mask: u8 = 0x80;
        for (0..font.glyph_width) |dx| {
            const color = if (underline or row_bytes[0] & mask != 0) fg else bg;
            self.storePixel((y0 + dy) * stride + (x0 + dx), color);
            mask >>= 1;
        }
    }
}

/// Show or hide the cursor at its current position.
fn setCursorVisible(self: *Self, visible: bool) void {
    if ((visible and self.cursor_enabled) == self.cursor_shown) {
        return;
    }
    self.xorCursorCell();
    self.cursor_shown = !self.cursor_shown;
}

/// XOR-invert the pixel cell at the current cursor position.
fn xorCursorCell(self: *Self) void {
    const stride = self.fb.pitch / self.fb.format.bytesPerPixel();
    const x0 = self.cursorCol() * font.glyph_width;
    const y0 = self.origin + self.row * font.glyph_height;

    for (0..font.glyph_height) |dy| {
        for (0..font.glyph_width) |dx| {
            const idx = (y0 + dy) * stride + (x0 + dx);
            self.invertPixel(idx);
        }
    }
}

/// Column where the cursor is on the screen.
///
/// Wraps to the last column when cursor position exceeds the screen width.
fn cursorCol(self: *const Self) u32 {
    return @min(self.col, self.cols - 1);
}

/// Move the cursor to the next text row, scrolling if necessary.
fn advanceRow(self: *Self) void {
    if (self.row == self.scregion.bottom) {
        self.scrollUp(self.scregion.top, 1);
    } else {
        self.row = @min(self.row + 1, self.rows - 1);
    }
}

/// Move the cursor to the previous text row, scrolling if necessary.
fn reverseIndex(self: *Self) void {
    if (self.row == self.scregion.top) {
        self.scrollDown(self.scregion.top, 1);
    } else {
        self.row -|= 1;
    }
}

/// Scroll the rows from `top` to the bottom of the scrolling region up by `n` rows.
///
/// New rows at the bottom are cleared.
fn scrollUp(self: *Self, top: u32, n: u32) void {
    const bottom = self.scregion.bottom;
    const count = @min(n, bottom - top + 1);

    // Hardware scrolling can only move the whole screen.
    if (self.fb.vtable.setOrigin != null and top == 0 and bottom == self.rows - 1) {
        for (0..count) |_| self.scrollOrigin();
    } else {
        self.copyRows(top, top + count, bottom - (top + count) + 1);
        for (bottom + 1 - count..bottom + 1) |row| {
            self.clearRow(@intCast(row));
        }
    }
}

/// Scroll the rows from `top` to the bottom of the scrolling region down by `n` rows.
///
/// New rows at the `top` are cleared.
fn scrollDown(self: *Self, top: u32, n: u32) void {
    const bottom = self.scregion.bottom;
    const count = @min(n, bottom - top + 1);

    self.copyRows(top + count, top, bottom - (top + count) + 1);
    for (top..top + count) |row| {
        self.clearRow(@intCast(row));
    }
}

/// Copy `count` text rows from the row `src` to the row `dst`.
///
/// The ranges may overlap.
fn copyRows(self: *Self, dst: u32, src: u32, count: u32) void {
    const row_size = font.glyph_height * self.fb.pitch;
    const base = self.fb.base + self.origin * self.fb.pitch;
    const len = count * row_size;
    @memmove(
        @as([*]u8, @ptrFromInt(base + dst * row_size))[0..len],
        @as([*]u8, @ptrFromInt(base + src * row_size))[0..len],
    );
}

/// Copy `count` columns of the cursor row from the column `src` to the column `dst`.
///
/// The ranges may overlap.
fn copyColumns(self: *Self, dst: u32, src: u32, count: u32) void {
    const column_size = font.glyph_width * self.fb.format.bytesPerPixel();
    const y0 = self.origin + self.row * font.glyph_height;
    const len = count * column_size;

    for (0..font.glyph_height) |dy| {
        const line = self.fb.base + (y0 + dy) * self.fb.pitch;
        @memmove(
            @as([*]u8, @ptrFromInt(line + dst * column_size))[0..len],
            @as([*]u8, @ptrFromInt(line + src * column_size))[0..len],
        );
    }
}

/// Scroll the whole screen up by one text row by moving the origin.
fn scrollOrigin(self: *Self) void {
    // Rewind the buffer if the new origin exceeds its height.
    if (self.origin + font.glyph_height + self.fb.height > self.getBufferHeight()) {
        self.rewind();
    }

    // Scroll up and clear the last new line.
    self.origin += font.glyph_height;
    self.fillLines((self.rows - 1) * font.glyph_height, self.fb.height);
    self.fb.setOrigin(self.origin);
}

/// Move the visible lines to the top of the buffer and reset the origin.
fn rewind(self: *Self) void {
    const pitch = self.fb.pitch;
    const text_lines = self.rows * font.glyph_height;

    self.fb.copyWithin(0, self.origin * pitch, text_lines * pitch);
    self.origin = 0;
}

/// Get the number of lines of the buffer.
///
/// When a hardware scroll is available, return value can be larger than the screen height.
fn getBufferHeight(self: *const Self) usize {
    return if (self.fb.vtable.setOrigin != null)
        self.fb.getBufferHeight()
    else
        self.fb.height;
}

/// Fill the lines relative to the origin with the background color.
fn fillLines(self: *Self, y_start: usize, y_end: usize) void {
    const stride = self.fb.pitch / self.fb.format.bytesPerPixel();
    const start = (self.origin + y_start) * stride;
    const end = (self.origin + y_end) * stride;
    self.fillPixels(start, end - start, self.bg);
}

/// Clear the given text row by filling it with background color.
fn clearRow(self: *Self, text_row: u32) void {
    self.clearRowRange(text_row, 0, self.cols);
}

/// Clear columns `[col_start, col_end)` of the given text row with background color.
fn clearRowRange(self: *Self, text_row: u32, col_start: u32, col_end: u32) void {
    if (col_start >= col_end) return;

    const stride = self.fb.pitch / self.fb.format.bytesPerPixel();
    const y0 = self.origin + text_row * font.glyph_height;
    const x_start: usize = col_start * font.glyph_width;
    const x_end: usize = @min(col_end * font.glyph_width, self.fb.width);
    for (0..font.glyph_height) |dy| {
        self.fillPixels((y0 + dy) * stride + x_start, x_end - x_start, self.bg);
    }
}

/// Clear the screen by filling it with background color.
fn clear(self: *Self) void {
    self.fillLines(0, self.fb.height);
}

// =============================================================
// Tests
// =============================================================

test "pack" {
    try std.testing.expectEqual(0xFFFFFFFF, pack(.rgbx8888, 0xFF, 0xFF, 0xFF));
    try std.testing.expectEqual(0xFFFFFFFF, pack(.bgrx8888, 0xFF, 0xFF, 0xFF));
    try std.testing.expectEqual(0xFF000000, pack(.rgbx8888, 0x00, 0x00, 0x00));
    try std.testing.expectEqual(0xFF000000, pack(.bgrx8888, 0x00, 0x00, 0x00));

    try std.testing.expectEqual(0xFF0000FF, pack(.rgbx8888, 0xFF, 0x00, 0x00));
    try std.testing.expectEqual(0xFFFF0000, pack(.bgrx8888, 0xFF, 0x00, 0x00));

    try std.testing.expectEqual(0xFFFF0000, pack(.rgbx8888, 0x00, 0x00, 0xFF));
    try std.testing.expectEqual(0xFF0000FF, pack(.bgrx8888, 0x00, 0x00, 0xFF));

    try std.testing.expectEqual(0xFFFF, pack(.rgb565, 0xFF, 0xFF, 0xFF));
    try std.testing.expectEqual(0xF800, pack(.rgb565, 0xFF, 0x00, 0x00));
    try std.testing.expectEqual(0x001F, pack(.rgb565, 0x00, 0x00, 0xFF));
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const font = @import("font8x16");
const util = @import("util.zig");
const Console = @import("Console.zig");
const Framebuffer = @import("Framebuffer.zig");
const PixelFormat = Framebuffer.PixelFormat;
