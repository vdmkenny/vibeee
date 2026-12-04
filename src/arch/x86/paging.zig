//! 32-bit paging: two-level, non-PAE.
//!
//! PAE is deliberately not used. Its only benefit on this machine would be NX,
//! since the CPU is 32-bit-physical and cannot address above 4 GiB either way,
//! and the costs are real: 8-byte PTEs, a third level of walk, and a messier
//! story for the eventual ARM port. W^X at the mapping level gets most of the
//! practical protection for free. See design/00-vibeee.md §6.2.
//!
//! The kernel lives in the top gigabyte (0xC0000000+), with all physical memory
//! linearly mapped there using 4 MiB pages. Large pages for the linear map cost
//! no page tables at all and consume 256 TLB entries at most for the whole of
//! RAM, on a core with a small TLB that is a meaningful win over 4 KiB pages.
//! User space gets ordinary 4 KiB pages across the low 3 GiB.

const pagetable = @import("pagetable.zig");

pub const PAGE_SIZE = pagetable.PAGE_SIZE;
pub const LARGE_PAGE_SIZE = pagetable.LARGE_PAGE_SIZE;

/// Virtual base of the kernel half. Must match KERNEL_VMA in linker.ld.
pub const KERNEL_VMA: usize = 0xC000_0000;

/// Where the linear map of physical memory stops and the MMIO window begins.
///
/// The linear map covers 768 MiB of physical memory, which is more than this
/// class of machine can hold. The rest of the kernel half is kept for mapping
/// device apertures, which live at physical addresses far above RAM, a
/// framebuffer at 0xFD000000, for instance, has no linear-map address at all
/// and must be mapped explicitly.
pub const MMIO_BASE: usize = 0xF000_0000;
pub const LINEAR_MAP_BYTES: usize = MMIO_BASE - KERNEL_VMA;

/// How much of the low address space the boot mapping mirrors identically.
/// Needed only for the instant between enabling paging and jumping high;
/// dropped as soon as the kernel is running from its virtual addresses.
const IDENTITY_MIB = 64;

/// The format lives in `pagetable.zig`, which has no instructions in it and
/// is therefore in the host tests: what an entry means, and whether a range of
/// them lets the kernel touch a program's memory, is checked there.
pub const Entry = pagetable.Entry;
pub const Table = pagetable.Table;
pub const Access = pagetable.Access;
const directoryIndex = pagetable.directoryIndex;

/// A four-megabyte directory entry covering `phys`.
///
/// Separate from `Entry.at` because the frame field counts four-kilobyte
/// pages either way: a large entry names its region with the top ten bits and
/// must leave the rest clear, which is easy to get wrong by hand and cannot be
/// got wrong here.
fn large(phys: usize, rest: Entry) Entry {
    var entry = rest;
    entry.large = true;
    entry.frame = @intCast(phys >> PAGE_SHIFT);
    return entry;
}

const PAGE_SHIFT = pagetable.PAGE_SHIFT;

/// How a user page is mapped.
pub const MapOptions = struct {
    writable: bool = false,
    /// The frame is owned elsewhere and must outlive this mapping.
    shared: bool = false,
    /// Device registers rather than memory. A write to one that sat in the
    /// cache would never reach the device.
    uncached: bool = false,
};

/// The boot page directory. Lives in `.bootdata` so it sits at a physical
/// address the pre-paging code can reach: everything else in the kernel is
/// linked high and is unreachable until CR0.PG is set.
export var boot_page_directory: Table align(PAGE_SIZE) linksection(".bootdata") = @splat(.{});

/// Build the initial mapping and turn paging on.
///
/// Runs before the kernel is reachable at its link addresses, so it must not
/// call anything outside `.text.boot` or touch anything outside `.bootdata`.
pub fn setupBootPaging() linksection(".text.boot") callconv(.c) void {
    const dir: [*]Entry = @ptrFromInt(@intFromPtr(&boot_page_directory));

    // Identity map, so the instruction after `mov cr0` is still fetchable.
    identityInto(dir);

    // The kernel window: 0xC0000000..0xFFFFFFFF linearly onto physical 0.
    // Mapping the whole gigabyte up front means the linear map never has to be
    // extended later, whatever the machine turns out to have; frames that do
    // not exist simply never get handed out by the allocator.
    const kernel_pde_start = KERNEL_VMA / LARGE_PAGE_SIZE;
    const kernel_pde_end = MMIO_BASE / LARGE_PAGE_SIZE;
    var i: usize = 0;
    while (kernel_pde_start + i < kernel_pde_end) : (i += 1) {
        dir[kernel_pde_start + i] = large(i * LARGE_PAGE_SIZE, .{
            .present = true,
            .write = true,
            .global = true,
        });
    }

    asm volatile (
    // CR4.PSE enables 4 MiB pages; CR4.PGE enables the global bit, which
    // keeps kernel mappings in the TLB across an address-space switch.
        \\ movl %%cr4, %%eax
        \\ orl $0x90, %%eax
        \\ movl %%eax, %%cr4
        \\ movl %[dir], %%eax
        \\ movl %%eax, %%cr3
        \\ movl %%cr0, %%eax
        \\ orl $0x80000000, %%eax
        \\ movl %%eax, %%cr0
        :
        : [dir] "r" (@intFromPtr(&boot_page_directory)),
        : .{ .eax = true, .memory = true });
}

/// The page directory, reached through the linear map.
///
/// `boot_page_directory` lives in `.bootdata` and its symbol address is
/// therefore *physical*, correct for `setupBootPaging`, which runs before
/// paging, and wrong for everything after, once the identity mapping is gone.
/// Every post-paging access goes through here.
fn pageDirectory() *Table {
    return @ptrFromInt(physToVirt(@intFromPtr(&boot_page_directory)));
}

/// Give the running address space a kernel-half entry it is missing.
///
/// Every address space copies the kernel half when it is created, so a device
/// mapped after that is absent from every space already running. Rather than
/// track them all and write to each, the entry is fetched the first time it is
/// touched: at most one fault per address space per mapping, and nothing to
/// keep in step.
///
/// Returns whether anything was repaired, which is how the fault handler tells
/// this apart from a real fault at a kernel address.
pub fn syncKernelMapping(addr: usize) bool {
    if (addr < KERNEL_VMA) return false;

    const index = addr / LARGE_PAGE_SIZE;
    const master = pageDirectory();
    if (!master[index].present) return false;

    const running: *Table = @ptrFromInt(physToVirt(readCr3()));
    if (running == master or running[index].present) return false;

    running[index] = master[index];
    flushAll();
    return true;
}

/// Put the identity mapping back, for as long as something has to run at a
/// physical address again.
///
/// Waking from a suspend to memory is the one thing that does: the firmware
/// jumps to a page of low memory with paging off, and the instruction after
/// the one that turns paging back on is fetched from wherever that page
/// already is. So the directory handed to the processor there has to map it
/// where it sits, exactly as boot's did.
///
/// Only the master directory is touched. A program's address space owns its
/// own low half and never sees this; the kernel switches to the master before
/// it sleeps.
pub fn restoreIdentityMapping() void {
    identityInto(pageDirectory());
    flushAll();
}

/// Write the low entries that map physical memory at its own addresses.
///
/// Inline because one of its two callers is `setupBootPaging`, which runs
/// before the kernel is reachable at the addresses it was linked for and so
/// cannot call anything: what is written has to be written where it stands.
inline fn identityInto(dir: [*]Entry) void {
    var i: usize = 0;
    while (i < IDENTITY_MIB / 4) : (i += 1) {
        dir[i] = large(i * LARGE_PAGE_SIZE, .{ .present = true, .write = true });
    }
}

/// Remove the identity mapping. Called once the kernel is executing from its
/// virtual addresses; afterwards the low 3 GiB belongs entirely to user space.
pub fn dropIdentityMapping() void {
    const dir = pageDirectory();
    var i: usize = 0;
    while (i < IDENTITY_MIB / 4) : (i += 1) dir[i] = .{};
    flushAll();
}

pub inline fn flushAll() void {
    asm volatile (
        \\ movl %%cr3, %%eax
        \\ movl %%eax, %%cr3
        ::: .{ .eax = true, .memory = true });
}

pub inline fn invalidatePage(virt: usize) void {
    asm volatile ("invlpg (%[v])"
        :
        : [v] "r" (virt),
        : .{ .memory = true });
}

pub inline fn physToVirt(phys: usize) usize {
    return phys + KERNEL_VMA;
}

/// True when a physical address falls inside the linear map.
///
/// Anything else, device apertures above RAM, needs `mapMmio`, and treating
/// it as linear would silently produce an address in user space.
pub inline fn isLinear(phys: usize) bool {
    return phys < LINEAR_MAP_BYTES;
}

pub inline fn virtToPhys(virt: usize) usize {
    return virt - KERNEL_VMA;
}

/// Index of the first page-directory entry belonging to the kernel.
const KERNEL_PDE_START = KERNEL_VMA / LARGE_PAGE_SIZE;

/// A process address space.
///
/// The kernel half is shared by every address space, the same 4 MiB entries,
/// copied at creation, so a syscall needs no CR3 switch and the kernel is
/// addressable no matter which process is running. Only the low 3 GiB differs
/// between processes. An entry added to the kernel half after a space was
/// created reaches it through `syncKernelMapping` on first touch.
pub const AddressSpace = struct {
    /// Physical address of the page directory.
    pd_phys: usize,

    /// How many pages are mapped into it, which is what a process costs in
    /// memory. Counted here because this is the one place a page enters an
    /// address space: a total kept anywhere else would be a total somebody
    /// forgets to adjust.
    ///
    /// Shared frames are counted too. A segment mapped into two processes is
    /// memory both of them can reach, and a reading that hid it would say a
    /// window manager holding the screen costs nothing.
    mapped_pages: u32 = 0,

    /// The lowest stack page mapped into it. The stack grows down into its
    /// reservation as faults ask for it, and gives pages back once the
    /// pointer has climbed away, so how far down it reaches is state rather
    /// than a constant.
    stack_bottom: usize = 0,

    pub const Error = error{OutOfMemory};

    /// How much memory is mapped into it.
    pub fn mappedBytes(self: AddressSpace) usize {
        return @as(usize, self.mapped_pages) * PAGE_SIZE;
    }

    pub fn create() Error!AddressSpace {
        const pmm = @import("../../kernel/pmm.zig");
        const phys = pmm.allocFrame() catch return error.OutOfMemory;

        const dir: *Table = @ptrFromInt(physToVirt(phys));
        @memset(dir, .{});

        // Share the kernel half. These entries carry the global flag, so they
        // survive the TLB flush that a CR3 reload would otherwise cause.
        const boot = pageDirectory();
        var i = KERNEL_PDE_START;
        while (i < 1024) : (i += 1) dir[i] = boot[i];

        return .{ .pd_phys = phys };
    }

    /// Release every user page and page table this space owns.
    ///
    /// Kernel entries are shared and must not be touched, which is why the loop
    /// stops at KERNEL_PDE_START.
    pub fn destroy(self: *AddressSpace) void {
        const pmm = @import("../../kernel/pmm.zig");
        const dir: *Table = @ptrFromInt(physToVirt(self.pd_phys));

        for (dir[0..KERNEL_PDE_START]) |pde| {
            if (!pde.present) continue;
            const table: *Table = @ptrFromInt(physToVirt(pde.address()));
            for (table) |pte| {
                if (!pte.present) continue;
                // A shared frame is somebody else's; the segment that owns it
                // frees it when its last reference goes.
                if (pte.shared) continue;
                pmm.freeFrame(pte.address());
            }
            pmm.freeFrame(pde.address());
        }

        pmm.freeFrame(self.pd_phys);
        self.pd_phys = 0;
    }

    /// Map one 4 KiB page into the user half.
    ///
    /// Kernel mappings use 4 MiB pages and never come through here; user
    /// mappings need 4 KiB granularity because a process's code, data and stack
    /// are not megabyte-aligned and must not share protection with each other.
    pub fn map(self: *AddressSpace, virt: usize, phys: usize, options: MapOptions) Error!void {
        if (virt >= KERNEL_VMA) return error.OutOfMemory;

        const pmm = @import("../../kernel/pmm.zig");
        const dir: *Table = @ptrFromInt(physToVirt(self.pd_phys));

        const pd_index = directoryIndex(virt);
        const pt_index = pagetable.tableIndex(virt);

        var pde = dir[pd_index];
        if (!pde.present) {
            const table_phys = pmm.allocFrame() catch return error.OutOfMemory;
            const table: *Table = @ptrFromInt(physToVirt(table_phys));
            @memset(table, .{});
            pde = Entry.at(table_phys);
            pde.present = true;
            pde.write = true;
            pde.user = true;
            dir[pd_index] = pde;
        }

        const table: *Table = @ptrFromInt(physToVirt(pde.address()));
        var entry = Entry.at(phys);
        entry.present = true;
        entry.user = true;
        entry.write = options.writable;
        entry.shared = options.shared;
        entry.cache_disable = options.uncached;
        entry.write_through = options.uncached;

        // Only a page that was not there before adds to the total: mapping
        // over an existing one moves what is behind an address rather than
        // costing another page.
        if (!table[pt_index].present) self.mapped_pages += 1;
        table[pt_index] = entry;

        if (isActive(self.*)) invalidatePage(virt);
    }

    /// Take one user page out of the space. The frame is the caller's
    /// business: a shared one belongs to its segment, an owned one to whoever
    /// mapped it. The page table stays, since the next map into it would
    /// only make it again.
    pub fn unmap(self: *AddressSpace, virt: usize) void {
        if (virt >= KERNEL_VMA) return;

        const table = self.tableOf(virt) orelse return;
        const pt_index = pagetable.tableIndex(virt);
        if (!table[pt_index].present) return;
        table[pt_index] = .{};
        self.mapped_pages -= 1;

        if (isActive(self.*)) invalidatePage(virt);
    }

    /// The frame behind a user address, or null where nothing is mapped
    /// there. What a caller handing a page back needs, since the frame is
    /// what goes back to the allocator and the entry is what is cleared.
    pub fn physicalOf(self: *const AddressSpace, virt: usize) ?usize {
        if (virt >= KERNEL_VMA) return null;
        const table = self.tableOf(virt) orelse return null;
        const entry = table[pagetable.tableIndex(virt)];
        return if (entry.present) entry.address() else null;
    }

    /// The page table a user address falls in, if one has been made.
    fn tableOf(self: *const AddressSpace, virt: usize) ?*Table {
        const dir: *Table = @ptrFromInt(physToVirt(self.pd_phys));
        const pde = dir[directoryIndex(virt)];
        if (!pde.present) return null;
        return @ptrFromInt(physToVirt(pde.address()));
    }

    /// Whether the kernel may touch `virt[0..len]` on this space's behalf.
    ///
    /// Every page must be there, reachable from user code, and writable where
    /// the kernel is going to write. Asked before a syscall reads or fills a
    /// caller's buffer: without it a stray pointer faults inside the kernel,
    /// and a fault there stops the machine, which would make every program a
    /// way to halt the system.
    pub fn permits(self: AddressSpace, virt: usize, len: usize, access: Access) bool {
        if (self.pd_phys == 0) return false;
        const dir: *const Table = @ptrFromInt(physToVirt(self.pd_phys));
        return pagetable.walk(linearTable, dir, virt, len, access);
    }

    /// Make this the current address space.
    pub fn activate(self: AddressSpace) void {
        asm volatile ("movl %[pd], %%cr3"
            :
            : [pd] "r" (self.pd_phys),
            : .{ .memory = true });
    }
};

/// A page table read where the kernel can reach it. What `pagetable.walk` is
/// given to follow a directory entry on a running machine.
fn linearTable(phys: usize) *const Table {
    return @ptrFromInt(physToVirt(phys));
}

fn isActive(space: AddressSpace) bool {
    return readCr3() == space.pd_phys;
}

pub fn readCr3() usize {
    return asm volatile ("movl %%cr3, %[out]"
        : [out] "=r" (-> usize),
    );
}

/// The address space the kernel booted with, used by kernel-only threads.
pub fn kernelAddressSpace() AddressSpace {
    return .{ .pd_phys = @intFromPtr(&boot_page_directory) };
}

/// Next free virtual address in the MMIO window.
var mmio_next: usize = MMIO_BASE;

pub const MmioError = error{NoAddressSpace};

/// Map a device aperture into the kernel half and return its virtual address.
///
/// Large pages, so no page tables are needed and the mapping costs one
/// directory entry per 4 MiB. Apertures are naturally large and long-lived,
/// a framebuffer is mapped once at boot and never unmapped, so there is
/// nothing to gain from finer granularity and a TLB entry per 4 KiB to lose.
///
/// Mapped cacheable. Correct for a framebuffer, which behaves like memory;
/// registers that must not be cached will need a PAT- or MTRR-based
/// alternative, and the framebuffer itself wants write-combining eventually
/// (design/00-vibeee.md §8).
/// How the CPU may cache an aperture.
///
/// A framebuffer is memory-like: caching it is what makes drawing affordable.
/// A register block is not, and a write to one that sat in the cache would
/// never reach the device at all.
pub const Caching = enum { cached, uncached };

pub fn mapMmio(phys: usize, len: usize, caching: Caching) MmioError!usize {
    // Where it goes and how much of it there is, worked out in `pagetable.zig`
    // in sixty-four bits: an aperture near the top of the space would
    // otherwise carry these sums past the end of addressing, and the entries
    // written below would name the kernel's own memory.
    const window = pagetable.reserve(mmio_next, phys, len, pagetable.ADDRESS_SPACE) orelse
        return error.NoAddressSpace;

    const dir = pageDirectory();

    var offset: usize = 0;
    while (offset < window.span) : (offset += LARGE_PAGE_SIZE) {
        const pde_index = directoryIndex(window.base + offset);
        dir[pde_index] = large(window.from + offset, .{
            .present = true,
            .write = true,
            .global = true,
            // Registers are not memory: a write to one that sat in the cache
            // would never reach the device.
            .cache_disable = caching == .uncached,
            .write_through = caching == .uncached,
        });
    }

    mmio_next = window.next;
    flushAll();

    // The address of the requested byte, not of the entry it happens to fall
    // in: an aperture is rarely at the start of four megabytes.
    return window.at;
}
