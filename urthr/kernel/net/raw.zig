//! Raw IP socket.
//!

/// Open a raw socket and return its descriptor.
pub fn open() net.Error!usize {
    return 0;
}

// =============================================================
// Socket API
// =============================================================

/// Socket backend for raw sockets.
pub const socket_backend = fs.SocketFs.Backend{
    .read = sockRead,
    .write = sockWrite,
    .poll = sockPoll,
    .close = sockClose,
    .shutdown = sockShutdown,
    .release = sockRelease,
    .connect = sockConnect,
    .bind = sockBind,
    .listen = sockListen,
    .accept = sockAccept,
    .getEndpoint = sockGetEndpoint,
};

/// Receiving on a raw socket is not supported.
fn sockRead(_: usize, _: []u8, _: bool) fs.Error!fs.SocketFs.RecvResult {
    return fs.Error.Unsupported;
}

/// TODO: sending on a raw socket is not supported.
fn sockWrite(_: usize, _: []const u8, _: ?fs.SocketFs.Endpoint, _: bool) fs.Error!usize {
    return fs.Error.Unsupported;
}

/// TODO: raw sockets are never ready for I/O.
fn sockPoll(_: usize) fs.PollResult {
    return .{ .events = .{} };
}

/// Raw sockets have nothing to close.
fn sockClose(_: usize) void {}

/// TODO: Half-close of a raw socket is not supported.
fn sockShutdown(_: usize, _: fs.SocketFs.ShutdownOption) fs.Error!void {
    return fs.Error.Unsupported;
}

/// Raw sockets have nothing to release.
fn sockRelease(_: usize) void {}

/// TODO: connecting a raw socket is not supported.
fn sockConnect(_: usize, _: fs.SocketFs.Endpoint, _: bool) fs.Error!void {
    return fs.Error.Unsupported;
}

/// TODO: binding a raw socket is not supported.
fn sockBind(_: usize, _: fs.SocketFs.Endpoint) fs.Error!void {
    return fs.Error.Unsupported;
}

/// TODO: listening on a raw socket is not supported.
fn sockListen(_: usize, _: u32) fs.Error!void {
    return fs.Error.Unsupported;
}

/// Accepting on a raw socket is not supported.
fn sockAccept(_: usize, _: bool) fs.Error!usize {
    return fs.Error.Unsupported;
}

/// TODO: getting endpoints of a raw socket is not supported.
fn sockGetEndpoint(_: usize, _: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    return fs.Error.Unsupported;
}

// =============================================================
// Imports
// =============================================================

const urd = @import("urthr");
const fs = urd.fs;
const net = urd.net;
