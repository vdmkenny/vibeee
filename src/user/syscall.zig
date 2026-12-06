//! Userspace syscall stubs.
//!
//! Thin: each function packs registers and traps. Everything the two sides must
//! agree on, call numbers, flag layouts, wire formats, comes from
//! `lib/syscalls.zig`, which the kernel compiles too, so there is nothing here
//! to keep in sync. `abi.number` resolves a call number at compile time and
//! fails the build on a name that does not exist.

const lib = @import("lib");
const Blended = lib.rgb.Blended;
const abi = lib.syscalls;
const arch = @import("arch/x86/syscall.zig");

/// Hardware access that is an instruction rather than a syscall, scoped to
/// the architecture directory and reached through this layer so nothing
/// else in userspace carries assembly.
pub const ports = @import("arch/x86/ports.zig");
pub const barrier = @import("arch/x86/barrier.zig");
const keymaps = @import("keymaps");

/// Re-exported so call sites say `sys.STDOUT` rather than reaching two modules
/// deep for a constant. One definition, still; this is only the local name.
/// Why a call refused, from the one table that also holds the numbers.
pub const Refusal = abi.Refusal;

/// A call's answer: what it returned, or why it would not.
///
/// The boundary between the two conventions. Below this the answer is a
/// signed word with a negative errno in it, which is what the instruction
/// carries; above it every caller says `try`.
fn checked(result: isize) Refusal!usize {
    if (result >= 0) return @intCast(result);
    return (abi.Errno.of(result) orelse return error.Unknown).toError();
}

pub const STDIN = abi.STDIN;
pub const STDOUT = abi.STDOUT;
pub const STDERR = abi.STDERR;

pub const Timeout = abi.Timeout;
pub const POLL = abi.Timeout.poll;
pub const FOREVER = abi.Timeout.forever;

pub const MAX_PAYLOAD = abi.MAX_PAYLOAD;
pub const MAX_ARGS = abi.MAX_ARGS;
pub const MAX_ENV = abi.MAX_ENV;

pub const Dirent = abi.Dirent;
pub const OpenFlags = abi.OpenFlags;
pub const SpawnFlags = abi.SpawnFlags;
pub const Spawn = abi.Spawn;
pub const Caps = abi.Caps;

// ---------------------------------------------------------------------------
// Entering the kernel
//
// Two ways in, one register convention. `int 0x80` works everywhere; SYSENTER
// skips the IDT lookup, the stack switch and the segment loads, which is most
// of what a syscall costs on this core.
//
// One shape for every call rather than one per arity: the arguments live in
// the same five registers whichever path is taken, so a call that needs fewer
// passes zero for the rest. That costs a register clear and saves ten
// near-identical copies of the trap sequence.
// ---------------------------------------------------------------------------

const Method = enum { unknown, trap, fast };
var method: Method = .unknown;

/// Which way in this process uses.
///
/// Asked once, through the slow path, and asked of the kernel rather than of
/// CPUID: what matters is whether the kernel programmed the fast path's
/// registers, and the capability bit cannot tell a kernel that did from one
/// that did not. Getting that wrong means jumping to nothing.
fn chooseMethod() Method {
    const key = "syscall";
    var answer: [16]u8 = @splat(0);

    const n = trapIn(
        abi.number("sysinfo"),
        @intFromPtr(key.ptr),
        key.len,
        @intFromPtr(&answer),
        answer.len,
        0,
    );

    method = if (n > 0 and answer[0] == 's') .fast else .trap;
    return method;
}

inline fn enter(nr: u32, a0: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    const how = if (method != .unknown) method else chooseMethod();
    return switch (how) {
        .fast => fastIn(nr, a0, a1, a2, a3, a4),
        else => trapIn(nr, a0, a1, a2, a3, a4),
    };
}

inline fn trapIn(nr: u32, a0: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return arch.trap(nr, a0, a1, a2, a3, a4);
}

/// The fast path, SYSENTER, whose contract lives beside the instruction.
inline fn fastIn(nr: u32, a0: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return arch.fast(nr, a0, a1, a2, a3, a4);
}

inline fn syscall0(nr: u32) isize {
    return enter(nr, 0, 0, 0, 0, 0);
}

inline fn syscall1(nr: u32, a0: usize) isize {
    return enter(nr, a0, 0, 0, 0, 0);
}

inline fn syscall3(nr: u32, a0: usize, a1: usize, a2: usize) isize {
    return enter(nr, a0, a1, a2, 0, 0);
}

inline fn syscall4(nr: u32, a0: usize, a1: usize, a2: usize, a3: usize) isize {
    return enter(nr, a0, a1, a2, a3, 0);
}

inline fn syscall5(nr: u32, a0: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return enter(nr, a0, a1, a2, a3, a4);
}

/// How many bytes were taken, which may be fewer than were offered.
pub fn write(handle: u32, bytes: []const u8) Refusal!usize {
    return checked(writeRaw(handle, @intFromPtr(bytes.ptr), bytes.len));
}

/// The same three calls, taking the pointer and the length as numbers.
///
/// For handing the kernel an address no pointer of this language may hold: a
/// null, one nothing is mapped at, one in the kernel's own half, or a length
/// that wraps. Only `probe` wants these, and it wants them because the check
/// on the other side is what is being tested.
pub fn writeRaw(handle: u32, ptr: usize, len: usize) isize {
    return syscall3(abi.number("write"), handle, ptr, len);
}

pub fn openRaw(ptr: usize, len: usize, flags: OpenFlags) isize {
    return syscall3(abi.number("open"), ptr, len, @as(u32, @bitCast(flags)));
}

pub fn statRaw(path: []const u8, ptr: usize, len: usize) isize {
    return syscall4(abi.number("stat"), @intFromPtr(path.ptr), path.len, ptr, len);
}

/// A receive whose message is an address rather than a message, for naming one
/// no message could sit at. Polls rather than waits, so a kernel that failed to
/// refuse the address answers instead of hanging.
pub fn recvRaw(handle: usize, msg: usize, token: usize) isize {
    return syscall4(abi.number("recv"), handle, msg, token, abi.Timeout.poll);
}

/// How many bytes arrived. Nought is the end of what there is to read, which
/// is a different answer from a refusal and now says so.
pub fn read(handle: u32, buf: []u8) Refusal!usize {
    return checked(readRaw(handle, @intFromPtr(buf.ptr), buf.len));
}

pub fn readRaw(handle: u32, ptr: usize, len: usize) isize {
    return syscall3(abi.number("read"), handle, ptr, len);
}

pub fn log(bytes: []const u8) Refusal!void {
    _ = try checked(syscall3(abi.number("log"), @intFromPtr(bytes.ptr), bytes.len, 0));
}

pub fn getpid() isize {
    return syscall0(abi.number("getpid"));
}

/// Report that the boot reached a usable state. Init's call: it stands the
/// kernel's boot watchdog down before it ends the boot with a panic screen.
pub fn bootOk() Refusal!void {
    _ = try checked(syscall0(abi.number("boot_ok")));
}

/// End every other process and wait for them to exit. Returns how many
/// threads were still exiting when the wait ended, or a negative errno.
/// Ask the kernel to end every other process, answering with how many would
/// not go.
pub fn stopAll() Refusal!usize {
    return checked(syscall0(abi.number("stop_all")));
}

pub fn yield() void {
    _ = syscall0(abi.number("yield"));
}

pub fn sleepMicros(us: usize) void {
    _ = syscall1(abi.number("sleep_us"), us);
}

/// Fill `into` with unpredictable bytes, and say whether the machine has heard
/// enough for them to be unguessable.
///
/// The kernel collects the gaps between interrupts, which vary with everything
/// the machine is doing, and seeds a stream cipher from them. Early in a boot
/// too little has been collected: the buffer is still filled, and still differs
/// from every other draw, but the answer is `false`. A caller keeping a secret
/// has to check it; a caller wanting a number nobody else picked does not.
pub fn random(into: []u8) bool {
    return syscall2(abi.number("random"), @intFromPtr(into.ptr), into.len) > 0;
}

/// Add to the pool the kernel draws from. Needs the `driver` capability, and
/// is for a server holding a source the kernel cannot see for itself.
pub fn randomStir(bytes: []const u8) void {
    _ = syscall2(abi.number("random_stir"), @intFromPtr(bytes.ptr), bytes.len);
}

pub fn clockMicros() u64 {
    var out: u64 = 0;
    _ = syscall1(abi.number("clock_us"), @intFromPtr(&out));
    return out;
}

/// Wall-clock microseconds since 1970-01-01 UTC, or null if the clock has
/// never been set. Null rather than zero so a caller cannot mistake an unset
/// clock for a real timestamp.
pub fn realtimeMicros() ?i64 {
    var out: i64 = 0;
    if (syscall1(abi.number("realtime_us"), @intFromPtr(&out)) < 0) return null;
    return out;
}

/// Set the wall clock. Needs the `time` capability; answers false without it.
///
/// `source` is a short name for where the time came from, which the kernel
/// puts in its log: a machine whose clock jumped should be able to say what
/// moved it.
pub fn setRealtimeMicros(epoch_us: i64, source: []const u8) bool {
    var value = epoch_us;
    return syscall3(
        abi.number("realtime_set"),
        @intFromPtr(&value),
        @intFromPtr(source.ptr),
        source.len,
    ) >= 0;
}

fn syscall2(nr: u32, a0: usize, a1: usize) isize {
    return enter(nr, a0, a1, 0, 0, 0);
}

pub fn open(path: []const u8, flags: OpenFlags) Refusal!u32 {
    return @intCast(try checked(openRaw(@intFromPtr(path.ptr), path.len, flags)));
}

pub fn unlink(path: []const u8) Refusal!void {
    _ = try checked(unlinkRaw(path));
}

/// Remove an empty directory.
pub fn rmdir(path: []const u8) Refusal!void {
    _ = try checked(syscall2(abi.number("rmdir"), @intFromPtr(path.ptr), path.len));
}

pub fn unlinkRaw(path: []const u8) isize {
    return syscall2(abi.number("unlink"), @intFromPtr(path.ptr), path.len);
}

/// Give a handle back.
///
/// No answer to act on: the handle is gone whether or not the last write
/// reached the disk, and every caller here closes in a `defer`, where there is
/// nothing to be done about it either way. The C library, which has to hand
/// the number back, and the self-test, which closes a handle nobody holds on
/// purpose, use `closeRaw`.
pub fn close(handle: usize) void {
    _ = closeRaw(handle);
}

pub fn closeRaw(handle: usize) isize {
    return syscall1(abi.number("close"), handle);
}

/// Move within a file, answering with where it now is.
pub fn seek(handle: u32, offset: isize, whence: usize) Refusal!usize {
    return checked(seekRaw(handle, offset, whence));
}

pub fn seekRaw(handle: usize, offset: isize, whence: usize) isize {
    return syscall3(abi.number("seek"), handle, @bitCast(offset), whence);
}

/// One entry's bytes, or nought once the listing has ended.
pub fn readdir(handle: u32, buf: []u8) Refusal!usize {
    return checked(syscall3(abi.number("readdir"), handle, @intFromPtr(buf.ptr), buf.len));
}

pub fn stat(path: []const u8, buf: []u8) Refusal!usize {
    return checked(statRaw(path, @intFromPtr(buf.ptr), buf.len));
}

/// Where a seek starts from. One is the current place, which is what a
/// caller asking only whether a handle can seek at all uses.
pub const SEEK_SET: usize = @backingInt(abi.Whence.start);
pub const SEEK_CUR: usize = @backingInt(abi.Whence.current);
pub const SEEK_END: usize = @backingInt(abi.Whence.end);

/// Whether a handle is something a seek can move within. A console is not,
/// which is how a program tells one from a file.
pub fn seekable(handle: u32) bool {
    _ = seek(handle, 0, SEEK_CUR) catch return false;
    return true;
}

/// Pack arguments and run a program, returning its exit status.
var spawn_buf: [1024]u8 = undefined;

pub fn spawn(path: []const u8, args: []const []const u8) Refusal!u32 {
    return spawnWith(path, args, .{});
}

/// Start a program without waiting; returns its process id.
pub fn spawnDetached(path: []const u8, args: []const []const u8) Refusal!u32 {
    return spawnWith(path, args, .{ .detached = true });
}

pub const Exited = struct { pid: u32, status: i32 };

/// Collect a child that has exited. `pid` of 0 takes whichever exits first.
pub fn wait(pid: u32, timeout_us: usize) ?Exited {
    var status: i32 = 0;
    const got = syscall3(abi.number("wait"), pid, timeout_us, @intFromPtr(&status));
    if (got < 0) return null;
    return .{ .pid = @intCast(got), .status = status };
}

/// Start a program with its standard streams bound to handles of the caller's
/// choosing. What a terminal emulator uses; everything else wants `spawn`.
/// Start a program, telling it what its parent knows.
///
/// The environment is packed the way the arguments are, because it is the
/// same thing: a list of strings.
pub fn spawnEnv(
    path: []const u8,
    args: []const []const u8,
    environment: []const []const u8,
    options: abi.Spawn,
) Refusal!u32 {
    var carried = options;
    if (environment.len != 0) {
        const packed_bytes = abi.Argv.pack(environment, &env_buf) catch return error.Invalid;
        carried.env = @intFromPtr(&env_buf);
        carried.env_len = @intCast(packed_bytes);
    }
    return spawnStreams(path, args, carried);
}

var env_buf: [1024]u8 = undefined;

/// Start a program, answering with its process id.
///
/// Arguments that will not fit the block the kernel is handed are refused
/// here, before the call: too many of them, or too long, is a request this
/// side cannot make rather than one the kernel turned down.
pub fn spawnStreams(path: []const u8, args: []const []const u8, options: abi.Spawn) Refusal!u32 {
    const n = abi.Argv.pack(args, &spawn_buf) catch return error.Invalid;
    return @intCast(try checked(syscall5(
        abi.number("spawn"),
        @intFromPtr(path.ptr),
        path.len,
        @intFromPtr(&spawn_buf),
        n,
        @intFromPtr(&options),
    )));
}

fn spawnWith(path: []const u8, args: []const []const u8, flags: SpawnFlags) Refusal!u32 {
    return spawnStreams(path, args, .{ .flags = @bitCast(flags) });
}

/// Start a program in a directory of the caller's choosing, and do not wait.
///
/// For a program that was opened rather than typed: it belongs where it was
/// opened from, which is where whatever it keeps beside itself is. Refused
/// when `where` is not a directory, rather than started somewhere it cannot
/// read from, which would look like the program itself failing.
pub fn spawnDetachedIn(path: []const u8, args: []const []const u8, where: []const u8) Refusal!u32 {
    return spawnStreams(path, args, .{
        .flags = @bitCast(SpawnFlags{ .detached = true }),
        .cwd = @intFromPtr(where.ptr),
        .cwd_len = @intCast(where.len),
    });
}

pub const IrqError = error{
    /// The caller is not a driver. Capabilities come down the process tree,
    /// so this means nothing above it granted one.
    Denied,
    /// Something already answers for the line, in the kernel or outside it.
    Busy,
    /// Not a line this machine has, or not one the controller can route.
    NoLine,
    OutOfMemory,
};

/// Take a device interrupt line. The handle can be passed to `waitMany`, and
/// the line stays masked until the first wait.
pub fn irqAttach(gsi: u32) IrqError!u32 {
    const handle = syscall1(abi.number("irq_attach"), gsi);
    if (handle >= 0) return @intCast(handle);

    return switch (-handle) {
        @backingInt(abi.Errno.perm) => error.Denied,
        @backingInt(abi.Errno.busy) => error.Busy,
        @backingInt(abi.Errno.inval) => error.NoLine,
        else => error.OutOfMemory,
    };
}

/// Map a device's registers into this process. Needs the driver capability.
pub fn mapDevice(phys: lib.Phys, len: usize) ?[*]volatile u32 {
    const at = syscall3(abi.number("map_device"), phys.addr(), len, 0);
    return if (at < 0) null else @ptrFromInt(@as(usize, @intCast(at)));
}

/// Physically contiguous DMA memory. Returns the handle to map with `shmMap`
/// and writes the physical base to `physOut`. Needs the driver capability.
/// Become the console's foreground: from now on only this process and its
/// children render there; other processes' lines go to the log ring alone.
pub fn consoleClaim() Refusal!void {
    _ = try checked(syscall1(abi.number("console_claim"), 0));
}

/// One dword of PCI configuration space, read through the kernel: the two
/// configuration ports are one shared index pair, and the kernel is the one
/// place an access cannot be interleaved with another process's.
pub fn pciRead(location: u32, offset: u8) u32 {
    return @bitCast(@as(i32, @truncate(syscall2(abi.number("pci_read"), location, offset))));
}

pub fn pciWrite(location: u32, offset: u8, value: u32) void {
    _ = syscall3(abi.number("pci_write"), location, offset, value);
}

/// Tell the kernel this process now drives the PCI device, so its table says
/// driven rather than matched and nothing else probes it as free.
pub fn claimDevice(location: lib.pci.Location) Refusal!void {
    _ = try checked(syscall3(abi.number("claim_device"), location.bus, location.device, location.function));
}

pub fn releaseDevice(location: lib.pci.Location) Refusal!void {
    _ = try checked(syscall3(abi.number("release_device"), location.bus, location.device, location.function));
}

/// Walk the PCI bus again, so the kernel's table says what is on it now.
/// What a device switched on after the boot needs: the bus announces nothing,
/// so somebody has to look.
pub fn pciRescan() Refusal!void {
    _ = try checked(syscall1(abi.number("pci_rescan"), 0));
}

/// A run of physically contiguous memory a device can be pointed at,
/// answering with the handle and writing where it sits into `physOut`.
pub fn dmaAlloc(size: usize, physOut: *lib.Phys) Refusal!u32 {
    return @intCast(try checked(syscall2(abi.number("dma_alloc"), size, @intFromPtr(physOut))));
}

/// Offer a volume the kernel's filesystems can mount, served from here.
/// `info` carries the geometry in and the handles back.
/// Offer the kernel a volume served from here, answering with its number.
pub fn volumeAttach(name: []const u8, info: *lib.volume.Attach) Refusal!u32 {
    return @intCast(try checked(syscall3(
        abi.number("volume_attach"),
        @intFromPtr(name.ptr),
        name.len,
        @intFromPtr(info),
    )));
}

/// Take the next request on a volume this process serves, or answer that
/// there is none. Never blocks: the doorbell is what waits.
pub fn volumeNext(volume: usize, into: *lib.volume.Request) bool {
    return syscall2(abi.number("volume_next"), volume, @intFromPtr(into)) == 1;
}

/// Answer a request, waking whatever asked for it.
pub fn volumeDone(volume: usize, tag: u16, status: lib.volume.Status, sectors: u32) void {
    _ = syscall4(abi.number("volume_done"), volume, tag, @backingInt(status), sectors);
}

/// Withdraw a volume, failing everything still waiting on it.
pub fn volumeDetach(volume: usize) void {
    _ = syscall1(abi.number("volume_detach"), volume);
}

pub const KeyReport = abi.KeyReport;
pub const PointerReport = abi.PointerReport;

/// Report keys from a keyboard this process drives. What they mean is
/// worked out where every keyboard's keys are.
pub fn keyPost(keys: []const abi.KeyReport) Refusal!void {
    _ = try checked(syscall2(abi.number("key_post"), @intFromPtr(keys.ptr), keys.len));
}

/// Report movement from a pointing device this process drives.
pub fn pointerPost(reports: []const abi.PointerReport) Refusal!void {
    _ = try checked(syscall2(abi.number("pointer_post"), @intFromPtr(reports.ptr), reports.len));
}

/// Allow this process to use a range of I/O ports directly. Needs the driver
/// capability; grants last until the process exits.
pub fn ioportGrant(base: u16, count: usize) Refusal!void {
    _ = try checked(syscall3(abi.number("ioport_grant"), base, count, 0));
}

/// Say the device has been serviced, so its line may fire again.
/// End a service pass. `found` says whether the pass serviced anything,
/// which on a shared line is what wakes the other owners to look again.
pub fn irqAck(handle: u32, found: bool) void {
    _ = syscall2(abi.number("irq_ack"), handle, @intFromBool(found));
}

pub const Pipe = struct { read: u32, write: u32 };

/// Create a pipe. The read end can be passed to `waitMany`.
pub const TtyMode = abi.TtyMode;

/// Choose how the console delivers what is typed, returning the mode that was
/// in effect so a caller can put it back.
pub fn ttyMode(wanted: TtyMode) TtyMode {
    const was = syscall1(abi.number("tty_mode"), @backingInt(wanted));
    return if (was < 0) .cooked else @fromBackingInt(@intCast(@as(u32, @intCast(was))));
}

pub fn pipe() ?Pipe {
    var ends: [2]u32 = .{ 0, 0 };
    if (syscall1(abi.number("pipe"), @intFromPtr(&ends)) < 0) return null;
    return .{ .read = ends[0], .write = ends[1] };
}

/// Ask the display adapter for a mode.
pub fn setMode(width: u16, height: u16, bpp: u8) Refusal!void {
    _ = try checked(syscall3(abi.number("set_mode"), width, height, bpp));
}

pub fn mkdir(path: []const u8) Refusal!void {
    _ = try checked(mkdirRaw(path));
}

pub fn mkdirRaw(path: []const u8) isize {
    return syscall3(abi.number("mkdir"), @intFromPtr(path.ptr), path.len, 0);
}

pub fn chdir(path: []const u8) Refusal!void {
    _ = try checked(chdirRaw(path));
}

pub fn chdirRaw(path: []const u8) isize {
    return syscall3(abi.number("chdir"), @intFromPtr(path.ptr), path.len, 0);
}

/// The working directory, as bytes written into `buf`.
pub fn getcwd(buf: []u8) Refusal!usize {
    return checked(getcwdRaw(buf));
}

pub fn getcwdRaw(buf: []u8) isize {
    return syscall3(abi.number("getcwd"), @intFromPtr(buf.ptr), buf.len, 0);
}

/// What the kernel says under `key`, as bytes written into `buf`. Refuses a
/// key it has no answer for, which is a different thing from an empty one.
pub fn sysinfo(key: []const u8, buf: []u8) Refusal!usize {
    return checked(syscall4(abi.number("sysinfo"), @intFromPtr(key.ptr), key.len, @intFromPtr(buf.ptr), buf.len));
}

/// Where a reader of the machine's record has got to.
pub const LogCursor = abi.LogCursor;

/// What the record has gained since `cursor` last looked, written into
/// `buf`. Answers at once whether or not there is anything.
pub fn logRead(cursor: *LogCursor, buf: []u8) Refusal!usize {
    return checked(syscall3(
        abi.number("log_read"),
        @intFromPtr(cursor),
        @intFromPtr(buf.ptr),
        buf.len,
    ));
}

/// A handle signalled whenever the record grows, so a follower waits
/// rather than asking again.
pub fn logWatch() Refusal!u32 {
    return @intCast(try checked(syscall0(abi.number("log_watch"))));
}

/// A cursor standing at the end of the record, for a follower that wants
/// what happens next rather than what has already happened.
///
/// Asked for rather than computed: a position past the end is taken back
/// to the end, so one read of nothing says where the end is.
pub fn logEnd() LogCursor {
    var cursor = LogCursor{ .at = ~@as(u64, 0) };
    var nothing: [1]u8 = undefined;
    _ = logRead(&cursor, &nothing) catch return .{};
    cursor.missed = 0;
    return cursor;
}

pub const POWER_OFF = 0;
pub const REBOOT = 1;
pub const HALT = 2;

/// Flush and unmount everything, and come back.
///
/// For a caller that will finish the shutdown itself: entering a sleep state
/// properly means evaluating the firmware's own methods, which is `platd`'s
/// job. Nothing is mounted afterwards.
pub fn quiesce() Refusal!void {
    _ = try checked(syscall0(abi.number("quiesce")));
}

/// An event that fires whenever the machine has woken from a suspend.
///
/// What a service driving hardware waits on: its devices came back at their
/// reset values, and taking them again is the driver's own to do.
pub fn watchWake() Refusal!u32 {
    return @intCast(try checked(syscall0(abi.number("wake_watch"))));
}

/// An event that fires once the boot medium's own volumes are all mounted.
/// `error.NoSuchFile` when none is still to come.
pub fn watchMedium() Refusal!u32 {
    return @intCast(try checked(syscall0(abi.number("medium_watch"))));
}

/// Suspend the machine to memory and come back when it wakes.
///
/// True if it slept, false if the machine would not. Fails with ENODEV where
/// the firmware names no such state. The caller keeps running either way, and
/// so does everything else: quieting a device before the sleep and waking it
/// afterwards is each driver's own business.
pub fn suspendToMemory() Refusal!bool {
    return try checked(syscall0(abi.number("suspend_to_memory"))) != 0;
}

pub fn shutdown(action: usize) noreturn {
    _ = syscall1(abi.number("shutdown"), action);
    unreachable;
}

/// End another process now, or ask it to end by raising the quit event it
/// watches. Asking one that watches nothing fails with ENOTCONN, which is the
/// caller's cue to end it.
pub fn kill(pid: u32, how: abi.Ending) Refusal!void {
    _ = try checked(killRaw(pid, how));
}

pub fn killRaw(pid: u32, how: abi.Ending) isize {
    return syscall2(abi.number("kill"), pid, @backingInt(how));
}

/// Whether a process is still running. Process ids are not reused, so a
/// false answer is final. Needs no capability.
pub fn alive(pid: u32) bool {
    return killRaw(pid, .probe) != abi.Errno.noent.value();
}

pub fn exit(status: usize) noreturn {
    _ = syscall1(abi.number("exit"), status);
    unreachable;
}

// ---------------------------------------------------------------------------
// IPC
// ---------------------------------------------------------------------------

/// Make an open file exactly this long.
pub fn ftruncate(handle: usize, size: usize) isize {
    return syscall2(abi.number("ftruncate"), handle, size);
}

/// Attach a volume at a path.
pub fn mount(device: []const u8, path: []const u8, flags: abi.MountFlags) Refusal!void {
    _ = try checked(syscall5(
        abi.number("mount"),
        @intFromPtr(device.ptr),
        device.len,
        @intFromPtr(path.ptr),
        path.len,
        @as(u32, @bitCast(flags)),
    ));
}

/// Detach the volume at a path, flushing it first.
pub fn unmount(path: []const u8) Refusal!void {
    _ = try checked(syscall2(abi.number("unmount"), @intFromPtr(path.ptr), path.len));
}

/// Check a mounted volume against itself, repairing what can be repaired.
pub fn checkVolume(path: []const u8, flags: abi.CheckFlags) Refusal!abi.CheckReport {
    var report: abi.CheckReport = .{};
    _ = try checked(syscall4(
        abi.number("check_volume"),
        @intFromPtr(path.ptr),
        path.len,
        @intFromPtr(&report),
        @as(u32, @bitCast(flags)),
    ));
    return report;
}

/// Make a new filesystem on a volume, destroying what is on it.
pub fn formatVolume(device: []const u8, flags: abi.FormatFlags) Refusal!void {
    _ = try checked(syscall3(
        abi.number("format_volume"),
        @intFromPtr(device.ptr),
        device.len,
        @as(u32, @bitCast(flags)),
    ));
}

/// Extend the filesystem on a volume over the whole of it.
pub fn growVolume(device: []const u8) Refusal!abi.GrowReport {
    var report: abi.GrowReport = .{};
    _ = try checked(syscall3(
        abi.number("grow_volume"),
        @intFromPtr(device.ptr),
        device.len,
        @intFromPtr(&report),
    ));
    return report;
}

/// Choose which keyboard layout the keys mean.
pub fn setKeymap(layout: keymaps.Name) Refusal!void {
    _ = try checked(syscall1(abi.number("set_keymap"), @backingInt(layout)));
}

/// Move a file, replacing whatever is at the destination. Within one volume.
/// Give a file a different name, refusing when the two are not on one volume:
/// a rename is a directory edit, and across volumes there is nothing to edit.
pub fn rename(from: []const u8, to: []const u8) Refusal!void {
    _ = try checked(renameRaw(from, to));
}

pub fn renameRaw(from: []const u8, to: []const u8) isize {
    return syscall4(
        abi.number("rename"),
        @intFromPtr(from.ptr),
        from.len,
        @intFromPtr(to.ptr),
        to.len,
    );
}

/// An event that fires when something happens, for a program with more than
/// one thing to listen to and no business asking each in turn.
pub const Watchable = abi.Watchable;

pub fn watch(what: Watchable) Refusal!u32 {
    return @intCast(try checked(syscall1(abi.number("watch"), @backingInt(what))));
}

pub fn eventCreate() Refusal!u32 {
    return @intCast(try checked(syscall0(abi.number("event_create"))));
}

/// A broadcast: one thing this process tells, and every listener hears on
/// an event of its own. For a service whose watchers are several, as an
/// event releases one waiter per signal.
pub fn broadcastCreate() Refusal!u32 {
    return @intCast(try checked(syscall0(abi.number("broadcast_create"))));
}

/// A new listener's event, to hand to a watcher and then close: the
/// broadcast keeps its own hold, and forgets the event once nobody else
/// holds it.
pub fn broadcastListen(handle: u32) Refusal!u32 {
    return @intCast(try checked(syscall1(abi.number("broadcast_listen"), handle)));
}

/// Wake every listener.
pub fn broadcastSignal(handle: u32) void {
    _ = syscall1(abi.number("broadcast_signal"), handle);
}

/// Wake whoever is waiting on it.
///
/// No answer: the only way this refuses is a handle that is not an event or
/// is not this process's, which is a mistake in the program rather than a
/// condition to act on. The self-test, which signals one it may only read,
/// asks for the number.
pub fn eventSignal(handle: u32) void {
    _ = eventSignalRaw(handle);
}

pub fn eventSignalRaw(handle: usize) isize {
    return syscall1(abi.number("event_signal"), handle);
}

/// Block until one of `handles` is signalled; returns which. This is the only
/// way a program stops running without spinning.
/// Which of `handles` woke, by its place in the list. Refuses when the wait
/// timed out with nothing signalled, which is the answer a caller polling
/// several things acts on most.
pub fn waitMany(handles: []const u32, timeout_us: usize) Refusal!usize {
    return checked(syscall3(abi.number("wait_many"), @intFromPtr(handles.ptr), handles.len, timeout_us));
}

/// Wait on one event. Refuses when the wait ran out with nothing signalled.
pub fn eventWait(handle: u32, timeout_us: usize) Refusal!void {
    const one = [_]u32{handle};
    _ = try waitMany(&one, timeout_us);
}

/// Publish a service under `name`, returning the serving end of its channel.
/// The serving end of a channel under `name`, for whoever registers it.
pub fn svcRegister(name: []const u8) Refusal!u32 {
    return @intCast(try checked(syscall2(abi.number("svc_register"), @intFromPtr(name.ptr), name.len)));
}

/// A channel to the service registered under `name`.
pub fn svcConnect(name: []const u8) Refusal!u32 {
    return @intCast(try checked(syscall2(abi.number("svc_connect"), @intFromPtr(name.ptr), name.len)));
}

pub const Message = abi.Message;

/// Send a request and block until the reply arrives.
///
/// `reply_out` receives the whole reply message, including any handles the
/// server sent: a segment handle arrives as a number valid in this process.
/// Send a request and wait for its answer, which lands in `reply_out`.
pub fn callMsg(handle: u32, request: *const Message, reply_out: *Message) Refusal!void {
    _ = try checked(syscall4(
        abi.number("call"),
        handle,
        @intFromPtr(request),
        @intFromPtr(reply_out),
        call_patience_us,
    ));
}

/// How long every call this process makes waits for its answer, in
/// microseconds; zero is no limit, which is the default. A process that
/// must stay responsive, such as the desktop, sets one, so a service that
/// stops answering fails its calls instead of stopping it as well.
var call_patience_us: usize = 0;

pub fn setCallPatience(micros: usize) void {
    call_patience_us = micros;
}

pub fn callPatience() usize {
    return call_patience_us;
}

/// The common case: bytes out, bytes back, no handles.
pub fn call(handle: usize, request: []const u8, reply_buf: []u8) isize {
    const msg = Message.init(request, &.{});
    var answer: Message = .{};

    const n = callMsg(handle, &msg, &answer);
    if (n < 0) return n;

    const got = @min(@as(usize, @intCast(n)), reply_buf.len);
    @memcpy(reply_buf[0..got], answer.data[0..got]);
    return @intCast(got);
}

pub const Request = struct { len: usize, token: u32 };

/// Block until a request arrives on a served channel.
pub fn recv(handle: usize, msg: *Message, timeout_us: usize) ?Request {
    var token: u32 = 0;
    const n = syscall4(
        abi.number("recv"),
        handle,
        @intFromPtr(msg),
        @intFromPtr(&token),
        timeout_us,
    );
    if (n < 0) return null;
    return .{ .len = @intCast(n), .token = token };
}

/// Answer a request. No value: what comes back is whether the channel took
/// it, and a server that has already built its answer has nothing else to
/// send if it did not.
pub fn replyMsg(handle: u32, token: u32, msg: *const Message) Refusal!void {
    _ = try checked(syscall3(abi.number("reply"), handle, token, @intFromPtr(msg)));
}

/// Reply, and let go of the handles the reply carried: for handles made to
/// be handed on, as a broadcast's listening event is, which this side has
/// no use for once sent. Sending retains, so the receiver keeps its own.
pub fn replyGiving(handle: u32, token: u32, msg: *const Message) Refusal!void {
    defer for (msg.handles[0..msg.handle_count]) |given| close(given);
    return replyMsg(handle, token, msg);
}

pub fn reply(handle: u32, token: u32, payload: []const u8) Refusal!void {
    const msg = Message.init(payload, &.{});
    return replyMsg(handle, token, &msg);
}

// ---------------------------------------------------------------------------
// Shared memory
// ---------------------------------------------------------------------------

pub const PointerEvent = abi.PointerEvent;
pub const Buttons = abi.Buttons;

/// Read pending pointer events, blocking until there is at least one.
pub fn pointerRead(buf: []PointerEvent, timeout_us: usize) []PointerEvent {
    const n = syscall3(
        abi.number("pointer_read"),
        @intFromPtr(buf.ptr),
        buf.len * @sizeOf(PointerEvent),
        timeout_us,
    );
    if (n <= 0) return buf[0..0];
    return buf[0..@divTrunc(@as(usize, @intCast(n)), @sizeOf(PointerEvent))];
}

pub const MapFlags = abi.MapFlags;
pub const DisplayInfo = abi.DisplayInfo;
pub const KeyEvent = abi.KeyEvent;
pub const MountFlags = abi.MountFlags;

/// Why a syscall said no, for a tool that has to tell somebody.
pub const reasonOf = abi.reasonOf;
pub const Errno = abi.Errno;
pub const KeyCode = abi.KeyCode;
pub const Modifiers = abi.Modifiers;

/// Take the screen. Returns a handle to the scanout buffer, which maps like
/// any other segment, or null if something else already owns it.
pub const DisplayError = error{
    /// Nothing to take: the console is in text mode.
    NoDisplay,
    /// Something else already owns it.
    Busy,
    OutOfMemory,
};

/// Take the display. The error says which of the two ordinary reasons it
/// failed, because "no" and "not yet" call for different things from whoever
/// is reading the message.
pub fn displayAcquire(info: *DisplayInfo) DisplayError!isize {
    const handle = syscall1(abi.number("display_acquire"), @intFromPtr(info));
    if (handle >= 0) return handle;

    return switch (-handle) {
        @backingInt(abi.Errno.noent) => error.NoDisplay,
        @backingInt(abi.Errno.busy) => error.Busy,
        else => error.OutOfMemory,
    };
}

/// The display's own pointer, where the adapter carries one.
///
/// A plane the display engine composites as it reads the screen out, so
/// moving it costs a call and no drawing at all. Whether there is one is in
/// `DisplayInfo.caps`; a compositor without one draws its pointer itself.
pub const Cursor = struct {
    /// Give it its picture: `wide` pixels across, with the point it is placed
    /// by at `hot_x`, `hot_y` within it.
    pub fn image(picture: []const Blended, wide: u16, hot_x: u8, hot_y: u8) Refusal!void {
        _ = try checked(syscall5(
            abi.number("cursor_image"),
            @intFromPtr(picture.ptr),
            picture.len * @sizeOf(Blended),
            wide,
            hot_x,
            hot_y,
        ));
    }

    /// Put its point at `x`, `y` on the screen.
    pub fn move(x: i32, y: i32) Refusal!void {
        _ = try checked(syscall3(
            abi.number("cursor_move"),
            @bitCast(@as(isize, x)),
            @bitCast(@as(isize, y)),
            1,
        ));
    }

    /// Take it off the screen.
    pub fn off() Refusal!void {
        _ = try checked(syscall3(abi.number("cursor_move"), 0, 0, 0));
    }
};

/// Read raw key events, claiming the keyboard from the line discipline.
///
/// Null when the keyboard belongs to another program, which is a different
/// thing from an empty answer: nothing to read yet is worth waiting through,
/// and a keyboard that is not yours never will be.
pub fn keyRead(buf: []KeyEvent, timeout_us: usize) ?[]KeyEvent {
    const n = syscall3(
        abi.number("key_read"),
        @intFromPtr(buf.ptr),
        buf.len * @sizeOf(KeyEvent),
        timeout_us,
    );
    if (n == -@as(isize, @backingInt(abi.Errno.busy))) return null;
    if (n <= 0) return buf[0..0];
    return buf[0..@divTrunc(@as(usize, @intCast(n)), @sizeOf(KeyEvent))];
}

/// The same read, answering with the number the kernel gave rather than with
/// what it meant. For asking whether the keyboard is refused, and why.
pub fn keyReadRaw(buf: []KeyEvent, timeout_us: usize) isize {
    return syscall3(
        abi.number("key_read"),
        @intFromPtr(buf.ptr),
        buf.len * @sizeOf(KeyEvent),
        timeout_us,
    );
}

/// How many bytes a segment holds, for whoever was handed it and told what it
/// contains: the size is the kernel's word where the contents are the sender's.
pub fn shmSize(handle: usize) ?usize {
    const n = syscall1(abi.number("shm_size"), handle);
    return if (n < 0) null else @intCast(n);
}

/// Everything written so far, on its medium. Called after replacing a file
/// that must not be lost, not after every write.
pub fn fsync(handle: u32) Refusal!void {
    _ = try checked(fsyncRaw(handle));
}

pub fn fsyncRaw(handle: usize) isize {
    return syscall1(abi.number("fsync"), handle);
}

pub fn sync() bool {
    return syscall0(abi.number("sync")) >= 0;
}

/// Allocate a shared-memory segment. Pass the handle over a channel to share it.
pub fn shmCreate(size: usize) Refusal!u32 {
    return @intCast(try checked(syscall1(abi.number("shm_create"), size)));
}

/// Map a segment into this process, returning its address.
pub fn shmMap(handle: usize, flags: MapFlags) ?[*]u8 {
    const at = syscall2(abi.number("shm_map"), handle, @as(u32, @bitCast(flags)));
    if (at < 0) return null;
    return @ptrFromInt(@as(usize, @intCast(at)));
}

/// Take a mapping out of this process, by any address within it. The
/// segment lives on for as long as a handle or another mapping holds it.
/// Give a mapping back. No answer: the address was this process's mapping or
/// it was not, and a caller unmapping what it mapped cannot be told anything
/// it can act on. The self-test, which unmaps an address nobody mapped, asks
/// for the number.
pub fn shmUnmap(at: [*]const u8) void {
    _ = shmUnmapRaw(at);
}

pub fn shmUnmapRaw(at: [*]const u8) isize {
    return syscall1(abi.number("shm_unmap"), @intFromPtr(at));
}
