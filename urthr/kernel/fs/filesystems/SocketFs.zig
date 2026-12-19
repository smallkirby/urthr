//! Socket filesystem.
//!
//! Not mounted in the VFS tree.
//!
//! This is a thin wrapper around protocol-specific socket implementation.

const Self = @This();

/// Operations a protocol module must provide to back a socket file.
pub const Backend = struct {
    /// Read data from the socket identified by `desc`.
    ///
    /// Reports the endpoint it came from.
    ///
    /// Point-to-point protocols report the connected peer's endpoint.
    read: *const fn (desc: usize, buf: []u8, nonblock: bool) fs.Error!RecvResult,
    /// Read data and transferred files from the socket identified by `desc`.
    ///
    /// Reports endpoint it came from.
    ///
    /// null if the protocol cannot pass files.
    recvFiles: ?*const fn (desc: usize, buf: []u8, nonblock: bool) fs.Error!RecvResult = null,
    /// Write data to the socket identified by `desc`.
    ///
    /// If `dest` is given, sends to that endpoint instead of the connected remote endpoint.
    ///
    /// Point-to-point protocols ignore `dest` and always send to the connected peer.
    write: *const fn (desc: usize, buf: []const u8, dest: ?Endpoint, nonblock: bool) fs.Error!usize,
    /// Write data along with the files to the socket identified by `desc`.
    ///
    /// If `dest` is given, sends to that endpoint instead of the connected remote endpoint.
    ///
    /// `files` are set to null when the protocol takes over the ownership.
    /// Otherwise, the caller stills owns the files and are responsible for releasing them.
    ///
    /// null if the protocol cannot pass files.
    sendFiles: ?*const fn (desc: usize, buf: []const u8, files: *?FileRefs, nonblock: bool) fs.Error!usize = null,
    /// Return the current I/O readiness of the socket identified by `desc`.
    poll: *const fn (desc: usize) fs.PollResult,
    /// Close the connection of the socket identified by `desc`.
    ///
    /// The descriptor remains valid until explicitly released.
    close: *const fn (desc: usize) void,
    /// Shut down the sending and/or receiving side of the socket identified by `desc`.
    ///
    /// The socket must stay valid until it is closed.
    shutdown: *const fn (desc: usize, how: ShutdownOption) fs.Error!void,
    /// Drop the reference to the socket identified by `desc` held by the file.
    ///
    /// Implementation can perform any necessary cleanup and destroy resources.
    /// Called only once when the file is destroyed.
    release: *const fn (desc: usize) void,
    /// Connect the socket identified by `desc` to the given remote endpoint.
    connect: *const fn (desc: usize, ep: Endpoint, nonblock: bool) fs.Error!void,
    /// Bind the socket identified by `desc` to the given local endpoint.
    bind: *const fn (desc: usize, ep: Endpoint) fs.Error!void,
    /// Mark the socket identified by `desc` as listening for incoming connections.
    ///
    /// Accepted connections must be queued up to `qlen` connections.
    listen: *const fn (desc: usize, qlen: u32) fs.Error!void,
    /// Take an established connection from the accept queue of the socket.
    ///
    /// Returns the descriptor of the new socket.
    accept: *const fn (desc: usize, nonblock: bool) fs.Error!usize,
    /// Get endpoint information of the socket.
    getEndpoint: *const fn (desc: usize, host: Host) fs.Error!Endpoint,
    /// Get the credential of the connected peer.
    ///
    /// null if the protocol does not support it.
    getPeerCred: ?*const fn (desc: usize) PeerCred = null,
};

/// Address of a socket endpoint.
pub const Endpoint = union(enum) {
    /// IPv4 endpoint.
    inet: Inet,
    /// L2 endpoint.
    packet: net.packet.Address,
    /// Unix domain endpoint.
    unix: Unix,

    /// IPv4 address and port.
    pub const Inet = struct {
        /// Address of the endpoint.
        addr: net.ip.IpAddr,
        /// Port of the endpoint.
        port: u16,
    };

    /// Path of a Unix domain socket.
    ///
    /// Unnamed if the path is empty.
    pub const Unix = struct {
        /// Maximum length of the path.
        pub const path_max = 108;

        /// Path without a trailing NUL.
        buf: [path_max]u8 = undefined,
        /// Length of the path.
        len: usize = 0,

        /// Construct from the given path.
        pub fn init(name: []const u8) error{NameTooLong}!Unix {
            if (name.len > path_max) {
                return error.NameTooLong;
            }

            var self: Unix = .{ .len = name.len };
            @memcpy(self.buf[0..name.len], name);
            return self;
        }

        /// Get the path of the Unix domain socket.
        pub fn path(self: *const Unix) []const u8 {
            return self.buf[0..self.len];
        }
    };
};

/// Host kind.
pub const Host = enum {
    /// Local host.
    local,
    /// Remote host.
    remote,
};

/// Result of receiving data from a socket.
pub const RecvResult = struct {
    /// Number of bytes received.
    len: usize,
    /// Endpoint the data was received from.
    from: Endpoint,
    /// Files passed along with the data. The caller owns them.
    files: ?FileRefs = null,
};

/// Credential of the peer process of a socket.
pub const PeerCred = struct {
    /// Process ID.
    pid: urd.task.thread.Tgid = 0,
    /// Effective user ID.
    uid: u32 = std.math.maxInt(u32),
    /// Effective group ID.
    gid: u32 = std.math.maxInt(u32),

    /// Unknown credential.
    pub const unknown: PeerCred = .{};
};

/// Open files passed through a socket.
///
/// This struct holds a reference to each file.
pub const FileRefs = struct {
    /// Passed files.
    list: []*fs.File,

    /// Drop the references and free the list.
    pub fn deinit(self: FileRefs, allocator: Allocator) void {
        for (self.list) |file| {
            file.unref();
        }
        allocator.free(self.list);
    }
};

/// Mount of this filesystem.
mount: *fs.Mount,
/// Memory allocator.
allocator: Allocator,

/// Initialize a socket filesystem instance.
pub fn init(allocator: Allocator) fs.Error!*Self {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .mount = try fs.Mount.createAnon(self, &socket_fsops, allocator),
    };

    return self;
}

/// Create a new socket file wrapping the given protocol-specific descriptor.
///
/// The created socket is backed by the given protocol backend.
/// The backend can identify the socket instance by the given opaque descriptor.
pub fn createSocket(self: *Self, backend: *const Backend, desc: usize) fs.Error!*fs.File {
    const allocator = self.allocator;

    // Allocate inode.
    const inode = try allocator.create(InodeImpl);
    inode.* = .{
        .common = .{
            .number = 0, // TODO
            .size = 0,
            .ftype = .socket,
            .iops = socket_iops,
            .fops = undefined,
        },
        .allocator = allocator,
    };

    // Allocate dentry and associate it with the inode.
    // The dentry takes over the inode reference only on success.
    const dentry = fs.Dentry.create(
        "",
        &inode.common,
        null,
        allocator,
    ) catch |err| {
        inode.common.unref();
        return err;
    };
    errdefer dentry.unref();

    // Allocate file context and file object.
    const ctx = try allocator.create(FileCtx);
    errdefer allocator.destroy(ctx);
    ctx.* = .{ .desc = desc, .backend = backend };

    const file = try allocator.create(fs.File);
    errdefer allocator.destroy(file);
    file.* = .{
        .path = .{ .dentry = dentry, .mount = self.mount },
        .offset = 0,
        .access = .{},
        .seekable = false,
        .ops = socket_fops,
        .ctx = ctx,
        .allocator = allocator,
    };

    return file;
}

/// Connect the given socket file to the given remote endpoint.
pub fn connect(file: *fs.File, ep: Endpoint) fs.Error!void {
    const ctx = try ctxFromFile(file);
    const nonblock = file.status_flags.nonblock;
    return ctx.backend.connect(ctx.desc, ep, nonblock);
}

/// Bind the given socket file to the given local endpoint.
pub fn bind(file: *fs.File, ep: Endpoint) fs.Error!void {
    const ctx = try ctxFromFile(file);
    return ctx.backend.bind(ctx.desc, ep);
}

/// Mark the given socket file as listening for incoming connections.
pub fn listen(file: *fs.File, qlen: u32) fs.Error!void {
    const ctx = try ctxFromFile(file);
    return ctx.backend.listen(ctx.desc, qlen);
}

/// Accept a connection on the given listening socket file.
///
/// Returns a new socket file for the accepted connection.
pub fn accept(file: *fs.File) fs.Error!*fs.File {
    const ctx = try ctxFromFile(file);
    const nonblock = file.status_flags.nonblock;

    const desc = try ctx.backend.accept(ctx.desc, nonblock);
    return fs.createSocket(ctx.backend, desc) catch |err| {
        ctx.backend.close(desc);
        ctx.backend.release(desc);
        return err;
    };
}

/// Get the endpoint information of the given socket file.
pub fn getEndpoint(file: *fs.File, host: Host) fs.Error!Endpoint {
    const ctx = try ctxFromFile(file);
    return ctx.backend.getEndpoint(ctx.desc, host);
}

/// Get the credential of the peer of the given socket file.
pub fn getPeerCred(file: *fs.File) fs.Error!PeerCred {
    const ctx = try ctxFromFile(file);
    if (ctx.backend.getPeerCred) |getter| {
        return getter(ctx.desc);
    } else {
        return fs.Error.Unsupported;
    }
}

/// Send data via the given socket file, optionally to an explicit destination.
///
/// `dest` is ignored by point-to-point protocols, which always send to the connected peer.
pub fn sendTo(file: *fs.File, buf: []const u8, dest: ?Endpoint) fs.Error!usize {
    const ctx = try ctxFromFile(file);
    return ctx.backend.write(
        ctx.desc,
        buf,
        dest,
        file.status_flags.nonblock,
    );
}

/// Send data along with files to pass.
///
/// The files are ignored by protocols which cannot pass them.
///
/// `files` are set to null when the protocol takes over the ownership.
/// Otherwise, the caller stills owns the files and are responsible for releasing them.
pub fn sendMsg(file: *fs.File, buf: []const u8, dest: ?Endpoint, files: *?FileRefs, dontwait: bool) fs.Error!usize {
    const ctx = try ctxFromFile(file);
    const nonblock = dontwait or file.status_flags.nonblock;

    if (files.* != null) {
        if (ctx.backend.sendFiles) |send| {
            return send(ctx.desc, buf, files, nonblock);
        }
    }
    return ctx.backend.write(ctx.desc, buf, dest, nonblock);
}

/// Receive data via the given socket file, along with the sender's endpoint.
pub fn recvFrom(file: *fs.File, buf: []u8) fs.Error!RecvResult {
    const ctx = try ctxFromFile(file);
    return ctx.backend.read(
        ctx.desc,
        buf,
        file.status_flags.nonblock,
    );
}

/// Receive data along with the passed files.
pub fn recvMsg(file: *fs.File, buf: []u8, dontwait: bool) fs.Error!RecvResult {
    const ctx = try ctxFromFile(file);
    const nonblock = dontwait or file.status_flags.nonblock;
    const recv = ctx.backend.recvFiles orelse ctx.backend.read;
    return recv(ctx.desc, buf, nonblock);
}

/// Options on how to shut down a socket connection.
pub const ShutdownOption = enum {
    /// Further receptions are disallowed.
    receive,
    /// Further transmissions are disallowed.
    send,
    /// Further receptions and transmissions are disallowed.
    both,
};

/// Shut down the given socket file's underlying connection of the given direction.
///
/// The socket stays valid until it is closed.
pub fn shutdown(file: *fs.File, how: ShutdownOption) fs.Error!void {
    const ctx = try ctxFromFile(file);
    return ctx.backend.shutdown(ctx.desc, how);
}

// =============================================================
// FS implementation

const socket_fsops = fs.FileSystem.Vtable{
    .statfs = &fsStatfs,
};

fn fsStatfs(_: *const anyopaque) fs.Error!fs.FileSystem.Stat {
    return .{ .fs_type = .sockfs };
}

// =============================================================
// Inode implementation

/// Socket-specific inode implementation.
const InodeImpl = struct {
    /// Common part of the inode.
    common: fs.Inode,
    /// Memory allocator.
    allocator: Allocator,

    pub fn from(inode: *fs.Inode) *InodeImpl {
        return @fieldParentPtr("common", inode);
    }
};

/// Per-open file context.
const FileCtx = struct {
    /// Opaqueue protocol-specific descriptor.
    desc: usize,
    /// Pointer to the socket backend for the protocol.
    backend: *const Backend,
    /// Whether the backend socket has already been released.
    closed: bool = false,
};

/// Release the backend socket at most once.
fn closeOnce(ctx: *FileCtx) void {
    if (ctx.closed) return;
    ctx.closed = true;
    ctx.backend.close(ctx.desc);
}

const socket_iops = fs.Inode.Ops{
    .lookup = &iLookup,
    .deinit = &iDeinit,
};

fn iLookup(_: *fs.Inode, _: []const u8) fs.Error!?*fs.Inode {
    return null;
}

fn iDeinit(inode: *fs.Inode) void {
    const impl = InodeImpl.from(inode);
    impl.allocator.destroy(impl);
}

/// Get the socket context of the given file.
fn ctxFromFile(file: *fs.File) fs.Error!*FileCtx {
    if (file.getType() != .socket) {
        return fs.Error.NotSocket;
    }
    return @ptrCast(@alignCast(file.ctx));
}

// =============================================================
// File vtable

const socket_fops = fs.File.Ops{
    .open = &fOpen,
    .iterate = &fIterate,
    .read = &fRead,
    .write = &fWrite,
    .close = &fClose,
    .poll = &fPoll,
};

fn fOpen(_: *fs.Inode, _: Allocator) fs.Error!*anyopaque {
    unreachable;
}

fn fIterate(_: *fs.File.Iterator, _: Allocator) fs.Error!?fs.File.IterResult {
    return null;
}

fn fRead(file: *fs.File, buf: []u8, _: usize) fs.Error!usize {
    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    const result = try ctx.backend.read(
        ctx.desc,
        buf,
        file.status_flags.nonblock,
    );
    return result.len;
}

fn fWrite(file: *fs.File, buf: []const u8, _: usize) fs.Error!usize {
    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    return ctx.backend.write(
        ctx.desc,
        buf,
        null,
        file.status_flags.nonblock,
    );
}

fn fClose(context: *anyopaque, allocator: Allocator) void {
    const ctx: *FileCtx = @ptrCast(@alignCast(context));
    closeOnce(ctx);
    ctx.backend.release(ctx.desc);
    allocator.destroy(ctx);
}

fn fPoll(file: *fs.File) fs.Error!fs.PollResult {
    const ctx: *FileCtx = @ptrCast(@alignCast(file.ctx));
    return ctx.backend.poll(ctx.desc);
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Allocator = std.mem.Allocator;
const urd = @import("urthr");
const fs = urd.fs;
const net = urd.net;
