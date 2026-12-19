//! POSIX compatibility layer for the socket API.

// =============================================================
// socket

/// syscall: socket
pub fn sysSocket(domain: AddressFamily, typ: SockType, protocol: i32) ReturnType {
    // Dispatch to appropriate socket creator based on the domain.
    return switch (domain) {
        .inet => socketInet(typ, protocol),
        .packet => socketPacket(typ, protocol),
        .unix => socketUnix(typ, protocol),
        else => .err(.eafnosupport),
    };
}

/// Create an IPv4 socket and return its file descriptor.
fn socketInet(typ: SockType, protocol: i32) ReturnType {
    if (typ.kind == .raw) {
        return socketRaw(typ, protocol);
    }

    // Check if the protocol matches the expected one for the socket type.
    const expected: IpProtocol = switch (typ.kind) {
        .stream => .tcp,
        .dgram => .udp,
        else => return .err(.socktnosupport),
    };
    if (protocol != 0 and protocol != @backingInt(expected)) {
        return .err(.protonosupport);
    }

    const open: *const fn () urd.net.Error!usize = switch (typ.kind) {
        .stream => urd.net.tcp.open,
        .dgram => urd.net.udp.open,
        else => unreachable,
    };
    const backend = switch (typ.kind) {
        .stream => &urd.net.tcp.socket_backend,
        .dgram => &urd.net.udp.socket_backend,
        else => unreachable,
    };

    const desc = open() catch return .err(.nomem);
    return createSocket(backend, desc, typ);
}

/// Create a raw IPv4 socket and return its file descriptor.
///
/// Needs privileged access.
fn socketRaw(typ: SockType, protocol: i32) ReturnType {
    if (!isPrivileged()) {
        return .err(.perm);
    }
    if (protocol != @backingInt(IpProtocol.raw)) {
        return .err(.protonosupport);
    }

    const desc = urd.net.raw.open() catch {
        return .err(.nomem);
    };
    return createSocket(&urd.net.raw.socket_backend, desc, typ);
}

/// Create a packet socket and return its file descriptor.
///
/// Needs privileged access.
fn socketPacket(typ: SockType, protocol: i32) ReturnType {
    if (!isPrivileged()) {
        return .err(.perm);
    }
    if (typ.kind != .dgram) {
        return .err(.socktnosupport);
    }

    const pint: u16 = @truncate(@as(u32, @bitCast(protocol)));
    const ethertype: net.ether.EtherType = @fromBackingInt(net.util.fromNetEndian(pint));
    const desc = net.packet.open(ethertype) catch {
        return .err(.nomem);
    };

    const backend = &net.packet.socket_backend;
    return createSocket(backend, desc, typ);
}

/// Create a UNIX domain socket and return its file descriptor.
fn socketUnix(typ: SockType, protocol: i32) ReturnType {
    if (typ.kind != .stream) {
        return .err(.socktnosupport);
    }
    if (protocol != 0) {
        return .err(.protonosupport);
    }

    const desc = net.unix.open() catch {
        return .err(.nomem);
    };
    const backend = &net.unix.socket_backend;
    return createSocket(backend, desc, typ);
}

// =============================================================

/// Create a socket file for the socket and install it in the file descriptor table.
fn createSocket(backend: *const SocketFs.Backend, desc: usize, typ: SockType) ReturnType {
    const file = urd.fs.createSocket(backend, desc) catch {
        backend.close(desc);
        backend.release(desc);
        return .err(.nomem);
    };
    defer file.unref();

    return installSocket(file, typ.nonblock, typ.cloexec);
}

/// Assign the socket file to a new file descriptor.
fn installSocket(file: *fs.File, nonblock: bool, cloexec: bool) ReturnType {
    if (nonblock) {
        file.status_flags.nonblock = true;
    }

    const cur = sched.getCurrent();
    const fd = cur.fs.fdtbl.allocAt(
        0,
        file,
        .{ .cloexec = cloexec },
    ) catch return .err(.mfile);

    return .success(@intCast(fd));
}

// =============================================================
// socketpair

/// syscall: socketpair
pub fn sysSocketPair(domain: AddressFamily, typ: SockType, protocol: i32, sv: *align(1) [2]i32) ReturnType {
    if (domain != .unix or typ.kind != .stream) {
        return .err(.opnotsupp);
    }
    if (protocol != 0) {
        return .err(.protonosupport);
    }

    // Create a pair of connected UNIX sockets.
    const backend = &net.unix.socket_backend;
    const descs = net.unix.openPair() catch {
        return .err(.nomem);
    };

    // Create socket files for both ends of socket.
    var files: [2]*fs.File = undefined;
    for (descs, 0..) |desc, i| {
        files[i] = urd.fs.createSocket(backend, desc) catch {
            for (files[0..i]) |f| {
                f.unref();
            }
            for (descs[i..]) |d| {
                backend.close(d);
                backend.release(d);
            }
            return .err(.nomem);
        };
    }
    defer for (files) |f| f.unref();

    // Install both ends in the fd table.
    const fdtbl = sched.getCurrent().fs.fdtbl;
    var fds: [2]i32 = undefined;
    for (files, 0..) |f, i| {
        const ret = installSocket(f, typ.nonblock, typ.cloexec);
        fds[i] = if (ret.isSuccess()) @intCast(ret.int().?) else {
            for (fds[0..i]) |fd| fdtbl.close(@intCast(fd)) catch unreachable;
            return ret;
        };
    }

    uaccess.copySliceToUser(i32, sv, &fds) catch {
        for (fds) |fd| fdtbl.close(@intCast(fd)) catch unreachable;
        return .err(.fault);
    };

    return .success(0);
}

// =============================================================
// connect

/// syscall: connect
pub fn sysConnect(fd: usize, addr: *const anyopaque, addrlen: u32) ReturnType {
    const file = getFile(fd) catch {
        return .err(.badf);
    };
    defer file.unref();

    const ep = getSockAddr(addr, addrlen) catch |err| {
        return mapSockAddrError(err);
    };

    SocketFs.connect(file, ep) catch |err| return switch (err) {
        fs.Error.NotSocket => .err(.inval),
        fs.Error.InvalidArgument => .err(.inval),
        fs.Error.ConnectionRefused => .err(.econnrefused),
        fs.Error.Interrupted => .err(.restartsys),
        fs.Error.AlreadyConnected,
        fs.Error.NotFound,
        fs.Error.NotDirectory,
        fs.Error.NoPermission,
        fs.Error.Loop,
        => helper.maperror(err),
        else => .err(.again),
    };

    return .success(0);
}

// =============================================================
// bind

/// syscall: bind
pub fn sysBind(fd: usize, addr: *const anyopaque, addrlen: u32) ReturnType {
    const file = getFile(fd) catch {
        return .err(.badf);
    };
    defer file.unref();

    const ep = getSockAddr(addr, addrlen) catch |err| {
        return mapSockAddrError(err);
    };

    SocketFs.bind(file, ep) catch |err| return switch (err) {
        fs.Error.NotSocket => .err(.inval),
        fs.Error.InvalidArgument => .err(.inval),
        fs.Error.AlreadyExists => .err(.addrinuse),
        fs.Error.NoDevice => .err(.nodev),
        fs.Error.Unsupported => .err(.opnotsupp),
        else => helper.maperror(err),
    };

    return .success(0);
}

// =============================================================
// listen

/// syscall: listen
pub fn sysListen(fd: usize, backlog: i32) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();

    if (file.getType() != .socket) {
        return .err(.notsock);
    }

    SocketFs.listen(
        file,
        @intCast(@max(backlog, 0)),
    ) catch |err| return switch (err) {
        fs.Error.Unsupported => .err(.opnotsupp),
        fs.Error.InvalidArgument => .err(.inval),
        fs.Error.OutOfMemory => .err(.nomem),
        else => .err(.addrinuse),
    };

    return .success(0);
}

// =============================================================
// accept

/// syscall: accept
pub fn sysAccept(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32) ReturnType {
    return accept(fd, addr, addrlen, .{});
}

/// syscall: accept4
pub fn sysAccept4(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32, flags: Accept4Flags) ReturnType {
    if (flags._0 != 0 or flags._12 != 0 or flags._20 != 0) {
        return .err(.inval);
    }

    return accept(fd, addr, addrlen, flags);
}

/// Common implementation of accept.
fn accept(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32, flags: Accept4Flags) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();

    // Accept the incoming connection.
    const conn = SocketFs.accept(file) catch |err| return switch (err) {
        fs.Error.NotSocket => .err(.notsock),
        fs.Error.WouldBlock => .err(.again),
        fs.Error.Interrupted => .err(.restartsys),
        fs.Error.Unsupported => .err(.opnotsupp),
        fs.Error.OutOfMemory => .err(.nomem),
        else => .err(.inval),
    };
    defer conn.unref();

    // Fill the peer address if requested.
    if (addr != null) {
        const peer = SocketFs.getEndpoint(conn, .remote) catch {
            return .err(.notconn);
        };
        putSockAddr(addr, addrlen, peer) catch {
            return .err(.fault);
        };
    }

    return installSocket(conn, flags.nonblock, flags.cloexec);
}

/// Flags for accept4.
const Accept4Flags = packed struct(u32) {
    /// Reserved.
    _0: u11 = 0,
    /// Non-blocking mode.
    nonblock: bool = false,
    /// Reserved.
    _12: u7 = 0,
    /// Close-on-exec mode.
    cloexec: bool = false,
    /// Reserved.
    _20: u12 = 0,
};

// =============================================================
// getsockname / getpeername

/// syscall: getsockname
pub fn sysGetSockName(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32) ReturnType {
    return getEndpoint(fd, addr, addrlen, .local);
}

/// syscall: getpeername
pub fn sysGetPeerName(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32) ReturnType {
    return getEndpoint(fd, addr, addrlen, .remote);
}

/// Common implementation of getsockname and getpeername.
fn getEndpoint(fd: usize, addr: ?*anyopaque, addrlen: ?*align(1) u32, host: SocketFs.Host) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();

    if (file.getType() != .socket) {
        return .err(.notsock);
    }
    if (addr == null or addrlen == null) {
        return .err(.fault);
    }

    const ep = SocketFs.getEndpoint(file, host) catch |err| return switch (err) {
        fs.Error.NotConnected => .err(.notconn),
        else => .err(.inval),
    };
    putSockAddr(addr, addrlen, ep) catch {
        return .err(.fault);
    };

    return .success(0);
}

// =============================================================
// sendto

/// syscall: sendto
pub fn sysSendTo(fd: usize, buf: [*]const u8, len: usize, _: i32, addr: ?*const anyopaque, addrlen: u32) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();

    const data = urd.mem.bin.alloc(u8, len) catch return .err(.nomem);
    defer urd.mem.bin.free(data);
    urd.uaccess.copyFromUser(
        data,
        buf,
    ) catch return .err(.fault);

    // If a destination is explicitly provided, use the address.
    const dest: ?SocketFs.Endpoint = if (addr) |sa|
        getSockAddr(sa, addrlen) catch |err| {
            return mapSockAddrError(err);
        }
    else
        null;

    const written = SocketFs.sendTo(file, data, dest) catch |err| {
        return mapSendError(err);
    };

    return .success(@bitCast(written));
}

/// Convert the error of sending data.
fn mapSendError(err: fs.Error) ReturnType {
    return switch (err) {
        fs.Error.WouldBlock => .err(.again),
        fs.Error.Interrupted => .err(.restartsys),
        fs.Error.BadAccess => .err(.badf),
        fs.Error.Unsupported => .err(.opnotsupp),
        fs.Error.BrokenPipe => .err(.pipe),
        fs.Error.InvalidArgument => .err(.inval),
        fs.Error.NotFound => .err(.nxio),
        fs.Error.NetworkDown => .err(.netdown),
        fs.Error.MessageTooLong => .err(.msgsize),
        fs.Error.OutOfMemory => .err(.nomem),
        fs.Error.NotConnected => .err(.notconn),
        fs.Error.NotSocket => .err(.notsock),
        else => .err(.again),
    };
}

// =============================================================
// recvfrom

/// syscall: recvfrom
pub fn sysRecvFrom(sockfd: usize, buf: [*]u8, len: usize, _: i32, addr: ?*anyopaque, addrlen: ?*align(1) u32) ReturnType {
    const file = getFile(sockfd) catch return .err(.badf);
    defer file.unref();
    if (!urd.uaccess.accessOk(@intFromPtr(buf), len)) return .err(.fault);

    const out = urd.mem.bin.alloc(u8, len) catch return .err(.nomem);
    defer urd.mem.bin.free(out);

    const result = SocketFs.recvFrom(file, out) catch |e| return switch (e) {
        fs.Error.WouldBlock => .err(.again),
        fs.Error.Interrupted => .err(.restartsys),
        fs.Error.BadAccess => .err(.badf),
        fs.Error.NotConnected => .err(.notconn),
        else => .err(.again),
    };
    urd.uaccess.copyToUser(
        buf,
        out[0..result.len],
    ) catch return .err(.fault);

    // Fill in the sender's address if requested.
    putSockAddr(addr, addrlen, result.from) catch {
        return .err(.fault);
    };
    return .success(@bitCast(result.len));
}

// =============================================================
// sendmsg / recvmsg

/// Vectorized I/O buffer.
const Iovec = extern struct {
    /// Starting address.
    base: [*]u8,
    /// Number of bytes to transfer.
    len: usize,

    pub fn slice(self: Iovec) []u8 {
        return self.base[0..self.len];
    }
};

/// Message header.
const MsgHdr = extern struct {
    name: ?*anyopaque,
    namelen: u32,
    iov: [*]const Iovec,
    iovlen: usize,
    control: ?*anyopaque,
    clen: usize,
    flags: MsgFlags,
};

/// Header of a control message, followed by its data.
const CmsgHdr = extern struct {
    /// Data byte count, including header.
    len: usize,
    /// Originating protocol.
    level: SockOptLevel,
    /// Protocol-specific type.
    type: ScmType,
};

/// Type of a socket-level control message.
const ScmType = enum(i32) {
    /// Array of file descriptors.
    rights = 1,

    _,
};

/// Flags of a message.
const MsgFlags = packed struct(u32) {
    /// Reserved.
    _0: u3 = 0,
    /// Some control data was discarded due to lack of space in the buffer.
    ctrunc: bool = false,
    /// Reserved.
    _4: u2 = 0,
    /// Do not block.
    dontwait: bool = false,
    /// Reserved.
    _7: u23 = 0,
    /// Set close-on-exec flag for the file descriptor received via a UNIX domain socket.
    cmsg_cloexec: bool = false,
    /// Reserved.
    _31: u1 = 0,
};

/// Maximum number of vector buffers in a message.
const max_iovlen = 1024;
/// Maximum size of the control data to send.
const max_control_len = 4096;
/// Maximum number of files passed by one message.
const max_passed_files = 253;

/// syscall: sendmsg
pub fn sysSendMsg(sockfd: usize, msg: *align(1) const MsgHdr, flags: MsgFlags) ReturnType {
    const file = getFile(sockfd) catch return .err(.badf);
    defer file.unref();
    if (file.getType() != .socket) {
        return .err(.notsock);
    }

    const kmsg = uaccess.getUser(
        MsgHdr,
        msg,
    ) catch return .err(.fault);
    if (kmsg.iovlen > max_iovlen) {
        return .err(.msgsize);
    }

    const iovs = urd.mem.bin.alloc(Iovec, kmsg.iovlen) catch {
        return .err(.nomem);
    };
    defer urd.mem.bin.free(iovs);
    uaccess.copySliceFromUser(
        Iovec,
        iovs,
        kmsg.iov,
    ) catch return .err(.fault);

    var total: usize = 0;
    for (iovs) |v| total +|= v.len;

    // Gather user buffers into a contiguous kernel buffer.
    const data = urd.mem.bin.alloc(u8, total) catch return .err(.nomem);
    defer urd.mem.bin.free(data);
    var off: usize = 0;
    for (iovs) |v| {
        uaccess.copyFromUser(data[off..][0..v.len], v.base) catch return .err(.fault);
        off += v.len;
    }

    const dest: ?SocketFs.Endpoint = if (kmsg.name != null and kmsg.namelen != 0)
        getSockAddr(kmsg.name.?, kmsg.namelen) catch |err| {
            return mapSockAddrError(err);
        }
    else
        null;

    var files = getFileRefs(kmsg) catch |err| return switch (err) {
        error.Fault => .err(.fault),
        error.InvalidArgument => .err(.inval),
        error.BadFileDescriptor => .err(.badf),
        error.NoBufferSpace => .err(.nobufs),
        error.OutOfMemory => .err(.nomem),
    };
    defer if (files) |r| r.deinit(urd.mem.bin);

    const written = SocketFs.sendMsg(
        file,
        data,
        dest,
        &files,
        flags.dontwait,
    ) catch |err| return mapSendError(err);

    return .success(@bitCast(written));
}

/// syscall: recvmsg
pub fn sysRecvMsg(sockfd: usize, msg: *align(1) MsgHdr, flags: MsgFlags) ReturnType {
    const file = getFile(sockfd) catch return .err(.badf);
    defer file.unref();
    if (file.getType() != .socket) {
        return .err(.notsock);
    }

    var kmsg = urd.uaccess.getUser(
        MsgHdr,
        msg,
    ) catch return .err(.fault);
    if (kmsg.iovlen > max_iovlen) {
        return .err(.msgsize);
    }

    const iovs = urd.mem.bin.alloc(Iovec, kmsg.iovlen) catch {
        return .err(.nomem);
    };
    defer urd.mem.bin.free(iovs);
    urd.uaccess.copySliceFromUser(
        Iovec,
        iovs,
        kmsg.iov,
    ) catch return .err(.fault);

    var total: usize = 0;
    for (iovs) |v| total +|= v.len;

    const buf = urd.mem.bin.alloc(u8, total) catch return .err(.nomem);
    defer urd.mem.bin.free(buf);

    const result = SocketFs.recvMsg(file, buf, flags.dontwait) catch |e| return switch (e) {
        fs.Error.WouldBlock => .err(.again),
        fs.Error.Interrupted => .err(.restartsys),
        fs.Error.BadAccess => .err(.badf),
        fs.Error.NotConnected => .err(.notconn),
        else => .err(.again),
    };
    defer if (result.files) |r| r.deinit(urd.mem.bin);

    // Scatter the received datagram across the caller's buffers.
    var off: usize = 0;
    for (iovs) |v| {
        const n = @min(v.len, result.len - off);
        if (n == 0) break;
        urd.uaccess.copyToUser(
            v.base,
            buf[off..][0..n],
        ) catch return .err(.fault);
        off += n;
    }

    // Fill in the sender's address if requested.
    if (kmsg.name) |addr| {
        const storage: SockAddrStorage = .from(result.from);
        const bytes = storage.slice();
        urd.uaccess.copyToUser(addr, bytes[0..@min(kmsg.namelen, bytes.len)]) catch {
            return .err(.fault);
        };
        kmsg.namelen = @intCast(bytes.len);
    }

    kmsg.flags = .{};

    // Fill in the control data with the received file descriptors.
    if (result.files) |files| {
        installFileRefs(
            &kmsg,
            files,
            flags.cmsg_cloexec,
        ) catch return .err(.fault);
    } else {
        kmsg.clen = 0;
    }

    urd.uaccess.putUser(
        MsgHdr,
        msg,
        kmsg,
    ) catch return .err(.fault);

    return .success(@bitCast(result.len));
}

/// Errors while reading the control data to send.
const ControlError = uaccess.Error || std.mem.Allocator.Error || error{
    /// Invalid argument.
    InvalidArgument,
    /// File descriptor is invalid.
    BadFileDescriptor,
    /// No available buffers to receive user control data.
    NoBufferSpace,
};

/// Get the files to pass from the control data of the message.
///
/// Returns null if there is no file to pass.
fn getFileRefs(msg: MsgHdr) ControlError!?SocketFs.FileRefs {
    const allocator = urd.mem.bin;
    const uaddr = msg.control orelse return null;
    if (msg.clen > max_control_len) {
        return error.NoBufferSpace;
    }

    const control = try allocator.alloc(u8, msg.clen);
    defer allocator.free(control);
    try uaccess.copyFromUser(control, uaddr);

    var files: std.ArrayList(*fs.File) = .empty;
    defer {
        for (files.items) |f| f.unref();
        files.deinit(allocator);
    }

    var rest: []const u8 = control;
    while (rest.len >= @sizeOf(CmsgHdr)) {
        const hdr = std.mem.bytesToValue(CmsgHdr, rest);
        if (hdr.len < @sizeOf(CmsgHdr) or hdr.len > rest.len) {
            return error.InvalidArgument;
        }

        if (hdr.level == .socket) {
            if (hdr.type != .rights) {
                return error.InvalidArgument;
            }

            const data = rest[@sizeOf(CmsgHdr)..hdr.len];
            const num = data.len / @sizeOf(i32);
            if (files.items.len + num > max_passed_files) {
                return error.InvalidArgument;
            }
            try files.ensureUnusedCapacity(allocator, num);

            for (0..num) |i| {
                const fd = std.mem.bytesToValue(i32, data[i * @sizeOf(i32) ..]);
                const passed = getFile(std.math.cast(usize, fd) orelse {
                    return error.BadFileDescriptor;
                }) catch {
                    return error.BadFileDescriptor;
                };
                files.appendAssumeCapacity(passed);
            }
        }

        const next_aligned = std.mem.alignForward(usize, hdr.len, @alignOf(CmsgHdr));
        rest = rest[@min(next_aligned, rest.len)..];
    }
    if (files.items.len == 0) {
        return null;
    }

    return .{ .list = try files.toOwnedSlice(allocator) };
}

/// Install the received files and write result in the control buffer of the message.
fn installFileRefs(msg: *MsgHdr, files: SocketFs.FileRefs, cloexec: bool) uaccess.Error!void {
    const capacity = if (msg.control != null and msg.clen > @sizeOf(CmsgHdr))
        (msg.clen - @sizeOf(CmsgHdr)) / @sizeOf(i32)
    else
        0;

    const fdtbl = sched.getCurrent().fs.fdtbl;
    var fds: [max_passed_files]i32 = undefined;
    var num: usize = 0;
    errdefer for (fds[0..num]) |fd| fdtbl.close(@intCast(fd)) catch {};

    // Install the received files in the current process's fdtable.
    for (files.list[0..@min(capacity, files.list.len)]) |f| {
        const fd = fdtbl.allocAt(0, f, .{
            .cloexec = cloexec,
        }) catch break;
        fds[num] = @intCast(fd);
        num += 1;
    }
    if (num < files.list.len) {
        msg.flags.ctrunc = true;
    }
    if (num == 0) {
        msg.clen = 0;
        return;
    }

    // Update control message.
    const hdr: CmsgHdr = .{
        .len = @sizeOf(CmsgHdr) + num * @sizeOf(i32),
        .level = .socket,
        .type = .rights,
    };
    const control: [*]u8 = @ptrCast(msg.control.?);
    try uaccess.copyToUser(control, std.mem.asBytes(&hdr));
    try uaccess.copyToUser(control + @sizeOf(CmsgHdr), std.mem.sliceAsBytes(fds[0..num]));

    const aligned_clen = std.mem.alignForward(usize, hdr.len, @alignOf(CmsgHdr));
    msg.clen = @min(aligned_clen, msg.clen);
}

// =============================================================
// shutdown

/// Specifies how a socket should be shut down.
const ShutdownHow = enum(i32) {
    /// Further receptions will be disallowed.
    receive = 0,
    /// Further transmissions will be disallowed.
    send = 1,
    /// Further receptions and transmissions will be disallowed.
    both = 2,

    _,
};

/// syscall: shutdown
pub fn sysShutdown(sockfd: usize, how: ShutdownHow) ReturnType {
    const file = getFile(sockfd) catch {
        return .err(.badf);
    };
    defer file.unref();

    const direction: SocketFs.ShutdownOption = switch (how) {
        .receive => .receive,
        .send => .send,
        .both => .both,
        _ => return .err(.inval),
    };
    SocketFs.shutdown(file, direction) catch |e| return switch (e) {
        fs.Error.NotSocket => .err(.notsock),
        fs.Error.NotConnected => .err(.notconn),
        fs.Error.Unsupported => .err(.opnotsupp),
        fs.Error.OutOfMemory => .err(.nomem),
        else => .err(.inval),
    };

    return .success(0);
}

// =============================================================
// setsockopt / getsockopt

/// Option level.
const SockOptLevel = enum(i32) {
    /// Common socket options.
    socket = 1,
    /// Options for IPv4 and IPv6 TCP sockets.
    tcp = 6,

    _,
};

/// Option name for common socket options.
const SocketOptName = enum(i32) {
    /// Allow reuse of local addresses.
    reuseaddr = 2,
    /// Get the last socket error.
    socket_error = 4,
    /// Datagram sockets are allowed to send packets to a broadcast address.
    broadcast = 6,
    /// Total per-socket buffer space reserved for sends.
    sndbuf = 7,
    /// Total per-socket buffer space reserved for receives.
    rcvbuf = 8,
    /// Enables keep-alive for a socket connection.
    keepalive = 9,
    /// Get the credential of the peer process connected to this socket.
    peercred = 17,
    /// Bind this socket to a particular device.
    bindtodevice = 25,

    _,
};

/// Option name for TCP socket options.
const TcpOptName = enum(i32) {
    /// Enables or disables the Nagle algorithm for TCP sockets.
    nodelay = 1,
    /// Gets or sets the number of seconds a TCP connection will remain idle before keep-alive probes are sent.
    keepidle = 4,
    /// Gets or sets the number of seconds the connection will wait for a keepalive response before sending another keepalive probe.
    keepintvl = 5,
    /// Gets or sets the number of TCP keep-alive probes that will be sent before the connection is terminated.
    keepcnt = 6,

    _,
};

/// syscall: setsockopt
pub fn sysSetSockOpt(fd: usize, level: SockOptLevel, optname: i32, optval: ?*const anyopaque, optlen: u32) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();
    if (file.getType() != .socket) return .err(.inval);

    return switch (level) {
        .socket => switch (@as(SocketOptName, @fromBackingInt(@intCast(optname)))) {
            .reuseaddr,
            .sndbuf,
            .rcvbuf,
            .keepalive,
            .broadcast,
            => .success(0),
            .bindtodevice,
            => bindToDevice(optval, optlen),

            else => .err(.noprotoopt),
        },
        .tcp => switch (@as(TcpOptName, @fromBackingInt(@intCast(optname)))) {
            .nodelay,
            .keepidle,
            .keepintvl,
            .keepcnt,
            => .success(0),

            else => .err(.noprotoopt),
        },
        else => .err(.noprotoopt),
    };
}

/// Set SO_BINDTODEVICE option.
///
/// The interface is only validated, and the binding is not recorded.
fn bindToDevice(optval: ?*const anyopaque, optlen: u32) ReturnType {
    var name: [urd.net.Device.max_name_len]u8 = @splat(0);
    const len = @min(optlen, name.len - 1);
    if (len != 0) {
        const uptr = optval orelse {
            return .err(.fault);
        };
        uaccess.copyFromUser(name[0..len], uptr) catch {
            return .err(.fault);
        };
    }

    // An empty name removes the binding.
    const ifname = std.mem.sliceTo(&name, 0);
    if (ifname.len != 0 and net.findByName(ifname) == null) {
        return .err(.nodev);
    }

    return .success(0);
}

/// syscall: getsockopt
pub fn sysGetSockOpt(fd: usize, level: SockOptLevel, optname: i32, optval: ?*align(1) anyopaque, optlen: ?*u32) ReturnType {
    const file = getFile(fd) catch return .err(.badf);
    defer file.unref();
    if (file.getType() != .socket) return .err(.inval);

    switch (level) {
        .socket => switch (@as(SocketOptName, @fromBackingInt(@intCast(optname)))) {
            .socket_error => {
                const valp = optval orelse return .err(.inval);
                const lenp = optlen orelse return .err(.inval);

                const len = urd.uaccess.getUser(
                    u32,
                    lenp,
                ) catch return .err(.fault);
                if (len < @sizeOf(i32)) return .err(.inval);

                urd.uaccess.putUser(
                    i32,
                    valp,
                    0,
                ) catch return .err(.fault);
                urd.uaccess.putUser(
                    u32,
                    lenp,
                    @sizeOf(i32),
                ) catch return .err(.fault);

                return .success(0);
            },
            .peercred => {
                const cred = SocketFs.getPeerCred(file) catch {
                    return .err(.noprotoopt);
                };
                const ucred = Ucred{
                    .pid = @intCast(cred.pid),
                    .uid = cred.uid,
                    .gid = cred.gid,
                };

                const lenp = optlen orelse return .err(.fault);
                const len = uaccess.getUser(
                    i32,
                    lenp,
                ) catch return .err(.fault);
                if (len < 0) return .err(.inval);

                const n = @min(@as(usize, @intCast(len)), @sizeOf(Ucred));
                if (n != 0) {
                    const valp = optval orelse return .err(.fault);
                    uaccess.copyToUser(
                        valp,
                        std.mem.asBytes(&ucred)[0..n],
                    ) catch return .err(.fault);
                }
                uaccess.putUser(
                    u32,
                    lenp,
                    @intCast(n),
                ) catch return .err(.fault);

                return .success(0);
            },
            else => {
                return .err(.noprotoopt);
            },
        },
        else => return .err(.noprotoopt),
    }
}

// =============================================================
// ioctl

/// ioctl on a socket file.
pub fn ioctl(_: *fs.File, request: u64, arg: usize) ReturnType {
    const req: SioReq = @fromBackingInt(@truncate(request));
    return switch (req) {
        // Enumeration.
        .gifconf,
        => ifConf(arg),

        // Set-family.
        .sifflags,
        .sifaddr,
        .sifbrdaddr,
        .sifnetmask,
        => ifSet(req, arg),

        // Get-family.
        .gifname,
        .gifflags,
        .gifaddr,
        .gifbrdaddr,
        .gifnetmask,
        .gifmtu,
        .gifhwaddr,
        .gifindex,
        => ifGet(req, arg),

        // Route modification.
        .addrt,
        .delrt,
        => rtModify(req, arg),

        // Not implemented, or not supported.
        _ => .err(.notty),
    };
}

/// Get information of the single network interface.
fn ifGet(req: SioReq, arg: usize) ReturnType {
    var ifr = uaccess.getUser(IfReq, arg) catch {
        return .err(.fault);
    };

    // Find the target device by its index or its name.
    const dev = outer: {
        const dev = if (req == .gifname)
            findByIndex(ifr.data.ifindex)
        else blk: {
            ifr.name[ifr.name.len - 1] = 0;
            break :blk urd.net.findByName(std.mem.sliceTo(&ifr.name, 0));
        };
        break :outer dev orelse return .err(.nodev);
    };

    // Process the request.
    switch (req) {
        .gifname => ifr.name = dev.name,
        .gifindex => ifr.data.ifindex = @intCast(dev.index),
        .gifmtu => ifr.data.mtu = dev.mtu,
        .gifflags => ifr.data.flags = .{
            .up = dev.flags.up,
            .broadcast = dev.dev_type == .ether,
            .loopback = dev.dev_type == .loopback,
            .running = dev.flags.up,
        },
        .gifhwaddr => {
            var hwaddr: IfReq.HwAddr = .{
                .family = .from(dev.dev_type),
            };
            const addr = dev.getAddr();
            const len = @min(addr.len, hwaddr.data.len);
            @memcpy(hwaddr.data[0..len], addr[0..len]);
            ifr.data.hwaddr = hwaddr;
        },
        .gifaddr, .gifnetmask, .gifbrdaddr => {
            const ipif = getIpInterface(dev) orelse {
                return .err(.addrnotavail);
            };
            const addr: urd.net.ip.IpAddr = switch (req) {
                .gifaddr => ipif.unicast,
                .gifnetmask => ipif.netmask,
                .gifbrdaddr => if (dev.dev_type == .loopback) .any else ipif.broadcast,
                else => unreachable,
            };
            ifr.data.addr = .fromIpv4(addr);
        },
        else => unreachable,
    }

    uaccess.putUser(IfReq, arg, ifr) catch {
        return .err(.fault);
    };

    return .success(0);
}

/// Set configuration of the single network interface.
fn ifSet(req: SioReq, arg: usize) ReturnType {
    if (!isPrivileged()) {
        return .err(.perm);
    }

    var ifr = uaccess.getUser(IfReq, arg) catch {
        return .err(.fault);
    };
    ifr.name[ifr.name.len - 1] = 0;

    // Find the target device by its name.
    const dev = net.findByName(std.mem.sliceTo(&ifr.name, 0)) orelse {
        return .err(.nodev);
    };

    // Set flags. Only limited fields are supported for now.
    if (req == .sifflags) {
        dev.setState(ifr.data.flags.up);
        return .success(0);
    }

    // Address-family requests.
    if (ifr.data.addr.general.family != .inet) {
        return .err(.inval);
    }
    const iface = dev.findInterface(.ipv4) orelse {
        return .err(.addrnotavail);
    };
    const ipif = net.ip.Interface.downcast(iface);

    const addr: IpAddr = .from(&ifr.data.addr.ipv4.addr);
    const result: net.Error!void = switch (req) {
        .sifaddr => ipif.setAddr(addr),
        .sifnetmask => ipif.setNetmask(addr),
        .sifbrdaddr => ipif.setBroadcast(addr),
        else => unreachable,
    };
    result catch |err| return mapError(err);

    return .success(0);
}

/// Add or delete a routing table entry.
fn rtModify(req: SioReq, arg: usize) ReturnType {
    if (!isPrivileged()) {
        return .err(.perm);
    }

    const rt = uaccess.getUser(RtEntry, arg) catch {
        return .err(.fault);
    };
    if (rt.dst.general.family != .inet) {
        return .err(.eafnosupport);
    }

    // Parse network, netmask, and gateway given by user.
    const network: IpAddr = .from(&rt.dst.ipv4.addr);
    const netmask: IpAddr = if (rt.flags.host)
        .limited_broadcast
    else if (rt.genmask.general.family == .inet)
        .from(&rt.genmask.ipv4.addr)
    else if (@backingInt(rt.genmask.general.family) == 0 and
        IpAddr.from(&rt.genmask.ipv4.addr).eql(.any))
        .any // default gateway
    else
        return .err(.eafnosupport);

    if (!netmask.isValidNetmask() or !network.subnet(netmask).eql(network)) {
        return .err(.inval);
    }

    const gateway: IpAddr = if (rt.gateway.general.family == .inet)
        .from(&rt.gateway.ipv4.addr)
    else
        .any;
    const has_gateway = !gateway.eql(.any);

    // Select the interface.
    const ipif: ?*net.ip.Interface = blk: {
        // Select by the given device name.
        if (rt.dev != 0) {
            var buf: [ifname_size]u8 = undefined;
            const name = uaccess.copyString(&buf, rt.dev) catch {
                return .err(.fault);
            };
            const dev = net.findByName(name) orelse {
                return .err(.nodev);
            };
            const iface = dev.findInterface(.ipv4) orelse {
                return .err(.nodev);
            };
            break :blk net.ip.Interface.downcast(iface);
        }

        // Selection of interface is not mandatory for deletion.
        if (req == .delrt) break :blk null;

        // Use the interface bound to the gateway.
        if (!has_gateway) {
            return .err(.nodev);
        }
        break :blk net.ip.ifaceLookup(gateway) orelse return .err(.netunreach);
    };

    switch (req) {
        .addrt => {
            // The gateway must be directly reachable from the interface.
            const iface = ipif.?;
            const gw_subnet = gateway.subnet(iface.netmask);
            const iface_subnet = iface.unicast.subnet(iface.netmask);
            if (has_gateway and
                (iface.unicast.eql(.any) or !gw_subnet.eql(iface_subnet)))
            {
                return .err(.netunreach);
            }

            net.ip.routeAdd(
                network,
                netmask,
                gateway,
                &iface.base,
            ) catch |err| return mapError(err);
        },

        .delrt => net.ip.routeDelete(
            network,
            netmask,
            if (has_gateway) gateway else null,
            if (ipif) |i| &i.base else null,
        ) catch |err| return mapError(err),

        else => unreachable,
    }

    return .success(0);
}

/// List the IPv4 network interfaces.
fn ifConf(arg: usize) ReturnType {
    var conf = uaccess.getUser(IfConf, arg) catch {
        return .err(.fault);
    };
    if (conf.buf != 0 and conf.len < 0) {
        return .err(.inval);
    }

    var entries: [max_ifconf_entries]net.AddrEntry = undefined;
    const total = net.listIpv4Addrs(&entries);

    if (conf.buf == 0) {
        // Only the required length to receive all interfaces is reported.
        conf.len = @intCast(total * @sizeOf(IfReq));
    } else {
        // Fill the buffer with the interface entries.
        const num: usize = @min(total, entries.len, @as(usize, @intCast(conf.len)) / @sizeOf(IfReq));
        for (entries[0..num], 0..) |entry, i| {
            const ifr: IfReq = .{
                .name = entry.name,
                .data = .{ .addr = .fromIpv4(entry.addr) },
            };
            uaccess.putUser(IfReq, conf.buf +| i * @sizeOf(IfReq), ifr) catch {
                return .err(.fault);
            };
        }
        conf.len = @intCast(num * @sizeOf(IfReq));
    }

    uaccess.putUser(IfConf, arg, conf) catch {
        return .err(.fault);
    };

    return .success(0);
}

/// Check if the current process is allowed to change the network configuration.
fn isPrivileged() bool {
    return sched.getCurrent().group.getCredential().isPrivileged();
}

/// Get the IPv4 interface of the device.
///
/// Returns null if the device has no IPv4 interface to which unicast address is assigned.
fn getIpInterface(dev: *const net.Device) ?*net.ip.Interface {
    const iface = dev.findInterface(.ipv4) orelse return null;
    const ipif = net.ip.Interface.downcast(iface);
    return if (ipif.unicast.eql(.any)) null else ipif;
}

/// Find the network device by its index.
fn findByIndex(index: i32) ?*net.Device {
    return net.findByIndex(std.math.cast(usize, index) orelse return null);
}

/// Convert the network error to the return value of syscalls.
fn mapError(err: net.Error) ReturnType {
    return .err(switch (err) {
        error.InvalidAddress => .inval,
        error.OutOfMemory => .nomem,
        error.Duplicated => .exist,
        error.NotFound => .srch,
        else => .io,
    });
}

/// Socket I/O control request type.
const SioReq = enum(u32) {
    /// Add a routing table entry.
    addrt = 0x890B,
    /// Delete a routing table entry.
    delrt = 0x890C,
    /// Get the interface name of the index.
    gifname = 0x8910,
    /// Get the list of interface addresses.
    gifconf = 0x8912,
    /// Get the active flag word of the device.
    gifflags = 0x8913,
    /// Set the active flag word of the device.
    sifflags = 0x8914,
    /// Get the address of the device.
    gifaddr = 0x8915,
    /// Set the address of the device.
    sifaddr = 0x8916,
    /// Get the broadcast address for a device.
    gifbrdaddr = 0x8919,
    /// Set the broadcast address for a device.
    sifbrdaddr = 0x891A,
    /// Get the network mask for a device.
    gifnetmask = 0x891B,
    /// Set the network mask for a device.
    sifnetmask = 0x891C,
    /// Get the MTU of a device.
    gifmtu = 0x8921,
    /// Get the hardware address of a device.
    gifhwaddr = 0x8927,
    /// Retrieve the interface index of the interface.
    gifindex = 0x8933,

    _,
};

/// POSIX compliant `struct ifreq`
const IfReq = extern struct {
    /// Interface name.
    name: [ifname_size]u8,
    /// Request-specific data.
    data: extern union {
        /// Socket address.
        addr: SockAddr,
        /// HW address.
        hwaddr: HwAddr,
        /// Flags.
        flags: Flags,
        /// Interface index.
        ifindex: i32,
        /// MTU.
        mtu: i32,

        /// Defines the size of the union.
        __size: [24]u8,
    },

    /// Hardware address.
    const HwAddr = extern struct {
        /// Hardware type.
        family: HwType,
        /// Hardware address.
        data: [14]u8 = @splat(0),
    };

    /// ARP protocol hardware ID.
    const HwType = enum(u16) {
        /// Ethernet 10Mbps.
        ether = 1,
        /// Loopback device.
        loopback = 772,

        _,

        fn from(dev_type: net.Device.Type) HwType {
            return switch (dev_type) {
                .ether => .ether,
                .loopback => .loopback,
            };
        }
    };

    /// Interface flags.
    const Flags = packed struct(u16) {
        /// Interface is up.
        up: bool = false,
        /// Broadcast address valid.
        broadcast: bool = false,
        /// Turn on debugging.
        debug: bool = false,
        /// Is a loopback net.
        loopback: bool = false,
        /// Interface has P2P link.
        p2p: bool = false,
        /// Avoid use of trailers.
        no_trailers: bool = false,
        /// Interface RFC2863 OPER_UP.
        running: bool = false,
        /// No ARP protocol.
        noarp: bool = false,
        /// Receive all packets.
        promisc: bool = false,
        /// Receive all multicast packets.
        allmulti: bool = false,
        /// Master of a load balancer.
        master: bool = false,
        /// Slave of a load balancer.
        slave: bool = false,
        /// Supports multicast.
        multicast: bool = false,
        /// Can set media type.
        portsel: bool = false,
        /// Auto media select active.
        automedia: bool = false,
        /// Dialup device with changing addresses.
        dynamic: bool = false,
    };
};

/// Linux compliant `struct rtentry`
const RtEntry = extern struct {
    /// Padding.
    _pad1: usize,
    /// Destination network.
    dst: SockAddr,
    /// Gateway address.
    gateway: SockAddr,
    /// Netmask of the destination.
    genmask: SockAddr,
    /// Route flags.
    flags: Flags,
    /// Padding.
    _pad2: i16,
    /// Padding.
    _pad3: usize,
    /// Padding.
    _pad4: usize,
    /// Route metric.
    metric: i16,
    /// User address of the NULL-terminated name of the interface.
    dev: usize,
    /// MTU of the route.
    mtu: usize,
    /// TCP window clamping of the route.
    window: usize,
    /// Initial RTT.
    irtt: u16,

    /// Route flags.
    const Flags = packed struct(u16) {
        /// Route is usable.
        up: bool,
        /// Destination is a gateway.
        gateway: bool,
        /// Host entry.
        host: bool,
        /// Reserved.
        _3: u13,
    };
};

/// Maximum number of the interfaces reported by SIOCGIFCONF at once.
const max_ifconf_entries = 8;

/// POSIX compliant `struct ifconf`
const IfConf = extern struct {
    /// Size of the buffer in bytes.
    len: i32,
    /// User address.
    buf: usize,
};

// =============================================================
// POSIX compliant types
// =============================================================

/// Maximum size of the interface name, including NULL terminator.
const ifname_size = 16;

/// Peer credential returned by SO_PEERCRED.
const Ucred = extern struct {
    /// Process ID.
    pid: i32,
    /// User ID.
    uid: u32,
    /// Group ID.
    gid: u32,
};

/// Address family.
const AddressFamily = enum(u16) {
    /// Local communication.
    unix = 1,
    /// IP protocol family.
    inet = 2,
    /// Low-level packet interface.
    packet = 17,

    _,
};

/// IP protocol number.
const IpProtocol = enum(i32) {
    /// Transmission Control Protocol.
    tcp = 6,
    /// User Datagram Protocol.
    udp = 17,
    /// Raw IP packet.
    raw = 255,

    _,
};

/// Socket type.
///
/// Serves to identify communication semantics and behavior of the socket.
const SockType = packed struct(u32) {
    /// Socket kind.
    kind: Kind,
    /// Non-blocking mode.
    nonblock: bool = false,
    /// Reserved.
    _12: u7 = 0,
    /// Close-on-exec mode.
    cloexec: bool = false,
    /// Reserved.
    _20: u12 = 0,

    /// Sequenced byte stream.
    const Kind = enum(u11) {
        stream = 1,
        dgram = 2,
        raw = 3,

        _,
    };
};

/// Address data.
const SockAddr = extern union {
    /// Opaqueue address data.
    general: extern struct {
        /// Address family.
        family: AddressFamily,
    },

    /// IPv4 address data.
    ipv4: extern struct {
        /// Address family.
        family: AddressFamily = .inet,
        /// Port number in network byte order.
        port: u16,
        /// IPv4 address in network byte order.
        addr: [4]u8,
        /// Reserved.
        zero: [8]u8 = @splat(0),
    },

    /// Construct a socket address from an IPv4 address.
    pub fn fromIpv4(addr: net.ip.IpAddr) SockAddr {
        return .{ .ipv4 = .{
            .port = 0,
            .addr = addr.toBytes(),
        } };
    }
};

/// Link-layer socket address.
const SockAddrLink = extern struct {
    /// Address family.
    family: AddressFamily = .packet,
    /// Physical-layer protocol in network byte order.
    protocol: u16,
    /// Interface index.
    ifindex: i32,
    /// ARP hardware type.
    hatype: IfReq.HwType,
    /// Packet type.
    pkttype: PacketType,
    /// Length of the address.
    halen: u8,
    /// Physical-layer address.
    addr: [8]u8,

    /// Packet type.
    const PacketType = enum(u8) {
        /// Destined to this host.
        host = 0,
        /// Broadcast to all hosts.
        broadcast = 1,

        _,
    };

    /// Convert the link-layer address to kernel representation.
    fn to(self: SockAddrLink) net.packet.Address {
        var addr: net.packet.Address = .{
            .ifindex = std.math.cast(usize, self.ifindex) orelse std.math.maxInt(usize),
            .protocol = @fromBackingInt(net.util.fromNetEndian(self.protocol)),
            .hwaddr_len = @min(self.halen, self.addr.len),
        };
        @memcpy(addr.hwaddr[0..addr.hwaddr_len], self.addr[0..addr.hwaddr_len]);
        return addr;
    }

    /// Convert the link-layer address from kernel representation.
    fn from(addr: net.packet.Address) SockAddrLink {
        var sll: SockAddrLink = .{
            .protocol = net.util.toNetEndian(@backingInt(addr.protocol)),
            .ifindex = @intCast(addr.ifindex),
            .hatype = if (addr.dev_type) |t|
                .from(t)
            else
                @fromBackingInt(0),
            .pkttype = switch (addr.pkttype) {
                .host => .host,
                .broadcast => .broadcast,
            },
            .halen = 0, // filled later
            .addr = @splat(0), // filled later
        };
        sll.halen = @intCast(@min(addr.hwaddr_len, sll.addr.len));
        @memcpy(sll.addr[0..sll.halen], addr.hwaddr[0..sll.halen]);
        return sll;
    }
};

/// Unix domain socket address.
const SockAddrUnix = extern struct {
    /// Address family.
    family: AddressFamily = .unix,
    /// Path of the socket.
    path: [path_max]u8 = @splat(0),

    /// Maximum length of the path.
    const path_max = 108;

    comptime {
        std.debug.assert(path_max == SocketFs.Endpoint.Unix.path_max);
    }
};

/// Socket address of any family.
const SockAddrStorage = struct {
    /// Address data.
    buf: [storage_max]u8 = undefined,
    /// Valid length of data in the buffer.
    len: usize,

    const storage_max = @max(@sizeOf(SockAddr), @sizeOf(SockAddrLink), @sizeOf(SockAddrUnix));

    /// Construct a socket address storage from any endpoint.
    fn from(ep: SocketFs.Endpoint) SockAddrStorage {
        var self: SockAddrStorage = .{ .len = 0 };
        switch (ep) {
            .inet => |inet| self.set(SockAddr{ .ipv4 = .{
                .port = net.util.toNetEndian(inet.port),
                .addr = inet.addr.toBytes(),
            } }),
            .packet => |addr| {
                self.set(SockAddrLink.from(addr));
            },
            .unix => |unix| {
                var sa = SockAddrUnix{};
                @memcpy(sa.path[0..unix.len], unix.path());
                self.set(sa);

                const path_off = @offsetOf(SockAddrUnix, "path");
                self.len = path_off + if (unix.len == 0) 0 else @min(unix.len + 1, sa.path.len);
            },
        }
        return self;
    }

    fn set(self: *SockAddrStorage, sa: anytype) void {
        const bytes = std.mem.asBytes(&sa);
        @memcpy(self.buf[0..bytes.len], bytes);
        self.len = bytes.len;
    }

    fn slice(self: *const SockAddrStorage) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Errors when reading a socket address from the user.
const SockAddrError = uaccess.Error || error{InvalidArgument};

/// Read the socket address of `addrlen` bytes from the user address.
fn getSockAddr(uaddr: *const anyopaque, addrlen: u32) SockAddrError!SocketFs.Endpoint {
    if (addrlen < @sizeOf(AddressFamily)) {
        return error.InvalidArgument;
    }

    switch (try uaccess.getUser(AddressFamily, uaddr)) {
        .inet => {
            if (addrlen < @sizeOf(SockAddr)) {
                return error.InvalidArgument;
            }
            const sa = try uaccess.getUser(SockAddr, uaddr);
            return .{ .inet = .{
                .addr = .from(&sa.ipv4.addr),
                .port = net.util.fromNetEndian(sa.ipv4.port),
            } };
        },
        .packet => {
            if (addrlen < @sizeOf(SockAddrLink)) {
                return error.InvalidArgument;
            }
            const sll = try uaccess.getUser(SockAddrLink, uaddr);
            return .{ .packet = sll.to() };
        },
        .unix => {
            const path_off = @offsetOf(SockAddrUnix, "path");
            if (addrlen > @sizeOf(SockAddrUnix)) {
                return error.InvalidArgument;
            }

            var buf: [SockAddrUnix.path_max]u8 = undefined;
            const len = addrlen - path_off;
            try uaccess.copyFromUser(buf[0..len], @as([*]const u8, @ptrCast(uaddr)) + path_off);

            // TODO: abstract namespace is not supported.
            if (len != 0 and buf[0] == 0) {
                return error.InvalidArgument;
            }

            const path = std.mem.sliceTo(buf[0..len], 0);
            const unix = SocketFs.Endpoint.Unix.init(path) catch unreachable;
            return .{ .unix = unix };
        },
        _ => return error.InvalidArgument,
    }
}

/// Write the endpoint information to the user buffer.
///
/// The address is truncated to the capacity `addrlen`,
/// and `addrlen` is updated to the actual size of the address.
fn putSockAddr(addr: ?*anyopaque, addrlen: ?*align(1) u32, ep: SocketFs.Endpoint) uaccess.Error!void {
    const sa = addr orelse return;
    const lenp = addrlen orelse return error.Fault;

    const cap = try uaccess.getUser(u32, lenp);
    const storage: SockAddrStorage = .from(ep);
    const bytes = storage.slice();
    try uaccess.copyToUser(sa, bytes[0..@min(cap, bytes.len)]);
    try uaccess.putUser(u32, lenp, @intCast(bytes.len));
}

/// Convert the error of reading a socket address.
fn mapSockAddrError(err: SockAddrError) ReturnType {
    return switch (err) {
        error.Fault => .err(.fault),
        error.InvalidArgument => .err(.inval),
    };
}

// =============================================================
// Internal
// =============================================================

/// Get a file from the given file descriptor.
///
/// Caller owns the reference to the returned file.
fn getFile(fd: usize) error{BadFileDescriptor}!*fs.File {
    const cur = sched.getCurrent();
    const file = cur.fs.fdtbl.get(fd) catch return error.BadFileDescriptor;
    return file orelse error.BadFileDescriptor;
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const urd = @import("urthr");
const uaccess = urd.uaccess;
const fs = urd.fs;
const net = urd.net;
const SocketFs = fs.SocketFs;
const sched = urd.sched;
const ReturnType = urd.syscall.ReturnType;
const IpAddr = urd.net.ip.IpAddr;
const helper = @import("fs/helper.zig");
