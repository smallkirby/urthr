//! TCP: Transmission Control Protocol
//!
//! ref. https://datatracker.ietf.org/doc/html/rfc793

pub const vtable = net.ip.Protocol.Vtable{
    .input = inputImpl,
};

/// Handle an incoming TCP packet.
fn inputImpl(
    iphdr: net.ip.HeaderReader,
    iface: *const net.ip.Interface,
    data: []const u8,
) net.Error!void {
    if (data.len < @sizeOf(Header)) {
        log.warn("Too small TCP packet: {d}", .{data.len});
        return net.Error.InvalidPacket;
    }

    // Validate checksum.
    {
        var pseudo_data = std.mem.zeroInit(PseudoHeader, .{});
        const pseudo = net.util.WireWriter(PseudoHeader).new(&pseudo_data);

        pseudo.write(.src, iphdr.read(.src_addr));
        pseudo.write(.dst, iphdr.read(.dest_addr));
        pseudo.write(.zero, 0);
        pseudo.write(.protocol, .tcp);
        pseudo.write(.length, @intCast(data.len));

        const pseudo_sum = net.util.calcChecksum(std.mem.asBytes(&pseudo_data));
        if (net.util.calcChecksumFrom(data, ~pseudo_sum) != 0) {
            log.warn("Invalid TCP checksum", .{});
            return net.Error.InvalidPacket;
        }
    }

    const hdr = net.util.WireReader(Header).new(data);
    const local = Endpoint{
        .ip = iphdr.read(.dest_addr),
        .port = hdr.read(.dst),
    };
    const remote = Endpoint{
        .ip = iphdr.read(.src_addr),
        .port = hdr.read(.src),
    };

    // Validate source and destination IP address.
    if (local.ip.eql(.limited_broadcast) or
        local.ip.eql(iface.broadcast) or
        remote.ip.eql(.limited_broadcast) or
        remote.ip.eql(iface.broadcast))
    {
        // Broadcast is not supported.
        return;
    }

    print(data, trace);

    // Parse segment variables.
    const flags: Flags = hdr.read(.flags);
    var seg = Seg{
        .seq = hdr.read(.seq),
        .ack = hdr.read(.ack),
        .wnd = hdr.read(.window),
        .len = data.len - ((hdr.read(.offset) >> 4) * 4),
    };
    // SYN and FIN flags consume one sequence number.
    if (flags.syn) seg.len += 1;
    if (flags.fin) seg.len += 1;

    // Find a socket matching the endpoints.
    const sock = sock_table.select(local, remote) orelse {
        trace("No matching socket found for {f}:{d} -> {f}:{d}", .{ local.ip, local.port, remote.ip, remote.port });

        if (flags.rst) {
            // Ignore RST segments that do not match any socket.
            return;
        }
        if (flags.ack) {
            return outputSegment(
                local,
                remote,
                seg.ack,
                0,
                0,
                .reset,
                &.{},
            );
        } else {
            return outputSegment(
                local,
                remote,
                0,
                seg.seq + @as(u32, @intCast(seg.len)),
                0,
                .reset_ack,
                &.{},
            );
        }
    };
    defer sock_table.put(sock);

    var wakeup = false; // wake up the socket at end
    var notify: ?*Socket = null; // listener socket to be woken up at end
    sock.lock();
    defer {
        if (wakeup and sock.state != .free) {
            sock.wake();
        }
        sock.unlock();

        if (notify) |listener| {
            defer sock_table.put(listener);
            listener.lock(); // to prevent lost wakeup for accept()
            defer listener.unlock();
            if (listener.state == .listen) listener.wake();
        }
    }

    // The socket might have been released while waiting for the lock.
    if (sock.state == .free) {
        return;
    }

    // Handle the listening socket for a new connection request.
    switch (sock.state) {
        .listen => {
            if (flags.rst) {
                return;
            }
            if (flags.ack) {
                return outputSegment(
                    local,
                    remote,
                    seg.ack,
                    0,
                    0,
                    .reset,
                    &.{},
                );
            }
            if (flags.syn) {
                // Drop the request if the accept queue is full.
                if (sock_table.countUnaccepted(sock) >= sock.qlen) {
                    return;
                }
                // Drop the request if no child socket can be allocated.
                const child = sock_table.allocate() catch {
                    return;
                };
                sock_table.hold(child);
                defer sock_table.put(child);
                child.lock();
                defer child.unlock();

                // Spawn a new child socket for the incoming connection.
                child.listener = sock;
                child.local = local;
                child.remote = remote;
                child.mss = iface.base.device.?.mtu - @sizeOf(net.ip.Header) - @sizeOf(Header);
                child.rcv = .{
                    .wnd = @intCast(child.buf.len),
                    .nxt = seg.seq + 1,
                };
                child.irs = seg.seq;
                child.iss = rng().int(u32);

                output(child, .sync_ack, &.{}) catch {
                    sock_table.release(child);
                    return;
                };

                child.snd.nxt = child.iss + 1; // +1 for SYN
                child.snd.una = child.iss;
                child.update(.syn_received);
                return;
            }
            // Ignore.
            return;
        },

        .syn_sent => {
            var valid_ack = false;

            if (flags.ack) {
                // Drop a segment with invalid ACK number.
                if (seg.ack <= sock.iss or seg.ack > sock.snd.nxt) {
                    // Never answer a reset with a reset.
                    if (flags.rst) {
                        return;
                    }

                    return outputSegment(
                        local,
                        remote,
                        seg.ack,
                        0,
                        0,
                        .reset,
                        &.{},
                    );
                }
                if (sock.snd.una <= seg.ack and seg.ack <= sock.snd.nxt) {
                    valid_ack = true;
                }
            }

            if (flags.rst) {
                // The connection request is refused.
                if (valid_ack) {
                    sock.rtpurge(); // stop retransmitting the SYN
                    sock.update(.closed);
                    wakeup = true; // wake up any waiters
                }
                return;
            }

            if (flags.syn) {
                sock.rcv.nxt = seg.seq + 1;
                sock.irs = seg.seq;

                if (valid_ack) {
                    sock.snd.una = seg.ack;
                    sock.rtclean();
                }
                if (sock.snd.una > sock.iss) {
                    sock.update(.established);
                    try output(sock, .ackn, &.{});
                    sock.snd.wnd = seg.wnd;
                    sock.snd.wl1 = seg.seq;
                    sock.snd.wl2 = seg.ack;
                    wakeup = true;
                    return;
                }
            }

            return; // drop
        },

        .time_wait => {
            // Re-acknowledge a retransmitted FIN and restart the timer.
            if (flags.fin) {
                try output(sock, .ackn, &.{});
                sock.shutdown_since = urd.time.getMonotonic();
            }
            return;
        },

        else => {},
    }

    // Check the segment is acceptable according to the RCV.WND and RCV.NXT variables.
    switch (sock.state) {
        .syn_received, .established, .close_wait, .last_ack, .fin_wait1, .fin_wait2, .closing => {
            const acceptable = if (seg.len == 0)
                (sock.rcv.wnd == 0 and seg.seq == sock.rcv.nxt) or
                    (sock.rcv.nxt == seg.seq and seg.seq < sock.rcv.nxt + sock.rcv.wnd)
            else
                sock.rcv.wnd != 0 and
                    ((sock.rcv.nxt <= seg.seq and seg.seq < sock.rcv.nxt + sock.rcv.wnd) or
                        (sock.rcv.nxt <= seg.seq + seg.len - 1 and seg.seq + seg.len - 1 < sock.rcv.nxt + sock.rcv.wnd));

            if (!acceptable) {
                if (!flags.rst and seg.len != 0) {
                    try output(sock, .ackn, &.{});
                }
                return;
            }
        },

        else => {},
    }

    // Check the RST bit before the ACK field.
    if (flags.rst) {
        sock.update(.closed);
        sock_table.release(sock);
        return;
    }

    // Check validity of ACK number.
    if (!flags.ack) {
        return outputSegment(
            local,
            remote,
            0,
            seg.seq + @as(u32, @intCast(seg.len)),
            0,
            .reset_ack,
            &.{},
        );
    }
    switch (sock.state) {
        .syn_received => {
            if (sock.snd.una <= seg.ack and seg.ack <= sock.snd.nxt) {
                sock.update(.established);
                wakeup = true;
                notify = sock_table.holdListener(sock);
            } else {
                return outputSegment(
                    local,
                    remote,
                    seg.ack,
                    0,
                    0,
                    .reset,
                    &.{},
                );
            }
        },

        else => {},
    }
    switch (sock.state) {
        .syn_received, .established, .close_wait => {
            if (sock.snd.una <= seg.ack and seg.ack <= sock.snd.nxt) {
                if (sock.snd.una < seg.ack) {
                    sock.snd.una = seg.ack;
                    sock.rtclean();
                    wakeup = true; // wake up senders waiting for the ACK
                }

                // Update the send window.
                if (sock.snd.wl1 < seg.seq or (sock.snd.wl1 == seg.seq and sock.snd.wl2 <= seg.ack)) {
                    sock.snd.wl1 = seg.seq;
                    sock.snd.wl2 = seg.ack;
                    if (sock.snd.wnd != seg.wnd) {
                        wakeup = true; // wake up senders waiting for the window
                    }
                    sock.snd.wnd = seg.wnd;
                }
            } else if (seg.ack < sock.snd.una) {
                // ignore duplicated ACK
            } else if (sock.snd.nxt < seg.ack) {
                // ACK to unsent data, send an ACK with the current RCV.NXT and RCV.WND.
                try output(sock, .ackn, &.{});
            }
        },

        .last_ack => {
            if (seg.ack == sock.snd.nxt) {
                sock.snd.una = seg.ack;
                sock.rtclean();
                sock.update(.closed);
                if (sock.orphaned) {
                    sock_table.release(sock);
                    return;
                }
                // The application still holds the socket. Notify EOF.
                wakeup = true;
            }
        },

        .fin_wait1, .fin_wait2, .closing => {
            if (sock.snd.una < seg.ack and seg.ack <= sock.snd.nxt) {
                sock.snd.una = seg.ack;
                sock.rtclean();
            }

            // Our FIN has been acknowledged.
            if (seg.ack == sock.snd.nxt) {
                switch (sock.state) {
                    .fin_wait1 => sock.update(.fin_wait2),
                    .closing => sock.update(.time_wait),
                    else => {},
                }
            }
        },

        else => {},
    }

    // Process the segment data.
    const hlen = (hdr.read(.offset) >> 4) * 4;
    const dlen = data.len - hlen;
    switch (sock.state) {
        .established, .fin_wait1, .fin_wait2 => if (dlen != 0) {
            if (sock.state != .established and sock.orphaned) {
                // Data can never be read since the socket has been already closed.
                try output(sock, .reset, &.{});
                sock.update(.closed);
                sock_table.release(sock);
                return;
            }

            if (sock.rcv.nxt != seg.seq or sock.rcv.wnd < dlen) {
                // No support for out-of-order segments.
                return output(sock, .ackn, &.{});
            }

            // Copy data to the receive buffer.
            const offset = sock.buf.len - sock.rcv.wnd;
            @memcpy(sock.buf[offset .. offset + dlen], data[hlen..]);
            sock.rcv.nxt = seg.seq + @as(u32, @intCast(dlen));
            sock.rcv.wnd -= @intCast(dlen);

            // Send ACK.
            try output(sock, .ackn, &.{});

            // Wake up the thread waiting for data if any.
            wakeup = true;
        },

        .close_wait, .last_ack => {}, // ignore data in closing states

        else => {},
    }

    // Handle FIN request.
    if (flags.fin) {
        if (sock.state == .closed or sock.state == .listen) {
            return; // drop
        }
        sock.rcv.nxt = seg.seq + @as(u32, @intCast(dlen)) + 1; // +1 for FIN
        sock.peer_fin = true;
        try output(sock, .ackn, &.{});

        switch (sock.state) {
            .syn_received, .established => {
                sock.update(.close_wait);
                wakeup = true;
            },
            .fin_wait1 => {
                sock.update(.closing);
                wakeup = true;
            },
            .fin_wait2 => {
                sock.update(.time_wait);
                wakeup = true;
            },
            else => {},
        }
    }
}

/// Output a TCP segment handling appropriately according to the socket's state.
fn output(sock: *Socket, flags: Flags, data: []const u8) net.Error!void {
    if ((flags.syn and flags.fin) and data.len != 0) {
        urd.unimplemented("TCP retransmission");
    }

    // Push to the retransmission queue when the segment consumes sequence space.
    const seq = if (flags.syn) sock.iss else sock.snd.nxt;
    if (flags.syn or flags.fin or data.len != 0) {
        try sock.rtpush(seq, flags, data);
    }

    // Output the segment.
    return outputSegment(
        sock.local,
        sock.remote,
        seq,
        sock.rcv.nxt,
        sock.rcv.wnd,
        flags,
        data,
    );
}

/// Output TCP segment.
fn outputSegment(
    local: Endpoint,
    remote: Endpoint,
    seq: u32,
    ack: u32,
    wnd: u16,
    flag: Flags,
    data: []const u8,
) net.Error!void {
    var nbuf = try net.NetBuffer.init(
        @sizeOf(Header) + data.len,
        urd.mem.bin,
    );
    errdefer nbuf.deinit();

    // Construct TCP header.
    const hdrp = try nbuf.append(@sizeOf(Header));
    const hdr = net.util.WireWriter(Header).new(hdrp);
    hdr.write(.src, local.port);
    hdr.write(.dst, remote.port);
    hdr.write(.seq, seq);
    hdr.write(.ack, ack);
    hdr.write(.offset, (@sizeOf(Header) / 4) << 4);
    hdr.write(.flags, flag);
    hdr.write(.window, wnd);
    hdr.write(.checksum, 0);
    hdr.write(.urgent, 0);

    // Copy payload data.
    const payload = try nbuf.append(data.len);
    @memcpy(payload, data);

    // Construct pseudo header for checksum calculation.
    {
        var pseudo_data = std.mem.zeroInit(PseudoHeader, .{});
        const pseudo = net.util.WireWriter(PseudoHeader).new(&pseudo_data);

        pseudo.write(.src, local.ip);
        pseudo.write(.dst, remote.ip);
        pseudo.write(.zero, 0);
        pseudo.write(.protocol, .tcp);
        pseudo.write(.length, @intCast(@sizeOf(Header) + data.len));

        const pseudo_sum = net.util.calcChecksum(std.mem.asBytes(&pseudo_data));
        const sum = net.util.calcChecksumFrom(nbuf.data(), ~pseudo_sum);
        hdr.write(.checksum, sum);
    }

    print(nbuf.data(), trace);

    // Delegate the transmission to IP layer.
    try net.ip.output(local.ip, remote.ip, .tcp, &nbuf);
}

const Endpoint = struct {
    /// IP address.
    ip: IpAddr,
    /// TCP port.
    port: Port,

    const empty = Endpoint{ .ip = .any, .port = 0 };

    fn eql(self: Endpoint, other: Endpoint) bool {
        return self.ip.eql(other.ip) and self.port == other.port;
    }
};

// =============================================================
// Socket
// =============================================================

/// Start the worker thread of TCP protocol stack.
pub fn run() urd.task.Error!void {
    _ = try urd.task.kspawn("tcp-timer", timerWorker, .{});
}

/// Open a TCP socket.
pub fn open() net.Error!usize {
    const sock = try sock_table.allocate();
    sock_table.hold(sock);
    return sock_table.descOf(sock);
}

/// Bind a TCP socket to the given local endpoint.
pub fn bind(desc: usize, local: Endpoint) net.Error!void {
    // Reap expired sockets first.
    sock_table.reap();

    const sock = sock_table.get(desc);
    sock.lock();
    defer sock.unlock();

    if (sock.state != .closed) {
        return net.Error.Unavailable;
    }

    var lc = local;
    if (lc.port == 0) {
        lc.port = selectDynamicPort();
    }

    if (sock_table.isUsed(lc, .empty, null)) {
        return net.Error.Duplicated;
    }

    sock.local = lc;
    sock.update(.closed);
}

/// Maximum number of child sockets waiting to be accepted by one listening socket.
const max_qlen = 128;

/// Mark a TCP socket as listening for incoming connection requests.
///
/// If this socket is not bound, ephemeral port is selected automatically.
///
/// This function does not block.
pub fn listen(desc: usize, qlen: u32) net.Error!void {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    switch (sock.state) {
        .closed, .listen => {},
        else => return net.Error.Unavailable,
    }

    // Clear the previous connection state.
    sock.rcv_shutdown = false;
    sock.peer_fin = false;
    sock.connect_pending = false;

    if (sock.local.port == 0) {
        sock.local.port = selectDynamicPort();
    }
    sock.qlen = @intCast(std.math.clamp(qlen, 1, max_qlen));
    sock.remote = .empty;
    sock.update(.listen);
}

/// Take an established connection from the accept queue of the listening socket.
///
/// Returns the descriptor of the new socket.
pub fn accept(desc: usize, nonblock: bool) net.Error!usize {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    while (true) {
        if (sock.state != .listen) {
            return net.Error.Unavailable;
        }
        if (sock_table.takeAcceptable(sock)) |child| {
            return sock_table.descOf(child);
        }
        if (nonblock) {
            return net.Error.WouldBlock;
        }
        sock.cv.wait(&sock._lock, .interruptible) catch {
            return net.Error.Interrupted;
        };
    }
}

/// Connect a TCP socket to the given remote endpoint.
pub fn connect(desc: usize, remote: Endpoint) net.Error!void {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    // Resume the interrupted connection request.
    if (sock.connect_pending) {
        return finishConnect(sock);
    }

    if (sock.state != .closed) {
        log.err("connect: invalid socket state: {t}", .{sock.state});
        return net.Error.Unavailable;
    }

    // Clear the previous connection state.
    sock.rcv_shutdown = false;
    sock.peer_fin = false;

    // Select a local interface to reach the remote endpoint.
    if (sock.local.ip.eql(.any)) {
        const iface = net.ip.ifaceLookup(remote.ip) orelse {
            log.err("connect: no route to remote IP: {f}", .{remote.ip});
            return net.Error.Unavailable;
        };
        sock.local.ip = iface.unicast;
    }

    // Implicitly bind to an ephemeral port if the socket hasn't been bound yet.
    if (sock.local.port == 0) {
        sock.local.port = selectDynamicPort();
    }

    // Check if the local endpoint is already used by another socket.
    if (sock_table.isUsed(sock.local, remote, sock)) {
        log.err("connect: address already in use: {f}:{d}", .{ sock.local.ip, sock.local.port });
        return net.Error.Unavailable;
    }

    // Set MSS for the connection.
    const iface = net.ip.ifaceLookup(remote.ip) orelse {
        log.err("connect: no interface for remote IP: {f}", .{remote.ip});
        return net.Error.Unavailable;
    };
    sock.mss = iface.base.device.?.mtu - @sizeOf(net.ip.Header) - @sizeOf(Header);

    sock.remote = remote;
    sock.rcv.wnd = @intCast(sock.buf.len);
    sock.iss = rng().int(u32);
    output(sock, .sync, &.{}) catch {
        sock.update(.closed);
        sock_table.release(sock);
        return net.Error.Unavailable;
    };
    sock.snd.una = sock.iss;
    sock.snd.nxt = sock.iss + 1; // +1 for SYN
    sock.update(.syn_sent);

    return finishConnect(sock);
}

/// Wait for the result of the connection request.
///
/// The request stays pending if interrupted.
/// In that case, the handshake continues in the background.
fn finishConnect(sock: *Socket) net.Error!void {
    // Wait until a connection is established, or interrupted.
    waitSockEstablished(sock) catch |err| {
        sock.connect_pending = err == net.Error.Interrupted;
        return err;
    };

    sock.connect_pending = false;
}

/// Wait until a TCP socket is established.
///
/// Returns `Error.Interrupted` if the wait was interrupted.
fn waitSockEstablished(sock: *Socket) net.Error!void {
    rtt.expect(sock._lock.isLocked());

    while (true) {
        switch (sock.state) {
            .syn_sent, .syn_received => sock.cv.wait(&sock._lock, .interruptible) catch {
                return net.Error.Interrupted;
            },
            .established, .close_wait => {
                return;
            },
            .closed, .free => {
                return net.Error.Unavailable;
            },
            else => {
                log.err("connection failed: unexpected state: {t}", .{sock.state});
                sock.update(.closed);
                return net.Error.Unavailable;
            },
        }
    }
}

/// Close a TCP socket.
///
/// The socket is released once the connection has been shut down.
pub fn close(desc: usize) void {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    switch (sock.state) {
        .free => {
            // Already released, for example by a reset from the peer.
            return;
        },
        .closed, .syn_sent => {
            sock.update(.closed);
        },
        .listen => {
            sock.update(.closed);
            // Close all children sockets.
            while (sock_table.takeUnaccepted(sock)) |child| {
                defer sock_table.put(child);

                child.lock();
                defer child.unlock();

                if (child.state == .free) {
                    continue;
                }

                output(child, .reset, &.{}) catch {};
                child.update(.closed);
                sock_table.release(child);
            }
        },
        .syn_received, .established, .close_wait => {
            var graceful = sock.buf.len == sock.rcv.wnd;
            if (graceful) {
                output(sock, .fin_ack, &.{}) catch |err| {
                    graceful = err != error.OutOfMemory; // failed to push to RT queue
                };
            }

            if (graceful) {
                sock.snd.nxt += 1; // +1 for FIN
                sock.update(if (sock.state == .close_wait) .last_ack else .fin_wait1);
            } else {
                // If there's unread data or failed to send FIN, send RST and close immediately.
                output(sock, .reset, &.{}) catch {};
                sock.update(.closed);
            }
        },
        // Already shutting down.
        .last_ack, .fin_wait1, .fin_wait2, .closing, .time_wait => {},
    }

    if (sock.state == .closed) {
        sock_table.release(sock);
    } else {
        if (sock.state == .fin_wait2) {
            sock.shutdown_since = urd.time.getMonotonic();
        }
        sock.orphaned = true;
        sock.wake();
    }
}

/// Shut down the sending and/or receiving side of a TCP connection.
///
/// Socket is not closed unless explicitly closed.
pub fn shutdown(desc: usize, how: fs.SocketFs.ShutdownOption) net.Error!void {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    // Check the state of the socket.
    switch (sock.state) {
        .syn_received, .established, .close_wait, .fin_wait1, .fin_wait2, .closing, .last_ack, .time_wait => {},
        else => return net.Error.Unavailable,
    }

    // Clear pending connection request.
    sock.connect_pending = false;

    // Update the shutdown state of the socket.
    if (how != .send) {
        sock.rcv_shutdown = true;
    }
    // Send FIN unless it has been already sent.
    if (how != .receive) {
        switch (sock.state) {
            .syn_received, .established, .close_wait => {
                output(sock, .fin_ack, &.{}) catch |err| {
                    if (err == error.OutOfMemory) return err;
                };
                sock.snd.nxt += 1; // +1 for FIN
                sock.update(if (sock.state == .close_wait) .last_ack else .fin_wait1);
            },
            else => {},
        }
    }

    sock.wake();
}

/// Send data through a TCP socket.
///
/// Returns the number of bytes accepted into the send window.
pub fn send(desc: usize, data: []const u8, nonblock: bool) net.Error!usize {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    switch (sock.state) {
        .established, .close_wait => {
            var sent: usize = 0;
            var cap: usize = 0;
            while (sent < data.len) {
                if (sock.state != .established and sock.state != .close_wait) {
                    if (sent > 0) {
                        // The state has changed while waiting.
                        return sent;
                    } else {
                        return mapSendError(sock);
                    }
                }

                const unprocessed = sock.snd.nxt - sock.snd.una;
                cap = if (sock.snd.wnd > unprocessed) sock.snd.wnd - unprocessed else 0;

                if (cap == 0) {
                    if (nonblock) {
                        if (sent > 0) break;
                        return net.Error.WouldBlock;
                    }
                    trace("send: receiver window is full, waiting for ACK.", .{});
                    sock.cv.wait(&sock._lock, .interruptible) catch {
                        if (sent > 0) break;
                        return net.Error.Interrupted;
                    };
                    continue;
                }

                const to_send = @min(sock.mss, data.len - sent, cap);
                output(sock, .ack_push, data[sent .. sent + to_send]) catch |err| {
                    log.err("send: failed to send data: {t}", .{err});
                    sock.update(.closed);
                    return net.Error.Unavailable;
                };
                sock.snd.nxt += to_send;
                sent += to_send;
            }
            return sent;
        },

        else => {
            const err = mapSendError(sock);
            if (err != net.Error.BrokenPipe) {
                log.err("send: invalid socket state: {t}", .{sock.state});
            }
            return err;
        },
    }
}

/// Get the error for sending data on a socket.
fn mapSendError(sock: *const Socket) net.Error {
    return switch (sock.state) {
        .fin_wait1, .fin_wait2, .closing, .last_ack, .time_wait => net.Error.BrokenPipe,
        .closed => if (sock.peer_fin) net.Error.BrokenPipe else net.Error.Unavailable,
        else => net.Error.Unavailable,
    };
}

/// Receive data from a TCP socket.
pub fn receive(desc: usize, buf: []u8, nonblock: bool) net.Error![]u8 {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    // Validate socket state for receiving data.
    switch (sock.state) {
        .established, .fin_wait1, .fin_wait2, .close_wait, .closing, .last_ack, .time_wait => {},
        .closed => if (!sock.peer_fin) {
            log.err("receive: invalid socket state: {t}", .{sock.state});
            return net.Error.Unavailable;
        },
        else => {
            log.err("receive: invalid socket state: {t}", .{sock.state});
            return net.Error.Unavailable;
        },
    }

    // Wait until there is data in the receive buffer.
    var remain = sock.buf.len - sock.rcv.wnd;
    while (remain == 0) : (remain = sock.buf.len - sock.rcv.wnd) {
        if (sock.rcv_shutdown) return &.{};

        switch (sock.state) {
            .established, .fin_wait1, .fin_wait2 => if (nonblock)
                return net.Error.WouldBlock
            else
                sock.cv.wait(&sock._lock, .interruptible) catch {
                    return net.Error.Interrupted;
                },
            .close_wait, .closing, .last_ack, .time_wait => {
                return &.{};
            },
            .closed => if (sock.peer_fin) {
                return &.{};
            } else {
                log.err("receive: invalid socket state: {t}", .{sock.state});
                return net.Error.Unavailable;
            },
            else => {
                log.err("receive: invalid socket state: {t}", .{sock.state});
                return net.Error.Unavailable;
            },
        }
    }

    // Copy data from the receive buffer to the user buffer.
    const len = @min(buf.len, remain);
    @memcpy(buf[0..len], sock.buf[0..len]);
    @memmove(sock.buf[0 .. sock.buf.len - len], sock.buf[len..]);
    const wnd_before = sock.rcv.wnd;
    sock.rcv.wnd += @intCast(len);

    // Announce the window update to the sender.
    if (sock.state == .established or sock.state == .fin_wait1 or sock.state == .fin_wait2) {
        const threshold: u16 = @min(sock.mss, @as(u16, @intCast(sock.buf.len / 2)));
        if (wnd_before < threshold and sock.rcv.wnd >= threshold) {
            output(sock, .ackn, &.{}) catch {};
        }
    }

    return buf[0..len];
}

/// Range of dynamic TCP ports that can be used for automatic local port assignment.
const dynamic_port = common.Range{
    .start = 49152,
    .end = 65535,
};

/// Next dynamic port to try.
var next_dynamic_port: Port = dynamic_port.start;

/// Select an available dynamic port for automatic local port assignment.
fn selectDynamicPort() Port {
    for (0..dynamic_port.end - dynamic_port.start) |_| {
        const port = next_dynamic_port;
        next_dynamic_port = if (next_dynamic_port + 1 >= dynamic_port.end)
            dynamic_port.start
        else
            next_dynamic_port + 1;

        if (!sock_table.isUsed(.{
            .ip = .any,
            .port = port,
        }, .empty, null)) {
            return port;
        }
    } else @panic("TCP dynamic port exhaustion");
}

// =============================================================
// Socket FS backend implementation

/// Socket backend.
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

/// Read bytes from a TCP socket, reporting the connected peer's endpoint.
fn sockRead(desc: usize, buf: []u8, nonblock: bool) fs.Error!fs.SocketFs.RecvResult {
    const got = receive(
        desc,
        buf,
        nonblock,
    ) catch |err| return switch (err) {
        error.WouldBlock => fs.Error.WouldBlock,
        error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.Unsupported,
    };
    const remote = sock_table.get(desc).remote;
    return .{
        .len = got.len,
        .from = .{ .inet = .{
            .addr = remote.ip,
            .port = remote.port,
        } },
    };
}

/// Writes bytes to a TCP socket.
///
/// `dest` is ignored.
fn sockWrite(desc: usize, buf: []const u8, _: ?fs.SocketFs.Endpoint, nonblock: bool) fs.Error!usize {
    return send(
        desc,
        buf,
        nonblock,
    ) catch |err| return switch (err) {
        error.WouldBlock => fs.Error.WouldBlock,
        error.BrokenPipe => fs.Error.BrokenPipe,
        error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.Unsupported,
    };
}

/// Polls a TCP socket for readability and writability.
fn sockPoll(desc: usize) fs.PollResult {
    return .{
        .events = .{
            .in = pollReadable(desc),
            .out = pollWritable(desc),
        },
        .wait = &sock_table.get(desc).ev,
    };
}

/// Check whether a TCP socket is readable without blocking.
///
/// True if there is buffered data to read,
/// or the connection has reached a state where `receive()` would return immediately with EOF.
fn pollReadable(desc: usize) bool {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    if (sock.rcv_shutdown) {
        return true;
    }

    return switch (sock.state) {
        .established, .fin_wait1, .fin_wait2 => sock.buf.len - sock.rcv.wnd > 0,
        .close_wait, .closing, .last_ack, .time_wait => true,
        .closed => sock.peer_fin,
        .listen => sock_table.hasAcceptable(sock),
        else => false,
    };
}

/// Check whether a TCP socket is writable without blocking.
fn pollWritable(desc: usize) bool {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    return switch (sock.state) {
        .established, .close_wait => sock.snd.wnd > sock.snd.nxt - sock.snd.una,
        .fin_wait1, .fin_wait2, .closing, .last_ack, .time_wait => true,
        .closed => sock.peer_fin,
        else => false,
    };
}

/// Mark a TCP socket as listening for incoming connections.
fn sockListen(desc: usize, qlen: u32) fs.Error!void {
    listen(desc, qlen) catch return fs.Error.InvalidArgument;
}

/// Accept a connection on a listening TCP socket.
fn sockAccept(desc: usize, nonblock: bool) fs.Error!usize {
    return accept(desc, nonblock) catch |err| switch (err) {
        error.WouldBlock => fs.Error.WouldBlock,
        error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.InvalidArgument,
    };
}

/// Get the endpoint information of the TCP socket.
fn sockGetEndpoint(desc: usize, host: fs.SocketFs.Host) fs.Error!fs.SocketFs.Endpoint {
    const sock = sock_table.get(desc);

    sock.lock();
    defer sock.unlock();

    return switch (host) {
        .local => .{ .inet = .{
            .addr = sock.local.ip,
            .port = sock.local.port,
        } },
        .remote => switch (sock.state) {
            .syn_received, .established, .fin_wait1, .fin_wait2, .close_wait, .closing, .last_ack, .time_wait => .{ .inet = .{
                .addr = sock.remote.ip,
                .port = sock.remote.port,
            } },
            else => fs.Error.NotConnected,
        },
    };
}

/// Close a TCP socket.
fn sockClose(desc: usize) void {
    close(desc);
}

/// Shut down a direction of a TCP socket.
fn sockShutdown(desc: usize, how: fs.SocketFs.ShutdownOption) fs.Error!void {
    shutdown(desc, how) catch |err| return switch (err) {
        error.Unavailable => fs.Error.NotConnected,
        error.OutOfMemory => fs.Error.OutOfMemory,
        else => fs.Error.InvalidArgument,
    };
}

/// Drop the reference to a TCP socket held by the file.
fn sockRelease(desc: usize) void {
    sock_table.put(sock_table.get(desc));
}

/// Connect a TCP socket to the given remote endpoint.
fn sockConnect(desc: usize, ep: fs.SocketFs.Endpoint, _: bool) fs.Error!void {
    const inet = switch (ep) {
        .inet => |inet| inet,
        else => return fs.Error.InvalidArgument,
    };

    connect(
        desc,
        .{ .ip = inet.addr, .port = inet.port },
    ) catch |err| return switch (err) {
        error.Unavailable => fs.Error.ConnectionRefused,
        error.Interrupted => fs.Error.Interrupted,
        else => fs.Error.Unsupported,
    };
}

/// Bind a TCP socket to the given local endpoint.
fn sockBind(desc: usize, ep: fs.SocketFs.Endpoint) fs.Error!void {
    const inet = switch (ep) {
        .inet => |inet| inet,
        else => return fs.Error.InvalidArgument,
    };

    bind(desc, .{
        .ip = inet.addr,
        .port = inet.port,
    }) catch |err| return switch (err) {
        net.Error.Duplicated => fs.Error.AlreadyExists,
        else => fs.Error.InvalidArgument,
    };
}

// =============================================================
// Socket Internal

/// Socket table instance.
var sock_table = SocketTable{};

const SocketTable = struct {
    const Self = @This();

    /// All sockets.
    ///
    /// Released sockets stay here unless its reference count reaches zero.
    list: Socket.List = .{},
    /// ID of the next socket for debug purpose.
    next_id: usize = 0,

    /// Lock to protect a socket table.
    lock: SpinLock = .{},

    /// Maximum number of sockets to be open at the same time.
    const max_sockets = 1024;
    /// Size of the receive buffer for each socket in bytes.
    const buf_size = 65335;

    /// Allocate a socket.
    fn allocate(self: *Self) net.Error!*Socket {
        const allocator = urd.mem.bin;

        const sock = try allocator.create(Socket);
        errdefer allocator.destroy(sock);
        const buf = try allocator.alloc(u8, buf_size);
        errdefer allocator.free(buf);

        sock.* = std.mem.zeroInit(Socket, .{
            .state = .closed,
            .buf = buf,
            .refs = 1,
        });

        for (0..2) |attempt| {
            {
                const ie = self.lock.lockDisableIrq();
                defer self.lock.unlockRestoreIrq(ie);

                if (self.list.len < max_sockets) {
                    sock.id = self.next_id;
                    self.next_id += 1;
                    self.list.append(sock);

                    return sock;
                }
            }

            // The table is full. Reap sockets and retry once.
            if (attempt == 0) self.reap();
        }

        return net.Error.OutOfMemory;
    }

    /// Get a reference to the socket.
    pub fn hold(self: *Self, sock: *Socket) void {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);
        sock.refs += 1;
    }

    /// Get a listener of the socket if it exists and increment the reference count to it.
    pub fn holdListener(self: *Self, sock: *const Socket) ?*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        const listener = sock.listener orelse return null;
        listener.refs += 1;
        return listener;
    }

    /// Drop a reference to the socket.
    ///
    /// The socket is destroyed when no one refers to it.
    pub fn put(self: *Self, sock: *Socket) void {
        const destroy = blk: {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);
            break :blk self.putLocked(sock);
        };

        if (destroy) {
            urd.mem.bin.destroy(sock);
        }
    }

    /// Drop a reference to the socket.
    ///
    /// Returns true if no one refers to the socket and the caller must destroy it.
    fn putLocked(self: *Self, sock: *Socket) bool {
        rtt.expect(self.lock.isLocked());
        rtt.expect(sock.refs > 0);

        sock.refs -= 1;
        if (sock.refs != 0) {
            return false;
        }

        rtt.expect(sock.state == .free);
        self.list.remove(sock);

        return true;
    }

    /// Get the next socket in the table.
    ///
    /// A reference to the returned socket is held,
    /// and the reference to `prev` is dropped.
    pub fn next(self: *Self, prev: ?*Socket) ?*Socket {
        var result: ?*Socket = null;
        var destroy = false;

        {
            const ie = self.lock.lockDisableIrq();
            defer self.lock.unlockRestoreIrq(ie);

            const sock = if (prev) |p| p.list_head.next else self.list.first;
            if (sock) |s| {
                s.refs += 1;
                result = s;
            }
            if (prev) |p| {
                destroy = self.putLocked(p);
            }
        }

        if (destroy) {
            urd.mem.bin.destroy(prev.?);
        }
        return result;
    }

    /// Release sockets that have been gracefully closed.
    fn reap(self: *Self) void {
        var cur = self.next(null);
        while (cur) |s| : (cur = self.next(s)) {
            if (!s.orphaned) continue;

            s.lock();
            defer s.unlock();

            if (s.isReapable()) {
                self.release(s);
            }
        }
    }

    /// Release a socket.
    ///
    /// Drops the reference by one.
    /// Socket slot is not freed until the last reference is dropped.
    fn release(self: *Self, socket: *Socket) void {
        rtt.expect(socket._lock.isLocked());
        rtt.expect(socket.state != .free);

        const allocator = urd.mem.bin;

        // Notify the waiting threads if any to unblock them.
        socket.cv.broadcast();
        socket.ev.wakeAll();

        // Free the queue.
        socket.rtpurge();

        // Free the receive buffer.
        allocator.free(socket.buf);
        socket.buf = &.{};
        socket.rcv.wnd = 0;

        // Invalidate the socket.
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        socket.state = .free;
        socket.listener = null;
        socket.orphaned = false;
        socket.qlen = 0;

        // Caller must hold at least one reference.
        rtt.expect(socket.refs > 1);
        socket.refs -= 1;
    }

    /// Get a socket by its descriptor.
    fn get(_: *Self, desc: usize) *Socket {
        return @ptrFromInt(desc);
    }

    /// Get the descriptor of a socket.
    fn descOf(_: *Self, sock: *const Socket) usize {
        return @intFromPtr(sock);
    }

    /// Select a socket matching the given local and remote endpoints.
    ///
    /// A reference to the returned socket is held.
    fn select(self: *Self, local: Endpoint, remote: Endpoint) ?*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var cand: ?*Socket = null;
        var it = self.list.iter();
        while (it.next()) |s| {
            if (!s.matches(local, remote)) {
                continue;
            }

            if (s.state != .listen) {
                s.refs += 1;
                return s;
            } else {
                cand = s;
            }
        }

        if (cand) |s| {
            s.refs += 1;
        }
        return cand;
    }

    /// Check if the endpoints are used by a socket other than `except`.
    fn isUsed(self: *Self, local: Endpoint, remote: Endpoint, except: ?*const Socket) bool {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var it = self.list.iter();
        while (it.next()) |s| {
            if (s != except and s.matches(local, remote)) {
                return true;
            }
        }

        return false;
    }

    /// Count the number of children sockets that are waiting to be accepted.
    fn countUnaccepted(self: *Self, listener: *Socket) usize {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var count: usize = 0;
        var it = self.list.iter();
        while (it.next()) |s| {
            if (s.listener == listener) count += 1;
        }
        return count;
    }

    /// Check if the listening socket has an acceptable connection waiting to be accepted.
    fn hasAcceptable(self: *Self, listener: *Socket) bool {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var it = self.list.iter();
        while (it.next()) |s| {
            if (s.listener == listener and s.isAcceptable()) return true;
        }
        return false;
    }

    /// Take an established connection off the accept queue of the listening socket.
    ///
    /// A reference to the returned socket is held for the caller.
    fn takeAcceptable(self: *Self, listener: *Socket) ?*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var it = self.list.iter();
        while (it.next()) |s| {
            if (s.listener == listener and s.isAcceptable()) {
                s.listener = null;
                s.refs += 1;
                return s;
            }
        }
        return null;
    }

    /// Take any connection off the accept queue of the listening socket, regardless of its state.
    ///
    /// The taken socket is marked as orphaned.
    /// A reference to the returned socket is held for the caller.
    fn takeUnaccepted(self: *Self, listener: *Socket) ?*Socket {
        const ie = self.lock.lockDisableIrq();
        defer self.lock.unlockRestoreIrq(ie);

        var it = self.list.iter();
        while (it.next()) |s| {
            if (s.listener == listener and s.state != .free) {
                s.listener = null;
                s.orphaned = true;
                s.refs += 1;
                return s;
            }
        }
        return null;
    }
};

/// Get a random number generator instance.
fn rng() std.Random {
    const Prng = std.Random.DefaultPrng;
    const instance = struct {
        var prng: ?Prng = null;
        var lock: SpinLock = .{};
    };

    const ie = instance.lock.lockDisableIrq();
    defer instance.lock.unlockRestoreIrq(ie);

    if (instance.prng == null) {
        var seed: [@sizeOf(u64)]u8 = undefined;
        urd.rng.getRandom(&seed);
        instance.prng = Prng.init(@bitCast(seed));
    }

    return instance.prng.?.random();
}

const Socket = struct {
    /// List type of sockets.
    const List = common.typing.InlineDoublyLinkedList(Socket, "list_head");

    /// Connection state.
    state: State,
    /// Local endpoint.
    local: Endpoint,
    /// Remote endpoint.
    remote: Endpoint,

    /// SND var.
    snd: Snd,
    /// Initial send sequence number.
    iss: u32,
    /// RCV var.
    rcv: Rcv,
    /// Initial receive sequence number.
    irs: u32,
    /// Max segment size.
    mss: u16,

    /// Receive buffer.
    buf: []u8,

    /// Socket ID unique among all sockets for debug purpose.
    id: usize = 0,
    /// Maximum number of connections waiting to be accepted.
    ///
    /// Valid only when this socket is listening.
    qlen: u16 = 0,
    /// If not null, this socket is a child of this listening socket
    /// and has not yet been accepted by the application.
    listener: ?*Socket = null,
    /// The application has closed the socket and we're responsible for releasing it.
    orphaned: bool = false,
    /// Receiving side has been shut down.
    rcv_shutdown: bool = false,
    /// FIN from the peer has been received.
    peer_fin: bool = false,
    /// Connection handshake is in progress background and not yet reported.
    connect_pending: bool = false,
    /// Timestamp of when the socket entered the FIN-WAIT-2 or TIME-WAIT state.
    shutdown_since: urd.time.Ktimestamp = 0,
    /// Number of references to this socket.
    ///
    /// The socket is destroyed when this reaches zero.
    refs: u32 = 0,

    /// Head of the list of the socket table.
    list_head: List.Head = .{},
    /// Retransmission queue.
    rq: std.DoublyLinkedList,
    /// Wait queue.
    cv: CondVar,
    /// Event signaled to wake pollers when the socket state has changed.
    ev: Event,
    /// Serializes socket state access.
    _lock: Mutex,

    /// Wake up all threads waiting on this socket.
    pub fn wake(self: *Socket) void {
        rtt.expect(self.state != .free);
        self.cv.broadcast();
        self.ev.wakeAll();
    }

    /// Check if a segment from the remote to the local endpoint is destined to this socket.
    fn matches(self: *const Socket, local: Endpoint, remote: Endpoint) bool {
        if (self.state == .free) return false;

        const local_match =
            self.local.port == local.port and
            (self.local.ip.eql(local.ip) or self.local.ip.eql(.any) or local.ip.eql(.any));
        const remote_match =
            remote.eql(self.remote) or
            self.remote.eql(.empty) or
            remote.eql(.empty);

        return local_match and remote_match;
    }

    /// Check if the socket closed by application can be reaped.
    fn isReapable(self: *const Socket) bool {
        if (!self.orphaned) return false;

        const now = urd.time.getMonotonic();
        return switch (self.state) {
            .closed => true,
            .time_wait => now - self.shutdown_since >= time_wait_duration,
            .fin_wait2 => now - self.shutdown_since >= fin_wait2_duration,
            else => false,
        };
    }

    pub fn lock(self: *Socket) void {
        self._lock.lock();
    }

    pub fn unlock(self: *Socket) void {
        self._lock.unlock();
    }

    /// Push the segment to the retransmission queue.
    pub fn rtpush(self: *Socket, seq: u32, flags: Flags, data: []const u8) Allocator.Error!void {
        const allocator = urd.mem.bin;
        const entry = try allocator.create(RetransmitEntry);
        errdefer allocator.destroy(entry);

        const buf = try allocator.alloc(u8, data.len);
        errdefer allocator.free(buf);
        @memcpy(buf, data);

        const timestamp = urd.time.getMonotonic();
        entry.* = .{
            .time_first = timestamp,
            .time_last = timestamp,
            .rto = default_rto,
            .seq = seq,
            .flags = flags,
            .data = buf,
        };
        self.rq.append(&entry._node);
    }

    /// Free all entries in the retransmission queue.
    pub fn rtpurge(self: *Socket) void {
        const allocator = urd.mem.bin;

        var cur = self.rq.first;
        while (cur) |node| {
            cur = node.next;

            const entry: *const RetransmitEntry = @fieldParentPtr("_node", node);
            allocator.free(entry.data);
            allocator.destroy(entry);
        }
        self.rq = .{};
    }

    /// Clean up all entries in the retransmission queue that have been acknowledged.
    pub fn rtclean(self: *Socket) void {
        var cur = self.rq.first;
        while (cur) |node| {
            cur = node.next;

            const entry: *const RetransmitEntry = @fieldParentPtr("_node", node);

            var consume = entry.data.len;
            if (entry.flags.syn or entry.flags.fin) {
                consume += 1;
            }
            if (self.snd.una < entry.seq + consume) {
                break;
            }

            const allocator = urd.mem.bin;
            self.rq.remove(node);
            allocator.free(entry.data);
            allocator.destroy(entry);
        }
    }

    /// Whether this socket can be accepted by the application.
    pub fn isAcceptable(self: *const Socket) bool {
        return self.state == .established or self.state == .close_wait;
    }

    pub fn update(self: *Socket, state: State) void {
        trace("socket#{d} state change: {t} -> {t}", .{ self.id, self.state, state });
        switch (state) {
            .fin_wait2, .time_wait => {
                self.shutdown_since = urd.time.getMonotonic();
            },
            else => {},
        }
        self.state = state;
    }
};

/// Duration in nanoseconds to stay in the TIME-WAIT state.
const time_wait_duration = 2 * std.time.ns_per_s;
/// Duration in nanoseconds to wait for the FIN after the application has closed the socket.
const fin_wait2_duration = 60 * std.time.ns_per_s;

/// Default retransmission timeout in nanoseconds.
const default_rto = 200 * std.time.ns_per_us;
/// Interval for checking retransmission timeouts in microseconds.
const retransmit_interval_us = 100 * std.time.us_per_ms;
/// Maximum number of seconds to keep an unacknowledged segment in the retransmission queue.
const retransmit_deadline_sec = 12;

const RetransmitEntry = struct {
    /// Timestamp of the first transmission of the segment.
    time_first: urd.time.Ktimestamp,
    /// Timestamp of the most recent transmission of the segment.
    time_last: urd.time.Ktimestamp,
    /// Retransmission timeout in microseconds.
    rto: u64,
    /// Sequence number of the segment.
    seq: u32,
    /// Flags of the segment.
    flags: Flags,
    /// Data of the segment.
    data: []const u8,
    /// List head.
    _node: std.DoublyLinkedList.Node = .{},
};

/// Worker thread that periodically checks the sockets.
///
/// Sockets closed by the application are released when the connection has been gracefully terminated.
/// The retransmission queue of the other sockets is checked.
fn timerWorker() void {
    while (true) {
        urd.time.sleepUs(retransmit_interval_us, .uninterruptible);

        var cur = sock_table.next(null);
        while (cur) |sock| : (cur = sock_table.next(sock)) {
            if (sock.state == .free) continue;
            sock.lock();
            defer sock.unlock();

            if (sock.state == .free) continue;

            if (sock.isReapable()) {
                sock_table.release(sock);
            } else if (sock.state != .time_wait) {
                retransmit(sock);
            }
        }
    }
}

/// Retransmit the segments whose timeout has expired.
///
/// The lock of the socket must be held.
fn retransmit(sock: *Socket) void {
    rtt.expect(sock._lock.isLocked());

    var cur = sock.rq.first;
    while (cur) |node| : (cur = node.next) {
        const entry: *RetransmitEntry = @fieldParentPtr("_node", node);
        const timestamp = urd.time.getMonotonic();

        // Give up the connection when the retransmission deadline has been exceeded.
        if (timestamp -| entry.time_first > retransmit_deadline_sec * std.time.ns_per_s) {
            sock.rtpurge();
            if (sock.listener != null) {
                sock.listener = null;
                sock.orphaned = true;
            }
            sock.update(.closed);
            sock.wake();
            return;
        }

        if (timestamp -| entry.time_last >= entry.rto) {
            outputSegment(
                sock.local,
                sock.remote,
                entry.seq,
                sock.rcv.nxt,
                sock.rcv.wnd,
                entry.flags,
                entry.data,
            ) catch {};

            // Exponential backoff.
            entry.time_last = timestamp;
            entry.rto = @min(entry.rto * 2, 60 * std.time.ns_per_s);
        }
    }
}

const State = enum {
    /// Socket is not in use.
    free,
    /// Connection is not yet established or has been closed.
    closed,
    /// Waiting for a connection request from the remote host.
    listen,
    /// Waiting for a matching connection request after having sent a connection request.
    syn_sent,
    /// Waiting for a confirming connection request acknowledgment after having both sent and received a connection request.
    syn_received,
    /// Connection is established.
    established,
    /// Waiting for a connection termination request from the remote host,
    /// or an acknowledgment of the connection termination request previously sent.
    fin_wait1,
    /// Waiting for a connection termination request from the remote host after the termination request from the local host has been acknowledged.
    fin_wait2,
    /// Waiting for a connection termination request from the local host.
    close_wait,
    /// Waiting for a connection termination request acknowledgement from the remote host.
    closing,
    /// Waiting for a final acknowledgment after having sent a connection termination request.
    last_ack,
    /// Waiting for a timeout after having closed the connection.
    time_wait,
};

/// SND variable to manage the sending side of a TCP connection.
const Snd = struct {
    /// The next sequence number to be sent.
    nxt: u32,
    /// The leftmost sequence number of the unacknowledged data.
    una: u32,
    /// Send window (the number of bytes that can be sent without acknowledgment).
    wnd: u16,
    /// The last sequence number sent in a window update.
    wl1: u32,
    /// The last sequence number sent in an acknowledgment.
    wl2: u32,
};

/// RCV variable to manage the receiving side of a TCP connection.
const Rcv = struct {
    /// The next sequence number expected on an incoming segment.
    nxt: u32,
    /// Receive window.
    wnd: u16,
};

/// SEG variable to manage a TCP segment being processed.
const Seg = struct {
    /// Sequence number of the first data byte in the segment.
    seq: u32,
    /// Acknowledgment number.
    ack: u32,
    /// Window size.
    wnd: u16,
    /// Length of the segment's data in bytes.
    len: usize,
};

// =============================================================
// Data structures
// =============================================================

/// Port number type.
const Port = u16;

/// TCP header.
const Header = extern struct {
    /// Source port.
    src: Port,
    /// Destination port.
    dst: Port,
    /// Sequence number.
    seq: u32,
    /// Acknowledgment number.
    ack: u32,
    /// Data offset.
    offset: u8,
    /// Flags.
    flags: Flags,
    /// Window size.
    window: u16,
    /// Checksum.
    checksum: u16,
    /// Urgent pointer.
    urgent: u16,
};

const Flags = packed struct(u8) {
    /// FIN: No more data from sender.
    fin: bool,
    /// SYN: Synchronize sequence numbers.
    syn: bool,
    /// RST: Reset the connection.
    rst: bool,
    /// PSH: Push function.
    psh: bool,
    /// ACK: Acknowledgment field is significant.
    ack: bool,
    /// URG: Urgent pointer field is significant.
    urg: bool,
    /// Reserved.
    _rsvd: u2 = 0,

    const fin_ack = std.mem.zeroInit(Flags, .{
        .fin = true,
        .ack = true,
    });
    const sync = std.mem.zeroInit(Flags, .{
        .syn = true,
    });
    const sync_ack = std.mem.zeroInit(Flags, .{
        .syn = true,
        .ack = true,
    });
    const reset = std.mem.zeroInit(Flags, .{
        .rst = true,
    });
    const reset_ack = std.mem.zeroInit(Flags, .{
        .rst = true,
        .ack = true,
    });
    const ackn = std.mem.zeroInit(Flags, .{
        .ack = true,
    });
    const ack_push = std.mem.zeroInit(Flags, .{
        .ack = true,
        .psh = true,
    });

    pub fn format(self: Flags, writer: *std.Io.Writer) !void {
        var buf: [6]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}{s}", .{
            if (self.fin) "F" else ".",
            if (self.syn) "S" else ".",
            if (self.rst) "R" else ".",
            if (self.psh) "P" else ".",
            if (self.ack) "A" else ".",
            if (self.urg) "U" else ".",
        }) catch unreachable;
        try writer.writeAll(s);
    }
};

/// Pseudo header used for checksum calculation.
const PseudoHeader = extern struct {
    /// Source IP address.
    src: IpAddr,
    /// Destination IP address.
    dst: IpAddr,
    /// Always zero.
    zero: u8 = 0,
    /// Protocol number.
    protocol: net.ip.Protocol,
    /// Length of the TCP header and payload in bytes.
    length: u16,
};

// =============================================================
// Debug
// =============================================================

fn print(data: []const u8, comptime logger: anytype) void {
    const io = net.util.WireReader(Header).new(data);

    logger("TCP: {d} -> {d}, seq={d}, ack={d}, flags=[{f}]", .{
        io.read(.src),
        io.read(.dst),
        io.read(.seq),
        io.read(.ack),
        io.read(.flags),
    });
}

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.tcp);
const trace = urd.trace.scoped(.net, .tcp);
const Allocator = std.mem.Allocator;
const common = @import("common");
const rtt = common.rtt;
const urd = @import("urthr");
const CondVar = urd.sync.CondVar;
const Event = urd.sync.Event;
const SpinLock = urd.sync.SpinLock;
const Mutex = urd.sync.Mutex;
const fs = urd.fs;
const net = urd.net;
const IpAddr = net.ip.IpAddr;
