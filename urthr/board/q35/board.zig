pub const memmap = @import("memmap.zig");
pub const irq = @import("irq.zig");
pub const sync = @import("sync.zig");

/// Number of CPU cores in the system.
pub const num_cpus = 4;
/// Boot info handed over by the bootloader.
var boot_info: BootInfo = undefined;

/// Peripheral devices on the board.
var devices = struct {
    /// Virtio block device instance.
    virtio_blk: ?dd.block.VirtioBlk = null,
    /// Virtio GPU device instance.
    virtio_gpu: ?dd.video.VirtioGpu = null,
    /// xHC device.
    xhc: ?*dd.usb.Xhc = null,
    /// PCIe ECAM.
    ecam: ?dd.pci.EcamHost = null,
    /// AMD-Vi IOMMU.
    amdvi: ?dd.iommu.AmdVi = null,

    /// GOP framebuffer console instance.
    fb_console: FbConsole = undefined,

    /// DeviceID of the IOMMU PCI function.
    amdvi_devid: u16 = 0,
}{};

/// Stash the loader-provided boot info for later use.
pub fn setBoardInfo(binfo_ptr: usize) void {
    const info: *const BootInfo = @ptrFromInt(binfo_ptr);
    boot_info = info.*;
}

/// Get available memory region that we can use for booting the kernel.
pub fn getBootRegion(comptime size: usize) common.Range {
    const map = boot_info.memory_map;

    const MemoryDescriptorIterator = BootInfo.MemoryDescriptorIterator;
    const efi_page_size = 4096;
    var desc_iter = MemoryDescriptorIterator.new(map);
    var desc = desc_iter.next();
    while (desc) |d| : (desc = desc_iter.next()) {
        if (d.type != .conventional_memory) {
            continue;
        }
        if (d.number_of_pages * efi_page_size < size) {
            continue;
        }

        return .{
            .start = d.physical_start,
            .end = d.physical_start + size,
        };
    }

    @panic("No available memory region found.");
}

/// Get the physical address kernel was loaded at.
pub fn getKernelPaddr() usize {
    return boot_info.kphys;
}

var dram_region: [64]common.Range = undefined;

/// Get the list of usable DRAM regions.
pub fn getDramRegion() []const common.Range {
    const map = boot_info.memory_map;

    const MemoryDescriptorIterator = BootInfo.MemoryDescriptorIterator;
    const efi_page_size = 4096;

    // Find all usable DRAM regions.
    var count: usize = 0;
    var desc_iter = MemoryDescriptorIterator.new(map);
    var desc = desc_iter.next();
    while (desc) |d| : (desc = desc_iter.next()) {
        switch (d.type) {
            .loader_code,
            .loader_data,
            .boot_services_code,
            .boot_services_data,
            .conventional_memory,
            => {},
            else => continue,
        }

        const start = d.physical_start;
        const end = start + d.number_of_pages * efi_page_size;

        // Merge adjacent regions.
        if (count > 0 and dram_region[count - 1].end == start) {
            dram_region[count - 1].end = end;
            continue;
        }

        dram_region[count] = .{ .start = start, .end = end };
        count += 1;

        // Discard any remaining regions if we exceed the maximum count.
        if (count == dram_region.len) {
            log.warn("Too many usable DRAM regions.", .{});
            break;
        }
    }

    // Find and reserve a low-memory for SMP trampoline blob.
    count = reserveLowMemory(
        &dram_region,
        count,
        util.roundup(arch.smp.trampolineSize(), urd.mem.page_size),
    );

    return dram_region[0..count];
}

/// Find and reserve a free, page-aligned physical page below 1MiB.
///
/// The number of usable DRAM regions are updated to reflect the reserved page.
///
/// Returns the updated region count.
fn reserveLowMemory(regions: []common.Range, count: usize, size: usize) usize {
    const lowmem_limit = 1 * units.mib;
    const page_size = urd.mem.page_size;

    rtt.expect(size % page_size == 0);

    for (regions[0..count], 0..) |*r, i| {
        const start = util.roundup(r.start, page_size);
        if (start + size > @min(r.end, lowmem_limit)) {
            continue;
        }

        // Reserve this region for the SMP trampoline.
        arch.smp.trampoline_phys = start;

        // Remove the reserved page from the list of usable DRAM regions.
        const hole_end = start + size;
        if (start == r.start and hole_end == r.end) {
            // The whole region is exactly the reserved page.
            var j = i;
            while (j + 1 < count) : (j += 1) regions[j] = regions[j + 1];
            return count - 1;
        } else if (start == r.start) {
            // At the beginning of the region.
            r.start = hole_end;
            return count;
        } else if (hole_end == r.end) {
            // At the end of the region.
            r.end = start;
            return count;
        } else {
            if (count == regions.len) {
                @panic("Cannot split a DRAM region.");
            }

            const tail: common.Range = .{ .start = hole_end, .end = r.end };
            r.end = start;

            var j = count;
            while (j > i + 1) : (j -= 1) regions[j] = regions[j - 1];
            regions[i + 1] = tail;
            return count + 1;
        }
    }

    @panic("No free page in low memory.");
}

/// Get the I/O regions that must be identity-mapped during boot.
pub inline fn getIoTempMaps() []const common.Range {
    return &.{};
}

/// Get the normal-memory regions that must be identity-mapped during boot.
pub inline fn getNormalTempMaps() []const common.Range {
    const base = @intFromPtr(boot_info.memory_map.descriptors);
    const end = base + boot_info.memory_map.buffer_size;
    return &[_]common.Range{.{
        .start = util.rounddown(base, PageAllocator.page_size),
        .end = util.roundup(end, PageAllocator.page_size),
    }};
}

/// Early board initialization.
///
/// Sets up essential peripherals like UART.
///
/// Expects all virtual address range is identity-mapped.
pub fn boot() void {
    // NS16550 UART.
    dd.uart.uart16550.setBase(0x3F8);
    dd.uart.uart16550.init(1_843_200, 115_200); // 1.8432 MHz, 115200 bps
    // QEMU fw_cfg.
    dd.fwcfg.setBase(0x510);
    // CMOS RTC.
    dd.rtc.mc146818.setBase(0x70);
}

/// Map new I/O memory regions.
pub fn remapIo(_: IoAllocator) IoAllocator.Error!void {}

/// Move the memory map provided by EFI, out of its identity mapping.
pub fn remapNormal(old: PageAllocator, new: PageAllocator) common.mem.Error!void {
    const range = getNormalTempMaps()[0];
    const page_size = PageAllocator.page_size;
    const map_size = range.size();
    const npages = util.roundup(map_size, page_size) / page_size;

    // Copy the descriptors out of the temporary identity mapping.
    const buf = try new.allocPagesV(npages);
    const src: [*]const u8 = @ptrFromInt(old.translateV(range.start));
    @memcpy(buf[0..map_size], src[0..map_size]);
    boot_info.memory_map.descriptors = @ptrCast(buf.ptr);

    // Tear down the temporary identity mapping and reclaim the physical pages.
    const as = mem.getInitAddressSpace();
    try arch.mmu.unmap4kb(
        as,
        range.start,
        npages * page_size,
        .{},
        new,
    );
    for (0..npages) |i| {
        const page_ptr: [*]u8 = @ptrFromInt(range.start + i * page_size);
        new.freePagesP(page_ptr[0..page_size]);
    }
}

/// De-initialize loader resources.
pub fn deinitLoader() void {
    arch.gdt.globalInit();
}

/// Initialize peripherals.
///
/// This function is called before exceptions are enabled.
pub fn initPeripherals1() common.mem.Error!void {
    // Parse ACPI structures.
    {
        const allocator = urd.mem.page;

        // Find XSDT table.
        const rsdp = acpi.rsdp.parse(allocator.translateV(boot_info.rsdp)) orelse {
            @panic("Invalid RSDP structure.");
        };
        const xsdt = try acpi.xsdt.parse(
            rsdp.xsdt_address,
            allocator,
        ) orelse {
            @panic("Invalid XSDT structure.");
        };

        // Find MCFG table.
        const mcfgp = xsdt.find(.mcfg) orelse {
            @panic("MCFG table not found.");
        };
        log.debug("MCFG table @ 0x{X}", .{mcfgp});
        const mcfg = try acpi.mcfg.parse(mcfgp, allocator) orelse {
            @panic("Invalid MCFG structure.");
        };

        // Initialize AMD-Vi IOMMU.
        outer: {
            const ivrsp = xsdt.find(.ivrs) orelse {
                log.warn("IVRS not found.", .{});
                break :outer;
            };
            const ivrs = try acpi.ivrs.parse(ivrsp, allocator) orelse {
                log.warn("Invalid IVRS structure.", .{});
                break :outer;
            };
            if (ivrs.ivhds.len == 0) {
                log.warn("No IOMMU definition found in IVRS.", .{});
                break :outer;
            }

            const base = try mem.phys.reserveAndRemap(
                "AMD-Vi",
                ivrs.ivhds[0].base,
                0x4000, // TODO: should allocate 512K if PCSup=1
                null,
                .device,
            );
            var amdvi: dd.iommu.AmdVi = .new(base, mem.dma.interface(0));
            amdvi.init() catch |err| {
                log.warn("Failed to initialize AMD-Vi: {t}", .{err});
                break :outer;
            };

            devices.amdvi = amdvi;
            devices.amdvi_devid = ivrs.ivhds[0].deviceid;
        }
        if (devices.amdvi == null) {
            log.warn("IOMMU is disabled.", .{});
        }

        // Find PCIe ECAM region.
        if (mcfg.entries.len == 0) {
            @panic("No PCIe ECAM region found.");
        }
        {
            const ent = &mcfg.entries[0];
            const unit = 0x10_0000;
            const pci = try urd.mem.phys.reserveAndRemap(
                "PCIe ECAM",
                ent.base + unit * @as(u64, ent.start_bus),
                (@as(u64, ent.end_bus - ent.start_bus) + 1) * unit,
                null,
                .device,
            );
            devices.ecam = dd.pci.EcamHost.init(pci);
        }
    }

    // APIC.
    try irq.initController();

    // Framebuffer.
    if (boot_info.fb) |fb| {
        const base = try urd.mem.phys.reserveAndRemap(
            "GOP framebuffer",
            fb.base,
            fb.size,
            null,
            .wc,
        );

        var fb_console = &devices.fb_console;
        fb_console.* = .init(.{
            .ctx = fb_console,
            .vtable = .{},
            .base = base,
            .phys = fb.base,
            .size = fb.size,
            .width = fb.width,
            .height = fb.height,
            .pitch = fb.pitch,
            .format = switch (fb.format) {
                .rgbx => .rgbx8888,
                .bgrx => .bgrx8888,
            },
        });
        urd.console.addBackend(fb_console.interface()) catch |err| {
            log.warn("failed to add console backend: {t}", .{err});
        };
        urd.fb.addBackend(fb_console.fb) catch |err| {
            log.warn("failed to add framebuffer backend: {t}", .{err});
        };
    } else {
        log.warn("No GOP framebuffer available.", .{});
    }
}

/// Result of bringing up a virtio-pci device's transport.
const VirtioScanResult = struct {
    /// Initialized virtio-pci transport.
    dev: *dd.virtio.pci,
    /// PCI address of the device.
    addr: dd.pci.DevAddr,
    /// Virtual base addresses of the BARs referenced by the capabilities.
    barmap: dd.virtio.pci.BarMap,
    /// MSI-X configuration.
    msix: dd.pci.MsixConfig,
};

/// Scan for a virtio-pci device by device ID and bring up its transport.
fn bringUpVirtioPci(
    /// PCI host controller.
    hc: dd.pci.Host,
    /// Requested device IDs.
    ids: []const u16,
    /// Device-specific feature bits the driver wants to enable.
    wanted_features: anytype,
) urd.mem.Error!?VirtioScanResult {
    // Scan for a virtio-blk device.
    var scan_buf: [16]dd.pci.ScanResult = undefined;
    const results = hc.scan(0, &scan_buf);
    const vdev = blk: for (results) |res| {
        if (res.vendor_id == dd.virtio.pci.vendor_id) {
            for (ids) |id| if (res.device_id == id) break :blk res;
        }
    } else {
        log.warn("No requested virtio PCI device found.", .{});
        return null;
    };

    // Parse BARs of the virtio-blk device.
    const io = hc.getTypedIo(vdev.addr, dd.pci.HeaderType0);
    var barbuf: [6]dd.pci.BarInfo = undefined;
    const bars = io.parseBars(&barbuf);
    log.info(
        "virtio PCI device#{X}:{X}:{X}, ID=0x{X:0>4}, {d} BARs",
        .{ vdev.addr.bus, vdev.addr.device, vdev.addr.function, vdev.device_id, bars.len },
    );

    // Locate the virtio-pci configuration structures via the capability list.
    const caps = dd.virtio.pci.findCaps(hc, vdev.addr);
    const region_ccfg = caps.common orelse {
        log.warn("common config capability not found.", .{});
        return null;
    };
    const region_notify = caps.notify orelse {
        log.warn("notify config capability not found.", .{});
        return null;
    };
    const region_dcfg = caps.device orelse {
        log.warn("device config capability not found.", .{});
        return null;
    };
    const msix = dd.pci.parseMsixConfig(hc, vdev.addr) orelse {
        log.warn("MSI-X capability not found.", .{});
        return null;
    };

    // Map every distinct BAR referenced by the capabilities.
    const bar_indices: [4]usize = .{
        region_ccfg.bar,
        region_notify.region.bar,
        region_dcfg.bar,
        msix.table_bar,
    };

    var barmap: dd.virtio.pci.BarMap = .{};
    for (bar_indices) |idx| {
        if (barmap.virt[idx] != 0) continue;

        const bar_info = for (bars) |b| {
            if (b.index == idx) break b;
        } else {
            log.warn("BAR#{d} not found.", .{idx});
            return null;
        };

        barmap.virt[idx] = try urd.mem.phys.reserveAndRemap(
            "virtio-pci BAR",
            bar_info.address,
            bar_info.size(),
            null,
            .device,
        );
    }

    // Bring up the transport and initialize virtio device.
    const dev = (dd.virtio.pci.init(
        hc,
        vdev.addr,
        caps,
        barmap,
        wanted_features,
        urd.mem.bin,
    ) catch |err| {
        log.warn("Failed to initialize virtio-pci device: {t}", .{err});
        return null;
    }) orelse {
        log.warn("Failed to initialize virtio-pci device.", .{});
        return null;
    };

    return .{
        .dev = dev,
        .addr = vdev.addr,
        .barmap = barmap,
        .msix = msix,
    };
}

/// Initialize peripherals phase 2.
///
/// This function is called after exceptions are enabled.
pub fn initPeripherals2() (urd.mem.Error || net.Error)!void {}

/// Initialize peripherals.
///
/// This function is called after initial task is spawned.
/// This function can spawn new threads.
pub fn initPeripherals3() (urd.mem.Error || net.Error)!void {
    // AMD-Vi event interrupt.
    if (devices.ecam) |*e| outer: {
        const vi = if (devices.amdvi) |*v| v else break :outer;
        const hc = e.interface();
        const vector = @backingInt(irq.IntVector.amdvi);

        const deviceid = devices.amdvi_devid;
        const addr = dd.pci.DevAddr.from(deviceid);

        // Set MSI address and data.
        const msi = dd.pci.parseMsiConfig(hc, addr) orelse {
            log.warn("AMD-Vi: MSI capability not found.", .{});
            break :outer;
        };
        const msg = arch.msi.buildMessage(vector, arch.lapic.getId());
        const accessor = dd.pci.MsiAccessor{
            .host = hc,
            .addr = addr,
            .config = msi,
        };
        accessor.setMessage(msg.addr, @truncate(msg.data));

        // Enable MSI and register IRQ.
        dd.pci.enableMsi(hc, addr, msi.cap_offset);
        vi.registerIrq(vector);
    }

    // virtio-blk
    if (devices.ecam) |*e| outer: {
        // Scan for a virtio-blk device.
        const hc = e.interface();
        const vector = @backingInt(irq.IntVector.virtio_blk);
        const result = (try bringUpVirtioPci(
            hc,
            &.{ dd.block.VirtioBlk.pci_device_id_legacy, dd.block.VirtioBlk.pci_device_id_modern },
            dd.block.VirtioBlk.Features{ .flush = true },
        )) orelse break :outer;

        // Initialize virtio-blk device.
        devices.virtio_blk = dd.block.VirtioBlk.init(
            result.dev.interface(),
            getDmaAllocator(result.addr),
            urd.mem.bin,
        ) catch |err| {
            log.warn("Failed to initialize virtio-blk: {t}", .{err});
            break :outer;
        };

        // Register MSI-X.
        const msix = result.msix;
        const msg = getMsiMessage(result.addr, vector);
        const table = dd.pci.MsixTable{
            .base = result.barmap.get(msix.table_bar) + msix.table_offset,
        };
        table.setEntry(0, msg.addr, msg.data);
        table.maskEntry(0, false);
        dd.pci.enableMsix(hc, result.addr, msix.cap_offset);

        // Bind the request queue to MSI-X table entry #0.
        result.dev.setQueueVector(0, 0) catch |err| {
            log.warn("Failed to bind virtio-blk queue to MSI-X: {t}", .{err});
            break :outer;
        };

        // Register IRQ.
        devices.virtio_blk.?.registerIrq(vector);
    }

    // virtio-net
    if (devices.ecam) |*e| outer: {
        // Scan for a virtio-net device.
        const hc = e.interface();
        const vector = @backingInt(irq.IntVector.virtio_net);
        const bringup = (try bringUpVirtioPci(
            hc,
            &.{ dd.net.VirtioNet.pci_device_id_legacy, dd.net.VirtioNet.pci_device_id_modern },
            0,
        )) orelse break :outer;

        // Initialize virtio-net device.
        const msix = bringup.msix;
        const netdev = dd.net.VirtioNet.new(
            bringup.dev.interface(),
            getDmaAllocator(bringup.addr),
            urd.mem.bin,
        ) catch |err| {
            log.warn("Failed to initialize virtio-net: {t}", .{err});
            break :outer;
        };
        urd.net.registerDevice(netdev);

        // Register MSI-X.
        const msg = getMsiMessage(bringup.addr, vector);
        const table = dd.pci.MsixTable{
            .base = bringup.barmap.get(msix.table_bar) + msix.table_offset,
        };
        table.setEntry(0, msg.addr, msg.data);
        table.maskEntry(0, false);
        dd.pci.enableMsix(hc, bringup.addr, msix.cap_offset);

        // Bind the RX queue to MSI-X table entry #0.
        bringup.dev.setQueueVector(dd.net.VirtioNet.rxq_idx, 0) catch |err| {
            log.warn("Failed to bind virtio-net RX queue to MSI-X: {t}", .{err});
            break :outer;
        };
        try net.registerIrq(netdev, vector);

        // TODO: should we create an interface here?
        const iface = try urd.net.ip.Interface.create(
            .comptimeParse("0.0.0.0"),
            .comptimeParse("0.0.0.0"),
            urd.mem.bin,
        );
        try netdev.appendInterface(iface);
    }

    // virtio-gpu
    if (devices.ecam) |*e| outer: {
        // Scan for a virtio-gpu device.
        const hc = e.interface();
        const vector = @backingInt(irq.IntVector.virtio_gpu);
        const result = (try bringUpVirtioPci(
            hc,
            &.{dd.video.VirtioGpu.pci_device_id},
            0,
        )) orelse break :outer;

        // Initialize virtio-gpu device.
        devices.virtio_gpu = dd.video.VirtioGpu.init(
            result.dev.interface(),
            getDmaAllocator(result.addr),
            urd.mem.bin,
        ) catch |err| {
            log.warn("Failed to initialize virtio-gpu: {t}", .{err});
            break :outer;
        };
        const gpu = &devices.virtio_gpu.?;

        // Register MSI-X.
        const msix = result.msix;
        const msg = getMsiMessage(result.addr, vector);
        const table = dd.pci.MsixTable{
            .base = result.barmap.get(msix.table_bar) + msix.table_offset,
        };
        table.setEntry(0, msg.addr, msg.data);
        table.maskEntry(0, false);
        dd.pci.enableMsix(hc, result.addr, msix.cap_offset);

        // Bind the request queue to MSI-X table entry #0.
        result.dev.setQueueVector(0, 0) catch |err| {
            log.warn("Failed to bind virtio-gpu queue to MSI-X: {t}", .{err});
            break :outer;
        };

        // Register IRQ.
        gpu.registerIrq(vector);

        // Setup the framebuffer and expose it as /dev/fbN.
        const displays = gpu.getDisplayInfo(urd.mem.bin) catch |err| {
            log.warn("Failed to get display info: {t}", .{err});
            break :outer;
        };
        defer urd.mem.bin.free(displays);
        if (displays.len == 0) {
            log.warn("No enabled display found.", .{});
            break :outer;
        }

        const fb = gpu.setupFramebuffer(displays[0]) catch |err| {
            log.warn("Failed to setup framebuffer: {t}", .{err});
            break :outer;
        };
        urd.fb.addBackend(fb) catch |err| {
            log.warn("failed to add framebuffer backend: {t}", .{err});
        };
    }

    // xHC
    if (devices.ecam) |*e| outer: {
        const hc = e.interface();
        const vector = @backingInt(irq.IntVector.xhci);

        // Scan for xHC device.
        var scan_buf: [16]dd.pci.ScanResult = undefined;
        const results = hc.scan(0, &scan_buf);
        const xhcdev: dd.pci.ScanResult = for (results) |res| {
            if (std.meta.eql(dd.usb.Xhc.class, res.class)) {
                break res;
            }
        } else break :outer;

        // Configure device command register.
        const io = hc.getTypedIo(xhcdev.addr, dd.pci.HeaderType0);
        io.modifyReg(dd.pci.HeaderCommandStatus, .{
            .memory_space_enable = true,
            .bus_master_enable = true,
        });

        // Check if BAR is valid.
        var barbuf: [1]dd.pci.BarInfo = undefined;
        const bar = blk: {
            const bars = io.parseBars(&barbuf);
            if (bars.len != barbuf.len) {
                break :outer;
            }
            if (bars[0].index != 0) {
                break :outer;
            }
            if (bars[0].type != .mem64) {
                break :outer;
            }

            break :blk bars[0];
        };

        // Configure BAR.
        const base, const phys = blk: {
            const phys_base = bar.address & bar.address_mask;
            const base = try mem.phys.reserveAndRemap(
                "xhc",
                phys_base,
                bar.size(),
                null,
                .device,
            );
            io.setBarAddress(bar, phys_base);

            break :blk .{ base, phys_base };
        };
        log.debug("xHC: BAR#{}: 0x{X} (size=0x{X}) -> 0x{X}", .{ bar.index, phys, bar.size(), base });

        // Initialize xHC driver.
        devices.xhc = dd.usb.Xhc.init(
            base,
            vector,
            getDmaAllocator(xhcdev.addr),
        ) catch |err| {
            log.err("xHC initialization failed: {t}", .{err});
            break :outer;
        };

        // Register MSI-X.
        const msg = getMsiMessage(xhcdev.addr, vector);
        const msix = dd.pci.parseMsixConfig(hc, xhcdev.addr) orelse {
            log.err("Failed to parse MSI-X configuration for xHC.", .{});
            break :outer;
        };
        const table = dd.pci.MsixTable{
            .base = base + msix.table_offset,
        };
        table.setEntry(0, msg.addr, msg.data);
        table.maskEntry(0, false);
        dd.pci.enableMsix(hc, xhcdev.addr, msix.cap_offset);
    }
    if (devices.xhc) |x| outer: {
        x.reset() catch |err| {
            log.err("xHC reset failed: {t}", .{err});
            break :outer;
        };
        x.setup() catch |err| {
            log.err("xHC setup failed: {t}", .{err});
            break :outer;
        };

        x.run();

        x.scan() catch |err| {
            log.err("xHC scan failed: {t}", .{err});
            break :outer;
        };
    }
}

/// Prepare for waking up secondary cores.
///
/// Identity-maps a low-memory trampoline page.
pub fn prepareSubcoreWakeup() urd.mem.Error!void {
    // Map the trampoline page into kernel linear space.
    const va = try urd.mem.phys.reserveAndRemap(
        "SMP",
        arch.smp.trampoline_phys,
        urd.mem.page_size,
        null,
        .normal,
    );

    // Install the trampoline blob into the mapped page.
    const blob: [*]u8 = @ptrFromInt(va);
    arch.smp.installTrampoline(blob[0..urd.mem.page_size]);

    // Identity-map the trampoline page.
    try arch.mmu.map4kb(
        urd.sched.getCurrent().vmm.as,
        .{
            .va = arch.smp.trampoline_phys,
            .pa = arch.smp.trampoline_phys,
            .size = urd.mem.page_size,
            .perm = .kernel_rwx,
            .attr = .normal,
        },
        .{},
        urd.mem.page,
    );
}

/// De-initialize resources used for waking up secondary cores.
///
/// Removes the identity mapping of the trampoline page.
pub fn deinitSubcoreWakeup() void {
    arch.mmu.unmap4kb(
        urd.sched.getCurrent().vmm.as,
        arch.smp.trampoline_phys,
        urd.mem.page_size,
        .{},
        urd.mem.page,
    ) catch {};
}

/// Wakeup a secondary core.
///
/// This function returns before the core is actually awake.
/// The caller should wait for the core to be awake.
///
/// - core: Core number to wake up.
/// - entry: Virtual address of the entry point.
/// - stack: Virtual address of the stack pointer.
pub fn wakeSubcore(core: usize, entry: usize, stack: usize) urd.mem.Error!void {
    arch.smp.wakeSubcore(core, entry, stack);
}

/// Fill the given buffer with random data.
pub fn getRandom(buf: []u8) void {
    if (!arch.rng.isSupported()) {
        @panic("CPU does not support RNG");
    }

    var filled: usize = 0;
    while (filled < buf.len) {
        const val = arch.rng.getRandom() orelse continue;
        const n = @min(@sizeOf(u64), buf.len - filled);
        @memcpy(buf[filled..][0..n], std.mem.asBytes(&val)[0..n]);
        filled += n;
    }
}

/// Get the wall-clock time in seconds since the UNIX epoch.
pub fn readRtc() ?u64 {
    return dd.rtc.mc146818.getEpoch();
}

/// Get a DMA allocator for the PCI device.
///
/// If the IOMMU is available, the device is attached to a new domain.
fn getDmaAllocator(addr: dd.pci.DevAddr) DmaAllocator {
    const default = mem.dma.interface(0);

    if (devices.amdvi) |*vi| {
        const domain = vi.createDomain(urd.mem.bin) catch |err| {
            log.warn("Failed to create IOMMU domain for {X:0>4}: {t}", .{
                addr.bdf(), err,
            });
            return default;
        };
        domain.attach(addr.bdf()) catch |err| {
            log.warn("Failed to attach {X:0>4} to IOMMU domain: {t}", .{
                addr.bdf(), err,
            });
            return default;
        };

        return domain.interface();
    } else {
        return default;
    }
}

/// Get an MSI message that delivers the vector to the current CPU.
///
/// If the IOMMU is available, the interrupt of the device is remapped.
fn getMsiMessage(addr: dd.pci.DevAddr, vector: u8) arch.msi.Message {
    const default = arch.msi.buildMessage(
        vector,
        arch.lapic.getId(),
    );
    const vi = if (devices.amdvi) |*v| v else return default;
    const deviceid = addr.bdf();

    const index = vi.allocInterrupt(
        deviceid,
        arch.lapic.getId(),
        vector,
    ) catch |err| {
        log.warn("Failed to enable interrupt remapping for {X:0>4}: {t}", .{
            deviceid, err,
        });
        return default;
    };

    return dd.iommu.AmdVi.buildMessage(index);
}

/// Get the block device interface.
pub fn getBlockDevice() ?common.block.Device {
    return if (devices.virtio_blk) |*dev|
        dev.interface()
    else
        null;
}

/// Get console instance.
///
/// This is a zero cost operation with no runtime overhead.
pub fn getConsole() Console {
    return .{
        .vtable = .{
            .putc = console.putc,
            .flush = console.flush,
        },
        .ctx = &.{},
    };
}

/// Trigger a system cold reset.
///
/// QEMU exit code becomes `status << 1 | 1`.
pub fn reset(status: u8) void {
    asm volatile (
        \\outb %[value], %[port]
        :
        : [value] "{al}" (status),
          [port] "N{d}" (0xF4),
        : .{ .memory = true });

    while (true) {
        arch.halt();
    }
}

/// Power off the system.
pub fn powerOff() noreturn {
    reset(0);

    while (true) {
        arch.halt();
    }
}

/// Get the command line passed by the host via a fw_cfg.
///
/// Callers are responsible for freeing the returned array and its contents.
pub fn getCmdline() !?[]const []const u8 {
    const file = fwcfg.lookupFile(urd.fwcfg_filename) orelse return null;
    if (file.size == 0) return null;

    const content = try fwcfg.readFile(file, mem.bin);
    errdefer mem.bin.free(content);

    var it = common.util.ShellWordIterator.init(content);
    var argv: std.array_list.Aligned([]const u8, null) = .empty;
    while (it.next()) |word| {
        argv.append(mem.bin, word) catch break;
    }
    return argv.items;
}

/// Wrapper functions for console API.
const console = struct {
    fn putc(_: *anyopaque, c: u8) void {
        return dd.uart.uart16550.putc(c);
    }

    fn flush(_: *anyopaque) void {
        return dd.uart.uart16550.flush();
    }
};

// =============================================================
// Imports
// =============================================================

const std = @import("std");
const log = std.log.scoped(.q35);
const carch = @import("arch");
const arch = carch.impl;
const BootInfo = @import("boot").BootInfo;
const common = @import("common");
const rtt = common.rtt;
const units = common.units;
const util = common.util;
const Console = common.Console;
const FbConsole = common.FbConsole;
const DmaAllocator = common.mem.DmaAllocator;
const IoAllocator = common.mem.IoAllocator;
const PageAllocator = common.mem.PageAllocator;
const Pair = common.Pair;
const urd = @import("urthr");
const mem = urd.mem;
const net = urd.net;
const dd = @import("dd");

const acpi = @import("acpi.zig");
const fwcfg = dd.fwcfg;
