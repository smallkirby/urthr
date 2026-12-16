//! /proc/<pid>/stat

pub const node: Node = .file("stat", &seq.fops(generate));

fn generate(tgid: ?Tgid, writer: *Writer) Writer.Error!void {
    const pid = tgid orelse return;
    const stat = urd.task.getStatOf(pid) orelse return;

    var path_buf: [exe_path_max]u8 = undefined;
    const npath = urd.task.getExePathOf(pid, &path_buf) orelse 0;
    const path = path_buf[0..npath];

    // Fall back to thread name when executable path is not available.
    const comm = if (path.len != 0)
        std.fs.path.basename(path)
    else
        stat.name[0..stat.name_len];

    // Collect CPU times in user Hz.
    const utime = urd.time.ticksToUserHz(stat.times.user);
    const stime = urd.time.ticksToUserHz(stat.times.sys);
    const cutime = urd.time.ticksToUserHz(stat.children_times.user);
    const cstime = urd.time.ticksToUserHz(stat.children_times.sys);

    // pid, comm, state, ppid, pgrp, session
    try writer.print("{d} ({s}) {c} {d} {d} {d} ", .{
        pid,       comm[0..@min(comm.len, comm_max)], stateChar(stat.state),
        stat.ppid, stat.pgid,                         stat.sid,
    });

    // tty_nr, tpgid, flags, minflt, cminflt, majflt, cmajflt
    const tty_nr = 0;
    const tpgid = -1;
    const flags = 0;
    const minflt = 0;
    const cminflt = 0;
    const majflt = 0;
    const cmajflt = 0;
    try writer.print("{d} {d} {d} {d} {d} {d} {d} ", .{
        tty_nr, tpgid, flags, minflt, cminflt, majflt, cmajflt,
    });

    // utime, stime, cutime, cstime
    try writer.print("{d} {d} {d} {d} ", .{
        utime, stime, cutime, cstime,
    });

    // priority, nice, num_threads, itrealvalue, starttime, vsize, rss, rsslim
    const itrealvalue = 0; // hardcoded to 0 as spec
    const starttime = urd.time.ticksToUserHz(stat.start_ticks);
    const vsize = stat.vsize;
    const rss = stat.rss.total();
    const rsslim = 0;
    try writer.print("{d} {d} {d} {d} {d} {d} {d} {d} ", .{
        @as(i32, 20) + stat.nice, stat.nice, stat.num_threads,
        itrealvalue,              starttime, vsize,
        rss,                      rsslim,
    });

    // startcode, endcode, startstack, kstkesp, kstkeip
    const startcode = 0;
    const endcode = 0;
    const startstack = 0;
    const kstkesp = 0;
    const kstkeip = 0;
    try writer.print("{d} {d} {d} {d} {d} ", .{
        startcode, endcode, startstack, kstkesp, kstkeip,
    });

    // signal, blocked, sigignore, sigcatch, wchan, nswap, cnswap
    const signal = 0;
    const blocked = 0;
    const sigignore = 0;
    const sigcatch = 0;
    const wchan = 0;
    const nswap = 0;
    const cnswap = 0;
    try writer.print("{d} {d} {d} {d} {d} {d} {d} ", .{
        signal, blocked, sigignore, sigcatch, wchan, nswap, cnswap,
    });

    // exit_signal, processor, rt_priority, policy, delayacct_blkio_ticks, guest_time, cguest_time
    const exit_signal = 17; // SIGCHLD
    const processor = 0;
    const rt_priority = 0;
    const policy = 0;
    const delayacct_blkio_ticks = 0;
    const guest_time = 0;
    const cguest_time = 0;
    try writer.print("{d} {d} {d} {d} {d} {d} {d} ", .{
        exit_signal, processor, rt_priority, policy, delayacct_blkio_ticks, guest_time, cguest_time,
    });

    // start_data, end_data, start_brk, arg_start, arg_end, env_start, env_end, exit_code
    const start_data = 0;
    const end_data = 0;
    const start_brk = 0;
    const arg_start = 0;
    const arg_end = 0;
    const env_start = 0;
    const env_end = 0;
    const exit_code = 0;
    try writer.print("{d} {d} {d} {d} {d} {d} {d} {d}", .{
        start_data, end_data, start_brk, arg_start, arg_end, env_start, env_end, exit_code,
    });

    try writer.print("\n", .{});
}

/// Get the state character of the thread state.
fn stateChar(state: urd.task.thread.State) u8 {
    return switch (state) {
        .running => 'R',
        .blocked => 'D',
        .interruptible => 'S',
        .moribund, .zombie => 'Z',
        .dead => 'X',
    };
}

const comm_max = urd.task.ProcessStat.comm_max;
/// Maximum length of the executable path.
const exe_path_max = 512;

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const Writer = std.Io.Writer;
const urd = @import("urthr");
const Node = urd.fs.ProcFs.Node;
const Tgid = urd.task.thread.Tgid;
const seq = @import("../seq.zig");
