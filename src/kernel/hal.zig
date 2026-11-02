//! THE portability contract.
//!
//! `kernel/` must never import anything from `arch/` directly, it imports this
//! file, and `build.zig` binds the implementation for the target. Porting
//! vibeee to another architecture means implementing exactly what is listed
//! here, and this file is deliberately kept to one readable page so that
//! statement stays true and auditable.
//!
//! See design/00-vibeee.md §3.

const builtin = @import("builtin");

/// The active architecture backend. Adding an architecture means adding a
/// branch here and a directory under src/arch/.
pub const impl = switch (builtin.target.cpu.arch) {
    .x86 => @import("../arch/x86/hal_impl.zig"),
    else => @compileError(
        \\vibeee has no HAL implementation for this architecture.
        \\Implement src/arch/<name>/hal_impl.zig against the interface in
        \\src/kernel/hal.zig and add a branch here.
    ),
};

/// Whether this build has an architecture backend at all.
///
/// False only in the host test build, which compiles the portable parts
/// natively so their tables and algorithms can be checked without an emulator.
/// A module worth testing there guards its hardware access on this, and the
/// guarded code is then never analysed for a target that could not run it.
pub const available: bool = builtin.target.cpu.arch == .x86;

/// Compile-time capability flags. Code that needs port I/O (x86-only) guards
/// on this rather than on the architecture name, so an architecture that grows
/// the capability later does not need every call site edited.
pub const caps = struct {
    /// Whether this architecture can mark a physical range write-combining.
    pub const write_combine: bool = @hasDecl(impl, "writeCombine");
    pub const port_io: bool = @hasDecl(impl, "inb");
    pub const has_ioapic: bool = @hasDecl(impl, "ioapicInit");
    /// Whether this architecture can take its clock from a firmware counter.
    pub const firmware_clock: bool = @hasDecl(impl, "setPmTimerPort");
    /// Whether this architecture can stop with its memory alive and come
    /// back to where it was.
    pub const sleeps_to_memory: bool = @hasDecl(impl, "sleepToMemory");
};

// ---------------------------------------------------------------------------
// Interrupt control
// ---------------------------------------------------------------------------

pub const disableInterrupts = impl.disableInterrupts;
pub const enableInterrupts = impl.enableInterrupts;
/// Disable interrupts, returning the previous state for nested restore.
pub const saveAndDisableInterrupts = impl.saveAndDisableInterrupts;
pub const restoreInterrupts = impl.restoreInterrupts;
/// Park the CPU until the next interrupt. The idle loop's entire body.
pub const idle = impl.idle;
pub const halt = impl.halt;
/// A deliberate invalid opcode, for exercising the exception path on demand.
pub const raiseInvalidOpcode = impl.raiseInvalidOpcode;
/// Reset by triple fault, the last resort that needs no chipset.
pub const resetByTripleFault = impl.resetByTripleFault;

// ---------------------------------------------------------------------------
// Early platform bring-up, in the order the kernel calls them
// ---------------------------------------------------------------------------

/// Descriptor tables, exception vectors, whatever the architecture needs before
/// it can survive a fault. Must leave interrupts disabled.
pub const initCpu = impl.initCpu;
/// Interrupt controller: routing, masking, EOI. Called after initCpu.
pub const initInterruptController = impl.initInterruptController;
/// Install the syscall entry path. After this, user code can trap into the
/// kernel; before it, the syscall vector is a fault like any other.
pub const initSyscalls = impl.initSyscalls;
/// Port access for a process the device manager trusted with it.
pub const loadIoBitmap = impl.loadIoBitmap;
pub const enableIoBitmap = impl.enableIoBitmap;
pub const denyIoPorts = impl.denyIoPorts;

// ---------------------------------------------------------------------------
// Port I/O
//
// A second address space, which some architectures have and others do not: a
// driver needing it guards on `caps.port_io`. Listed here because the
// alternative is a driver reaching into `arch/` for it, which is the one thing
// this file exists to prevent.
// ---------------------------------------------------------------------------

pub const inb = impl.inb;
pub const outb = impl.outb;
pub const inw = impl.inw;
pub const outw = impl.outw;
pub const inl = impl.inl;
pub const outl = impl.outl;
/// A run of sixteen-bit reads or writes on one port, which is how the older
/// disk interfaces move a sector.
pub const insw = impl.insw;
pub const outsw = impl.outsw;
/// A short delay by touching an unused port, for hardware that needs one
/// between accesses.
pub const ioWait = impl.ioWait;

// ---------------------------------------------------------------------------
// Interrupts
// ---------------------------------------------------------------------------

/// Claiming a global interrupt line for a handler, for the driver capability.
pub const InterruptFrame = impl.InterruptFrame;
/// Take a legacy line for a driver the kernel builds in, named for the line
/// the device is wired to rather than for the vector it lands on: which vector
/// that is depends on what the firmware described.
pub const claimLegacyIrq = impl.claimLegacyIrq;
pub const IrqToken = impl.IrqToken;
/// Number of architecture interrupt identifiers representable by the backend.
pub const IRQ_LINE_COUNT = impl.IRQ_LINE_COUNT;
pub const gsiClaimed = impl.gsiClaimed;
pub const claimGsi = impl.claimGsi;
pub const resolveIrq = impl.resolveIrq;
pub const releaseGsi = impl.releaseGsi;
pub const deferIrq = impl.deferIrq;
/// Compare an opaque architecture token with the interrupt being dispatched.
pub const irqMatches = impl.irqMatches;
/// Numeric token identity for diagnostics only.
pub const irqLabel = impl.irqLabel;
/// Make a claimed route deliverable when its architecture deferred that step.
pub const armIrq = impl.armIrq;
pub const irqAwaitingAck = impl.irqAwaitingAck;
pub const acknowledgeIrq = impl.acknowledgeIrq;
/// The interrupt controller's own account of itself, for diagnosis: which
/// vectors are in service, which wait, which arrived level, and the
/// priority deliveries are gated on right now.
pub const interruptsInService = impl.interruptsInService;
pub const interruptsRequested = impl.interruptsRequested;
pub const interruptsLevel = impl.interruptsLevel;
pub const interruptPriority = impl.interruptPriority;

/// Whether the fast syscall path is programmed and usable.
pub const fastSyscallArmed = impl.fastSyscallArmed;
/// Issue a syscall from kernel mode. Self-tests only.
pub const invokeSyscall = impl.invokeSyscall;

// ---------------------------------------------------------------------------
// Memory
// ---------------------------------------------------------------------------

pub const PAGE_SIZE = impl.PAGE_SIZE;
/// Bits of address within a page. Derived, so it cannot disagree with PAGE_SIZE.
pub const PAGE_SHIFT: u5 = @ctz(@as(u32, PAGE_SIZE));
/// Kernel-half base of the linear physical map.
pub const KERNEL_BASE = impl.KERNEL_BASE;
pub const physToVirt = impl.physToVirt;
pub const virtToPhys = impl.virtToPhys;
pub const invalidatePage = impl.invalidatePage;
/// Release the boot-time identity mapping, once the kernel is running from its
/// virtual addresses and no longer needs low addresses to resolve.
pub const dropBootIdentityMapping = impl.dropBootIdentityMapping;
/// A process address space. The kernel half is shared by all of them, so a
/// syscall needs no address-space switch.
pub const AddressSpace = impl.AddressSpace;
/// What the kernel is about to do to a caller's memory, which is what
/// `AddressSpace.permits` answers about.
pub const Access = impl.Access;
/// The address space the kernel booted with, used by kernel-only threads.
pub const kernelAddressSpace = impl.kernelAddressSpace;
/// Build a process's initial stack, with arguments on it in whatever form the
/// architecture's entry convention expects.
pub const setupUserStack = impl.setupUserStack;
/// Drop to user mode. Does not return.
pub const enterUserMode = impl.enterUserMode;
/// Map a device aperture into the kernel half. Needed for anything at a
/// physical address above RAM, which the linear map does not reach.
pub const mapMmio = impl.mapMmio;
/// True when a physical address is reachable through the linear map.
pub const isLinearPhys = impl.isLinearPhys;

// ---------------------------------------------------------------------------
// Threads
// ---------------------------------------------------------------------------

/// Save the outgoing stack pointer through the first argument and resume the
/// context at the second. Returns in the incoming thread.
/// Saved floating-point and SIMD state, switched with the thread that owns it.
pub const FpuState = impl.FpuState;
pub const saveFpu = impl.saveFpu;
pub const restoreFpu = impl.restoreFpu;
pub const initFpuState = impl.initFpuState;

/// Point the CPU at the kernel stack for the next privilege transition.
pub const setKernelStack = impl.setKernelStack;

pub const switchContext = impl.switchContext;
/// Build a stack that `switchContext` can resume into, for a thread that has
/// never run.
pub const initThreadStack = impl.initThreadStack;

// ---------------------------------------------------------------------------
// Time
// ---------------------------------------------------------------------------

/// Monotonic microseconds. Backed by whichever source survived the selection
/// ladder in design §6.5, on the 701 that is HPET if we managed to force-enable
/// it, otherwise the ACPI PM timer. Never the TSC, which halts in idle.
pub const monotonicMicros = impl.monotonicMicros;
pub const tickCount = impl.tickCount;
/// Start the periodic tick. Must follow the interrupt controller.
pub const initTimer = impl.initTimer;

/// Arm the dead-man NMI watchdog where the architecture has one; elsewhere
/// a quiet no-op, because a machine without the mechanism still boots.
pub const armNmiWatchdog = if (@hasDecl(impl, "armNmiWatchdog"))
    impl.armNmiWatchdog
else
    struct {
        fn quiet(_: bool) void {}
    }.quiet;

/// Bytes from the processor's random number generator, where the
/// architecture has one and the processor answers.
pub const processorRandom = if (@hasDecl(impl, "processorRandom"))
    impl.processorRandom
else
    struct {
        fn none(_: []u8) bool {
            return false;
        }
    }.none;

/// The first instruction-set extension user programs were compiled to use
/// that this processor lacks, where the architecture has optional ones.
pub const missingCpuFeature = if (@hasDecl(impl, "missingCpuFeature"))
    impl.missingCpuFeature
else
    struct {
        fn none() ?[]const u8 {
            return null;
        }
    }.none;

/// Stop the machine with its memory alive, and put the processor back
/// together when it wakes. `enter` is the write that stops it, the chipset
/// being somebody else's concern; the answer is whether the machine slept.
///
/// Refused where the architecture has no such state, which is the same
/// answer a machine whose firmware does not offer one gives.
pub const sleepToMemory = if (@hasDecl(impl, "sleepToMemory"))
    impl.sleepToMemory
else
    struct {
        fn refuse(_: *const fn (u32) callconv(.c) void) bool {
            return false;
        }
    }.refuse;

/// Seize the machine on purpose, a few seconds from now, from interrupt
/// context: the test that proves the watchdog's panic path on hardware.
pub const wedgeSoon = if (@hasDecl(impl, "wedgeSoon"))
    impl.wedgeSoon
else
    struct {
        fn quiet() void {}
    }.quiet;
/// Which clock source won the selection ladder, for the boot log.
pub const timerSourceName = impl.timerSourceName;
/// Cheap relative counter, valid only within a scheduling quantum.
pub const cycleCounter = impl.cycleCounter;

// ---------------------------------------------------------------------------
// CPU identity, for logging and for feature gating
// ---------------------------------------------------------------------------

pub const CpuInfo = struct {
    vendor: []const u8,
    brand: []const u8,
    /// Set when the architecture offers a fast syscall entry (SYSENTER/SVC).
    fast_syscall: bool,
    /// Set when frequency scaling exists at all. False on the 701, the
    /// Celeron M has SpeedStep fused off, so there is no governor to write.
    freq_scaling: bool,
};

pub const cpuInfo = impl.cpuInfo;
