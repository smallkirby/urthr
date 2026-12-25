/// Override the standard options.
pub const std_options = std.Options{
    // Logging
    .logFn = urd.klog.log,
    .log_level = urd.klog.log_level,
};

/// Override the standard panic function.
pub const panic = @import("kernel/panic.zig").panic_fn;

/// Zig entry point for Urthr kernel.
export fn kmain(boot_info: usize) callconv(.c) noreturn {
    // Stash the loader-provided boot info.
    board.setBoardInfo(boot_info);

    // Early board initialization.
    board.boot();

    // Register UART as the first console backend.
    urd.console.addBackend(board.getConsole()) catch unreachable;

    // Initialize exception handling.
    urd.exception.initGlobal();

    // Print a boot message.
    log.info("", .{});
    log.info("Booting Urthr...", .{});

    // Init early page allocator.
    {
        const boot_worksize = 1 * units.mib;
        const pa_reserved = board.getBootRegion(boot_worksize);
        urd.mem.boot.init(pa_reserved.start, pa_reserved.size());
        log.info("Early allocator reserved 0x{X:0>8} - 0x{X:0>8}", .{ pa_reserved.start, pa_reserved.end });
    }

    // Run main boot sequence.
    zmain() catch |err| {
        log.err("ERROR: {}", .{err});
    };

    // Halt.
    log.err("Reached unreachable EOL.", .{});
    urd.eol(0);
}

/// Zig calling convention entry.
fn zmain() !void {
    // Initialize mappings.
    log.info("Initializing MMU.", .{});
    try urd.mem.init();

    // Deinit loader.
    board.deinitLoader();

    // Initialize page allocator.
    log.info("Initializing allocators.", .{});
    try urd.mem.initAllocators();

    // Initialize memory resources.
    log.info("Initializing memory resources.", .{});
    try urd.mem.initResources();

    // Remap board I/O memory.
    log.info("Remapping board I/O and Normal memory.", .{});
    try urd.mem.remapBoard();

    // Initialize per-CPU data.
    log.info("Initializing per-CPU data.", .{});
    try urd.pcpu.globalInit(urd.mem.page);
    urd.pcpu.localInit(0);

    // Create devfs so that drivers can register their devices.
    log.debug("Creating devfs.", .{});
    try urd.dev.create();

    // Initialize input subsystem.
    log.debug("Initializing input subsystem.", .{});
    try urd.input.init();

    // Initialize networking stack.
    log.debug("Initializing networking stack.", .{});
    try urd.net.init();

    // Initialize peripherals phase 1.
    log.info("Initializing peripherals phase 1.", .{});
    try board.initPeripherals1();

    // Setup IRQ.
    log.debug("Setting up IRQ.", .{});
    try urd.exception.initLocal();

    // Initialize peripherals phase 2.
    log.info("Initializing peripherals phase 2.", .{});
    try board.initPeripherals2();
    log.debug("Memory Map:", .{});
    urd.mem.debugPrintResources(log.debug);

    // Initialize scheduler.
    log.info("Initializing scheduler.", .{});
    try urd.sched.initLocal();

    // Initialize time subsystem.
    log.info("Initializing time subsystem.", .{});
    urd.time.initGlobal();
    urd.klog.enableTimestamp();
    urd.time.initLocal();

    // Initialize IPI subsystem.
    log.debug("Initializing IPI.", .{});
    urd.ipi.initGlobal();
    urd.ipi.initLocal();

    // Start periodic console timer.
    urd.console.initTimer();

    // Initialize RNG.
    log.info("Initializing RNG.", .{});
    urd.rng.init();

    // Initialize filesystem.
    log.info("Initializing filesystem.", .{});
    try urd.fs.init(urd.mem.bin);

    // Initialize the task subsystem.
    urd.task.init();

    // Spawn the initial kernel thread.
    log.info("Spawning initial task.", .{});
    _ = try urd.task.kspawn("init", initialTask, .{});

    // Start preemptive scheduling timer.
    try urd.sched.start();

    // Start the scheduler.
    urd.sched.reschedule();

    // Idle loop.
    while (true) {
        urd.sched.reschedule();
        urd.sched.halt();
    }
}

/// Initial kernel thread task.
fn initialTask() !void {
    log.info("Initial task started.", .{});

    // Start framebuffer subsystem.
    log.debug("Starting framebuffer subsystem..", .{});
    try urd.fb.init();

    // Initialize peripherals phase 3.
    log.info("Initializing peripherals phase 3.", .{});
    try board.initPeripherals3();

    // Mount root filesystem.
    log.info("Mounting root filesystem.", .{});
    {
        const allocator = urd.mem.bin;
        const croot = urd.sched.getCurrent().fs.info.root;

        const diskfs: ?urd.fs.FileSystem = if (board.getBlockDevice()) |dev| blk: {
            // List partitions on the block device.
            const parts = try common.block.partitions.listPartitions(dev, allocator);
            defer allocator.free(parts);
            log.info("Found {d} partitions:", .{parts.len});

            for (parts, 0..) |*part, i| {
                const bytes_per_sector = 512;
                log.info("  Partition#{d}: LBA {d}, Size {d} sectors ({d} MiB)", .{
                    i,
                    part.lba,
                    part.nsecs,
                    (part.nsecs * bytes_per_sector) / units.mib,
                });
            }

            break :blk try findDiskFs(dev);
        } else blk: {
            log.warn("No block device found", .{});
            break :blk null;
        };

        // Mount the found filesystem, or fall back to an in-memory root filesystem.
        if (diskfs) |fs| {
            try urd.fs.mount(croot, fs, null, allocator);
        } else {
            const rootfs = try urd.fs.RootFs.init(allocator);
            try urd.fs.mount(croot, rootfs.filesystem(), null, allocator);
        }

        // Create mount points.
        const mode: urd.fs.FileMode = .{
            .other = .rx,
            .group = .rx,
            .user = .rwx,
        };
        urd.fs.mkdirAt(croot, "dev", mode, allocator) catch |err| switch (err) {
            urd.fs.Error.AlreadyExists => {},
            else => return err,
        };
        urd.fs.mkdirAt(croot, "proc", mode, allocator) catch |err| switch (err) {
            urd.fs.Error.AlreadyExists => {},
            else => return err,
        };
    }

    // Mount devfs at /dev.
    log.info("Mounting devfs.", .{});
    try urd.dev.mount();

    // Initialize syscall subsystem.
    log.info("Initializing syscall subsystem.", .{});
    urd.syscall.init();

    // Initialize arbitrary performance tracer subsystem.
    if (options.enable_aperf) {
        log.info("Initializing arbitrary performance tracer.", .{});
        try urd.aperf.init(urd.mem.bin);
    }

    // Warm up secondary CPUs.
    log.info("Warming up secondary CPUs.", .{});
    try urd.smp.init();

    // Start networking subsystem.
    log.info("Starting networking subsystem.", .{});
    try urd.net.run();

    // Load init executable and enter userland.
    const argv = (try board.getCmdline()) orelse &.{};
    _ = try urd.task.enterUser(
        options.init,
        argv,
        &.{},
    );

    // Unreachable.
    log.warn("Initial task reached EOL.", .{});
}

// =============================================================
// Utilities
// =============================================================

/// Supported FS type.
const fs_cands = .{ urd.fs.Fat32, urd.fs.Ext4 };

/// Find the filesystem to use as the root filesystem on the given block device.
///
/// Prefers a partition labeled "URTHR". Falls back to the first partition.
fn findDiskFs(dev: common.block.Device) urd.fs.Error!?urd.fs.FileSystem {
    const allocator = urd.mem.bin;
    const parts = try common.block.partitions.listPartitions(dev, allocator);
    defer allocator.free(parts);

    // Find a partition with a specific label.
    for (parts) |*p| {
        const part = try allocator.create(Partition);
        part.* = p.*;

        inline for (fs_cands) |cand| {
            if (probe(cand, part.interface(), allocator, "URTHR")) |fs| {
                return fs;
            }
        }
        allocator.destroy(part);
    }

    // Use the first partition regardless of its label.
    if (parts.len > 0) {
        const part = try allocator.create(Partition);
        part.* = parts[0];

        inline for (fs_cands) |cand| {
            if (probe(cand, part.interface(), allocator, null)) |fs| {
                return fs;
            }
        }
        allocator.destroy(part);
    }

    return null;
}

/// Probe a device for a filesystem, optionally requiring a specific label.
fn probe(T: type, device: common.block.Device, allocator: Allocator, label: ?[]const u8) ?urd.fs.FileSystem {
    const instance = T.init(device, allocator) catch return null;
    const fs: urd.fs.FileSystem = instance.filesystem();

    if (label) |expected| {
        const got = fs.getLabel(allocator) catch {
            allocator.destroy(instance);
            return null;
        };
        defer allocator.free(got);
        if (!std.mem.eql(u8, got, expected)) {
            allocator.destroy(instance);
            return null;
        }
    }
    return fs;
}

// =============================================================
// Imports
// =============================================================

const builtin = @import("builtin");
const std = @import("std");
const log = std.log.scoped(.main);
const Allocator = std.mem.Allocator;
const arch = @import("arch").impl;
const board = @import("board").impl;
const common = @import("common");
const units = common.units;
const urd = @import("urthr");
const Partition = common.block.partitions.Partition;
const options = @import("options");

// Force evaluate symbols exported but not referenced in Zig.
comptime {
    _ = arch;
}
