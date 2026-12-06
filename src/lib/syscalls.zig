//! The syscall ABI, as data.
//!
//! This file is the single source of truth for the system call interface. Three
//! things are generated from it, so they cannot drift apart:
//!
//!   * the kernel dispatcher      (kernel/syscall.zig)
//!   * the reference documentation (tools/gen-syscall-docs.zig → docs/syscalls.md)
//!   * userspace stubs            (src/user/syscall.zig)
//!
//! Deliberately free of handler pointers and kernel imports, so host tools can
//! import it directly. `kernel/syscall.zig` binds each entry to its
//! implementation and fails to compile if any entry is unbound, a syscall
//! cannot be documented without existing, or exist without being documented.
//!
//! Lives in `lib/` because it is the contract *between* the kernel and
//! userspace, not a possession of either. Both compile the same declarations,
//! so a number, a flag layout or a wire format is written once: the dispatcher,
//! the userspace stubs and [`docs/syscalls.md`](../../docs/syscalls.md) are all
//! derived from what is here, and none of them can drift from the others
//! without failing to build.
const std = @import("std");

pub const ArgKind = enum {
    /// Signed machine word.
    int,
    /// Unsigned machine word.
    uint,
    /// Userspace pointer. Always validated against the caller's address space
    /// before use; never dereferenced twice.
    ptr,
    /// Userspace pointer to memory the kernel only reads.
    cptr,
    /// Byte count, paired with the preceding pointer.
    len,
    /// Index into the calling process's handle table.
    handle,
    /// Bitfield; the description names the flags.
    flags,

    pub fn label(self: ArgKind) []const u8 {
        return switch (self) {
            .int => "int",
            .uint => "uint",
            .ptr => "ptr",
            .cptr => "const ptr",
            .len => "len",
            .handle => "handle",
            .flags => "flags",
        };
    }
};

pub const Arg = struct {
    name: []const u8,
    kind: ArgKind,
    desc: []const u8,
};

pub const Err = struct {
    name: []const u8,
    when: []const u8,
};

pub const Syscall = struct {
    number: u32,
    name: []const u8,
    summary: []const u8,
    args: []const Arg = &.{},
    /// What a successful call returns in the result register.
    returns: []const u8 = "0",
    errors: []const Err = &.{},
    /// Notes worth reading before using it. Optional.
    notes: []const u8 = "",
};

/// Standard error numbers. Returned as negative values in the result register,
/// so a caller tests `result < 0`.
/// Why a call refused.
///
/// One name per errno, so a caller on this side of the boundary says which
/// reason it is handling rather than comparing a number against a table. The
/// number itself stays reachable through the raw stubs, which is what the C
/// library needs and nothing else does.
///
/// Named for what it is rather than `Error`, because several types here have
/// their own errors and a bare one would be whichever was nearest.
pub const Refusal = error{
    NotPermitted,
    NoSuchFile,
    DeviceFailed,
    BadHandle,
    NoChild,
    NoMemory,
    BadAddress,
    Busy,
    Exists,
    NoDevice,
    Invalid,
    NoSpace,
    BrokenPipe,
    NotImplemented,
    NotConnected,
    TimedOut,
    /// A directory that still holds something.
    NotEmpty,
    /// A number this build has no name for. A kernel and a program built
    /// together cannot produce one; a mismatched pair can.
    Unknown,
};

/// Where `seek` counts its displacement from.
pub const Whence = enum(u32) {
    start = 0,
    current = 1,
    end = 2,
};

pub const Errno = enum(i32) {
    perm = 1,
    noent = 2,
    io = 5,
    badf = 9,
    nomem = 12,
    fault = 14,
    inval = 22,
    exists = 17,
    child = 10,
    busy = 16,
    /// The volume behind a handle has gone: its medium was removed.
    nodev = 19,
    /// The process watches no quit event, so it cannot be asked to end.
    notconn = 107,
    nospace = 28,
    pipe = 32,
    nosys = 38,
    timedout = 110,
    /// A directory removed while it still holds something: Linux's number.
    notempty = 39,

    pub fn value(self: Errno) i32 {
        return -@as(i32, @backingInt(self));
    }

    /// The error a syscall result names, or null when it succeeded.
    pub fn of(result: isize) ?Errno {
        if (result >= 0) return null;
        return std.enums.fromInt(Errno, -result);
    }

    /// The same reason as something a caller can switch on and propagate.
    ///
    /// Beside the errno rather than in the stubs, so the number and the name
    /// are one table: a reason added here without a name would not compile.
    pub fn toError(self: Errno) Refusal {
        return switch (self) {
            .perm => error.NotPermitted,
            .noent => error.NoSuchFile,
            .io => error.DeviceFailed,
            .badf => error.BadHandle,
            .child => error.NoChild,
            .nomem => error.NoMemory,
            .fault => error.BadAddress,
            .busy => error.Busy,
            .exists => error.Exists,
            .nodev => error.NoDevice,
            .inval => error.Invalid,
            .nospace => error.NoSpace,
            .pipe => error.BrokenPipe,
            .nosys => error.NotImplemented,
            .notconn => error.NotConnected,
            .timedout => error.TimedOut,
            .notempty => error.NotEmpty,
        };
    }

    /// The same, for a caller holding a number rather than a refusal.
    pub fn reason(self: Errno) []const u8 {
        return reasonOf(self.toError());
    }
};

/// What a refusal means, for a person reading a tool's output.
///
/// Separate from the `when` lines in the table below, which explain to
/// somebody writing against a call what that particular call means by an
/// error. This is what a tool prints when something did not work, and the two
/// are different sentences for different readers.
pub fn reasonOf(why: Refusal) []const u8 {
    return switch (why) {
        error.NotPermitted => "not allowed",
        error.NoSuchFile => "no such file or directory",
        error.DeviceFailed => "the device failed",
        error.BadHandle => "no such handle",
        error.NoMemory => "out of room",
        error.BadAddress => "bad address",
        error.Invalid => "not a value that takes",
        error.Exists => "already there",
        error.NoChild => "no such child",
        error.Busy => "in use",
        error.NoDevice => "the volume has been removed",
        error.NotConnected => "the process is not listening for the request",
        error.NoSpace => "the volume is full",
        error.BrokenPipe => "the other end has closed",
        error.NotImplemented => "no such call",
        error.TimedOut => "timed out",
        error.NotEmpty => "not empty",
        error.Unknown => "the kernel gave a reason this build has no name for",
    };
}

const E = struct {
    const badf = Err{ .name = "EBADF", .when = "the handle is not open in this process" };
    const noent = Err{ .name = "ENOENT", .when = "no such file or directory" };
    const nomem = Err{ .name = "ENOMEM", .when = "no handle slots free, or the buffer is too small" };
    const io = Err{ .name = "EIO", .when = "the underlying device failed" };
    const fault = Err{ .name = "EFAULT", .when = "a pointer argument is outside the caller's address space" };
    const inval = Err{ .name = "EINVAL", .when = "an argument is out of range" };
    const exists = Err{ .name = "EEXIST", .when = "the name is already registered" };
    const child = Err{ .name = "ECHILD", .when = "the caller has no such child to wait for" };
    const pipe = Err{ .name = "EPIPE", .when = "the far end of the channel has closed" };
    const nodev = Err{ .name = "ENODEV", .when = "the volume behind the handle has been removed" };
    const notconn = Err{ .name = "ENOTCONN", .when = "the process watches no quit event, so it cannot be asked" };
    const nospace = Err{ .name = "ENOSPC", .when = "the volume is full" };
    const busy = Err{ .name = "EBUSY", .when = "another process already owns it" };
    const timedout = Err{ .name = "ETIMEDOUT", .when = "the timeout elapsed before anything happened" };
    const perm = Err{ .name = "EPERM", .when = "the operation is not allowed on that object" };
    const nosys = Err{ .name = "ENOSYS", .when = "this build has nothing behind the call" };
    const notempty = Err{ .name = "ENOTEMPTY", .when = "the directory still holds something" };
};

/// The number of a syscall, looked up by name at compile time.
///
/// Userspace names calls through this rather than through a list of integers
/// of its own, which would be a second place to edit and a second place to get
/// wrong. A name with no entry is a compile error, so the two sides cannot
/// disagree about a number.
pub fn number(comptime name: []const u8) u32 {
    return comptime blk: {
        for (table) |sc| {
            if (std.mem.eql(u8, sc.name, name)) break :blk sc.number;
        }
        @compileError("no syscall named '" ++ name ++ "'");
    };
}

/// How a blocking call is told how long to wait. Two sentinels rather than a
/// second argument saying which: a caller either polls, waits forever, or
/// bounds the wait, and those are not three different shapes of call.
pub const Timeout = struct {
    pub const poll: u32 = 0;
    pub const forever: u32 = 0xFFFF_FFFF;
};

/// How `spawn` carries a program's arguments across the boundary.
///
/// One length-prefixed block rather than an array of pointers: pointers would
/// each need validating against the caller's address space separately, and one
/// contiguous copy is both simpler and harder to get wrong. Packer and unpacker
/// live together so the format has one definition rather than two that agree
/// until someone changes one.
pub const Argv = struct {
    pub const Error = error{ TooMany, TooLong, Malformed };

    /// Write `args` into `out`, returning the bytes used.
    pub fn pack(args: []const []const u8, out: []u8) Error!usize {
        if (args.len > MAX_ARGS) return error.TooMany;
        if (out.len < 2) return error.TooLong;

        std.mem.writeInt(u16, out[0..2], @intCast(args.len), .little);
        var n: usize = 2;

        for (args) |arg| {
            if (arg.len > 0xFFFF or n + 2 + arg.len > out.len) return error.TooLong;
            std.mem.writeInt(u16, out[n..][0..2], @intCast(arg.len), .little);
            n += 2;
            @memcpy(out[n..][0..arg.len], arg);
            n += arg.len;
        }
        return n;
    }

    /// Read a packed block back, copying the bytes into `storage` and filling
    /// `slices` with views of it. Returns how many arguments there were.
    ///
    /// Copied rather than borrowed because the kernel unpacks a block that a
    /// user process owns, and the child's address space is about to replace it.
    pub fn unpack(input: []const u8, storage: []u8, slices: [][]const u8) Error!usize {
        if (input.len < 2) return error.Malformed;

        const count = std.mem.readInt(u16, input[0..2], .little);
        if (count > slices.len or count > MAX_ARGS) return error.TooMany;

        var pos: usize = 2;
        var used: usize = 0;

        for (0..count) |i| {
            if (pos + 2 > input.len) return error.Malformed;
            const len = std.mem.readInt(u16, input[pos..][0..2], .little);
            pos += 2;

            if (pos + len > input.len) return error.Malformed;
            if (used + len > storage.len) return error.TooLong;

            @memcpy(storage[used..][0..len], input[pos..][0..len]);
            slices[i] = storage[used..][0..len];
            used += len;
            pos += len;
        }
        return count;
    }
};

/// Most arguments a program can be started with. Bounded because the loader
/// copies them onto the new stack before the process exists to own them.
pub const MAX_ARGS = 16;

/// How many names a process may carry in its environment. Small on
/// purpose: an environment is what a program is told about where it is,
/// not a place to keep things.
pub const MAX_ENV = 16;

/// Largest inline channel payload. Small on purpose: anything that does not fit
/// is bulk data and belongs in a shared ring.
/// The most one message carries.
///
/// A message is a control message; anything bulky goes through a shared
/// segment instead, so this is small on purpose. It is as large as it is
/// because the settings store has to carry one key and its value in one
/// message, and the longest value the schema accepts is a sixty-four
/// digit network key: at sixty-four bytes a key nobody could store was
/// a key the system told people to prefer.
pub const MAX_PAYLOAD = 96;

/// How a display's pixels are laid out.
///
/// Declared here rather than beside the contract for the same reason the
/// capabilities are: the kernel says which it is and a compositor reads it,
/// and a number passed between them would be the same fact written twice.
pub const DisplayFormat = enum(u8) {
    /// 32 bits per pixel, blue in the low byte, top byte ignored.
    xrgb8888 = 0,
    _,
};

/// What a display can do beyond holding one buffer and being drawn into.
///
/// Declared here rather than beside the contract, because both ends read it:
/// the kernel fills it in from what the adapter turned out to carry, and a
/// compositor decides from it whether to draw its own pointer.
pub const DisplayCaps = packed struct(u32) {
    /// Buffers can be swapped rather than drawn into directly.
    page_flip: bool = false,
    /// The display engine carries the pointer, so moving it is a call and
    /// not a pass over the screen.
    hw_cursor: bool = false,
    /// The vblank signal is real rather than synthesised from a timer.
    real_vblank: bool = false,
    _reserved: u29 = 0,
};

/// What a display owner is told about the screen. Mirrors kernel/display.zig.
pub const DisplayInfo = extern struct {
    width: u16 = 0,
    height: u16 = 0,
    /// Pixels per scanline, which is not the width: a framebuffer is padded to
    /// whatever the hardware finds convenient.
    stride_px: u16 = 0,
    format: DisplayFormat = .xrgb8888,
    buffers: u8 = 1,
    caps: DisplayCaps = .{},
    bytes: u32 = 0,
};

/// A pointer event as userspace sees it.
///
/// Position and delta both travel, because a consumer that only wants position
/// should not have to accumulate one, and a consumer that wants motion should
/// not have to difference one. `buttons_changed` distinguishes a click from a
/// drag without comparing against the previous event.
/// One key, as a driver reports it. What it means is worked out where
/// every keyboard's keys are worked out, which is not in the driver.
pub const KeyReport = extern struct {
    code: KeyCode,
    pressed: bool = false,
    _pad: [2]u8 = @splat(0),
};

/// A key. Named for where it sits on a US keyboard. A driver reports the
/// key's place; a program receives a key that types a Latin letter on the
/// active layout as that letter, and every other key by its place.
pub const KeyCode = enum(u8) {
    none = 0,

    escape,
    // Number row, left to right.
    n1,
    n2,
    n3,
    n4,
    n5,
    n6,
    n7,
    n8,
    n9,
    n0,
    minus,
    equal,
    backspace,

    tab,
    q,
    w,
    e,
    r,
    t,
    y,
    u,
    i,
    o,
    p,
    bracket_left,
    bracket_right,
    enter,

    control_left,
    a,
    s,
    d,
    f,
    g,
    h,
    j,
    k,
    l,
    semicolon,
    apostrophe,
    grave,

    shift_left,
    backslash,
    z,
    x,
    c,
    v,
    b,
    n,
    m,
    comma,
    period,
    slash,
    shift_right,

    keypad_asterisk,
    alt_left,
    space,
    caps_lock,

    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,

    num_lock,
    scroll_lock,

    // Keypad.
    kp7,
    kp8,
    kp9,
    kp_minus,
    kp4,
    kp5,
    kp6,
    kp_plus,
    kp1,
    kp2,
    kp3,
    kp0,
    kp_period,
    kp_enter,
    kp_slash,

    // Extended (0xE0-prefixed) keys.
    control_right,
    alt_right,
    home,
    up,
    page_up,
    left,
    right,
    end,
    down,
    page_down,
    insert,
    delete,
    super_left,
    super_right,
    menu,

    /// The key ISO keyboards have and ANSI ones do not: the extra one beside
    /// the left shift. AZERTY uses it, so it cannot be omitted.
    iso_extra,

    pub fn isModifier(self: KeyCode) bool {
        return switch (self) {
            .shift_left,
            .shift_right,
            .control_left,
            .control_right,
            .alt_left,
            .alt_right,
            .super_left,
            .super_right,
            .caps_lock,
            => true,
            else => false,
        };
    }
};

/// Keyboard modifier state.
///
/// Shared for the same reason `Buttons` is: the driver sets these bits, the
/// keymap reads them, and the toolkit branches on them, with a syscall in
/// between.
/// The letter a key carries where it sits on a US keyboard, or null for a key
/// that carries none.
///
/// Position rather than layout, because that is all a keycode knows: what the
/// key produces depends on the keymap, and a caller that needs the character
/// wants the text event instead. What this is for is the handful of places
/// that name a key by its letter, such as a menu's mnemonic.
pub fn letterOf(code: KeyCode) ?u8 {
    return switch (code) {
        .a => 'a',
        .b => 'b',
        .c => 'c',
        .d => 'd',
        .e => 'e',
        .f => 'f',
        .g => 'g',
        .h => 'h',
        .i => 'i',
        .j => 'j',
        .k => 'k',
        .l => 'l',
        .m => 'm',
        .n => 'n',
        .o => 'o',
        .p => 'p',
        .q => 'q',
        .r => 'r',
        .s => 's',
        .t => 't',
        .u => 'u',
        .v => 'v',
        .w => 'w',
        .x => 'x',
        .y => 'y',
        .z => 'z',
        else => null,
    };
}

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    /// AltGr, the right Alt key. Distinct from `alt` because layouts use it as
    /// a third symbol level, and Belgian AZERTY depends on it for @ # [ ] { }.
    altgr: bool = false,
    super: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,
    _reserved: u1 = 0,
};

/// Which pointer buttons are held. Defined here because the driver, the
/// kernel input core, the syscall boundary and the toolkit all speak about the
/// same three bits, and three of those are on the far side of a syscall from
/// the fourth.
pub const Buttons = packed struct(u8) {
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    _reserved: u5 = 0,

    pub fn any(self: Buttons) bool {
        return self.left or self.right or self.middle;
    }
};

/// One movement, as a driver reports it: what changed, not where the
/// pointer ended up. Where it ends up depends on the screen, which is the
/// kernel's to know.
pub const PointerReport = extern struct {
    dx: i16 = 0,
    dy: i16 = 0,
    /// Positive scrolls up. Zero on a device with no wheel.
    wheel: i8 = 0,
    buttons: Buttons = .{},
    /// Whether this report changed a button, as opposed to only moving.
    buttons_changed: bool = false,
    _pad: u8 = 0,
};

/// A pointer event, with the position already accumulated.
///
/// Position as well as delta because every consumer wants the position and
/// only some want the delta, and accumulating it in one place means they
/// cannot disagree about where the pointer is.
pub const PointerEvent = extern struct {
    x: i16 = 0,
    y: i16 = 0,
    dx: i16 = 0,
    dy: i16 = 0,
    /// Positive scrolls up.
    wheel: i8 = 0,
    buttons: Buttons = .{},
    buttons_changed: bool = false,
    _pad: u8 = 0,

    /// Motion with a button held: the thing a consumer needs to distinguish
    /// from a click and from a hover, and the reason button state travels on
    /// every event rather than being polled separately.
    pub fn isDrag(self: PointerEvent) bool {
        return !self.buttons_changed and self.buttons.any() and
            (self.dx != 0 or self.dy != 0);
    }
};

/// A key event as userspace sees it.
///
/// Both the keycode and the character: a text field wants what was typed, and
/// a shortcut wants which key was pressed regardless of what it produces on
/// the current layout. Sending only one would make one of the two impossible.
pub const KeyEvent = extern struct {
    /// Layout-independent key identity.
    code: KeyCode = .none,
    pressed: bool = false,
    mods: Modifiers = .{},
    _pad: u8 = 0,
    /// Unicode codepoint the layout produced, or 0 for a key that produces no
    /// character.
    codepoint: u32 = 0,
};

/// A channel message as it crosses the boundary.
///
/// Passed by pointer rather than as loose arguments because it carries handles
/// as well as bytes, and five registers do not stretch to both. `extern` so
/// the layout is the same on each side without either having to agree with Zig
/// about padding.
///
/// Handle *numbers* here, not objects. A number means nothing outside the
/// process that owns it, so the kernel translates: it takes a reference to what
/// the sender named and gives the receiver a fresh number for the same object.
/// Where a reader of the machine's record has got to.
///
/// A total ever written rather than a place in the ring: totals do not
/// wrap, so a follower holds one number and the kernel decides what is
/// still there. Zero asks for whatever the ring holds.
pub const LogCursor = extern struct {
    at: u64 align(4) = 0,
    /// How much was written and overwritten before the reader came back
    /// for it, since the last read. A follower that keeps up sees zero;
    /// one that does not is told rather than handed a record with a
    /// silent hole in it.
    missed: u64 align(4) = 0,
};

pub const Message = extern struct {
    len: u16 = 0,
    handle_count: u16 = 0,
    handles: [MAX_MSG_HANDLES]u32 = @splat(0),
    /// Filled in by the kernel on `recv` with the calling process's id, and
    /// ignored on send.
    ///
    /// A server with many clients on one channel has to know which one is
    /// talking, and a client-supplied identifier could name somebody else. The
    /// kernel already knows, so it says: this is attested rather than claimed,
    /// and it saves inventing per-client channels for the sake of identity.
    sender: u32 = 0,
    data: [MAX_PAYLOAD]u8 = @splat(0),

    pub fn bytes(self: *const Message) []const u8 {
        return self.data[0..@min(self.len, MAX_PAYLOAD)];
    }

    pub fn handleSlice(self: *const Message) []const u32 {
        return self.handles[0..@min(self.handle_count, MAX_MSG_HANDLES)];
    }

    pub fn init(payload: []const u8, send_handles: []const u32) Message {
        var m = Message{};
        const n = @min(payload.len, MAX_PAYLOAD);
        @memcpy(m.data[0..n], payload[0..n]);
        m.len = @intCast(n);

        const h = @min(send_handles.len, MAX_MSG_HANDLES);
        @memcpy(m.handles[0..h], send_handles[0..h]);
        m.handle_count = @intCast(h);
        return m;
    }
};

/// Options for `shm_map`.
pub const MapFlags = packed struct(u32) {
    writable: bool = false,
    _reserved: u31 = 0,
};

/// Most handles one channel message may carry. Four is what the design allows
/// and more than anything needs: a request hands over a ring and its wakeup
/// event, which is two.
pub const MAX_MSG_HANDLES = 4;

/// Options for `spawn`. A packed struct rather than loose bit constants: the
/// bit positions are then stated once, both sides `@bitCast` the same type, and
/// adding an option cannot silently collide with an existing one.
pub const SpawnFlags = packed struct(u32) {
    /// Return the child's id immediately instead of waiting for it to exit.
    detached: bool = false,
    _reserved: u31 = 0,
};

/// Well-known handles, open in every process at start.
/// What a child starts with, passed to `spawn` by pointer.
///
/// A struct rather than more argument registers: the list of things worth
/// deciding about a child only grows, and each one added as an argument is an
/// ABI change. `INHERIT` leaves a stream as the parent's, which for every
/// caller but a terminal emulator is the console.
/// What a process is allowed to do.
///
/// Held per process and intersected at every spawn, so a capability can only
/// ever be dropped going down the process tree. A parent cannot hand out what
/// it does not have, and a child cannot regain what its parent gave up: that
/// is the whole rule, and it is what makes granting one safe to do casually.
pub const Caps = packed struct(u32) {
    /// May take interrupt lines, map device apertures, and be granted I/O
    /// ports. Everything a driver server needs and nothing else should have.
    driver: bool = false,
    /// May take the display away from the console.
    display: bool = false,
    /// May start other programs.
    spawn: bool = false,
    /// May stop other processes.
    kill: bool = false,
    /// May power the machine off or restart it.
    power: bool = false,
    /// May attach and detach volumes. Separate from `driver` because reading a
    /// disk and deciding what a path means are different powers: a driver
    /// serves blocks and has no business changing the namespace above it.
    mount: bool = false,
    /// May set the wall clock. Held by the one service that learns the time
    /// from somewhere trustworthy: a program that could move the clock could
    /// move every timestamp and every certificate lifetime with it.
    time: bool = false,
    /// May register one of the system's own service names. Held by the
    /// programs that are those services: a program that could take `cfg` or
    /// `gui` would be answering for the settings store or the desktop, which
    /// is to say reading every setting a machine holds or every key its owner
    /// types. Ordinary names need nothing, so a program can still be a
    /// service.
    service: bool = false,
    /// May write the configuration registers of a PCI function another
    /// process has claimed. Held by the firmware's interpreter alone: AML
    /// reaches a device's configuration space through a PCI_Config region
    /// (ACPI 6.5 §5.5.2.4) whoever drives the device, and every other
    /// caller keeps to the functions it claimed or that nobody has.
    firmware: bool = false,
    _reserved: u23 = 0,

    /// Everything. What the first process starts with, and what a spawn asks
    /// for when it wants the child to keep whatever the parent had.
    pub const all: Caps = @bitCast(@as(u32, 0xFFFF_FFFF));

    pub fn has(self: Caps, wanted: Caps) bool {
        return @as(u32, @bitCast(self)) & @as(u32, @bitCast(wanted)) == @as(u32, @bitCast(wanted));
    }

    /// What a child ends up with: never more than its parent had.
    pub fn intersect(self: Caps, requested: Caps) Caps {
        return @bitCast(@as(u32, @bitCast(self)) & @as(u32, @bitCast(requested)));
    }

    /// Everything this holds except what is named.
    ///
    /// What a process passes on when it starts something it is not handing its
    /// whole authority to. A spawn asks for capabilities rather than being
    /// given them, so a parent that means to keep one to itself has to say so.
    pub fn without(self: Caps, unwanted: Caps) Caps {
        return @bitCast(@as(u32, @bitCast(self)) & ~@as(u32, @bitCast(unwanted)));
    }
};

pub const Spawn = extern struct {
    /// Leave this stream alone.
    pub const INHERIT: i32 = -1;

    flags: u32 = 0,
    stdin: i32 = INHERIT,
    stdout: i32 = INHERIT,
    stderr: i32 = INHERIT,
    /// What the child may do, intersected with what the caller may do. All
    /// bits set, the default, means the child keeps whatever the parent had.
    caps: u32 = 0xFFFF_FFFF,
    /// The environment, packed the same way arguments are, because it is
    /// the same thing: a list of strings. Zero for none, which is what a
    /// caller that has nothing to say passes.
    env: u32 = 0,
    env_len: u32 = 0,
    /// Where the child starts, or zero for wherever its parent is. A
    /// program is often opened from somewhere rather than run from a
    /// prompt, and one opened from a folder belongs in that folder: it
    /// keeps its data beside itself, and a launcher that started it in
    /// its own directory would be starting it somewhere it has never
    /// been.
    cwd: u32 = 0,
    cwd_len: u32 = 0,
};

pub const STDIN: u32 = 0;
pub const STDOUT: u32 = 1;
pub const STDERR: u32 = 2;

/// Flags for `open`.
pub const OpenFlags = packed struct(u32) {
    /// Open a directory for reading entries rather than a file.
    directory: bool = false,
    /// Allow writing. Without it the handle is read-only whatever the volume.
    write: bool = false,
    /// Create the file if it does not exist.
    create: bool = false,
    /// Discard any existing contents.
    truncate: bool = false,
    /// Start every write at the end of the file.
    append: bool = false,
    _reserved: u27 = 0,
};

/// The directory entry `readdir` and `stat` produce.
///
/// Encoded by hand rather than as an `extern struct` so the layout is stated
/// once, here, and neither side has to agree with Zig about padding. The kernel
/// writes it and userspace reads it through this one module, so the format has
/// exactly one definition.
/// How the console hands keystrokes to whoever is reading it.
/// What `watch` will hand back an event for.
///
/// Everything else worth waiting on is already a handle, and `wait_many` takes
/// those directly: a channel's serving end is ready when a call is waiting, a
/// pipe's read end when there are bytes. These three are the happenings with
/// no handle of their own.
pub const Watchable = enum(u32) {
    keys = 0,
    pointer = 1,
    /// A child of this process exited, so `wait` has something to collect.
    children = 2,
    /// Ctrl+C at the console: the user asking the foreground work to stop.
    /// Watching resets the pending count, so a press from before the watch
    /// cannot end a command that just started. A process that has claimed
    /// the keyboard sees Ctrl+C as a key event instead.
    stop = 3,
    /// Whoever supervises this process asked it to end. A service answers by
    /// finishing what it holds and exiting; one that has not gone by its
    /// supervisor's deadline is ended outright.
    quit = 4,
    /// A name was registered with the service registry, or a registered
    /// server went away.
    registry = 5,
};

/// What `kill` does to a process.
pub const Ending = enum(u32) {
    /// End it: it dies at its next return to userspace.
    now = 0,
    /// Ask it: raise the quit event it watches, and leave the ending to it.
    /// Refused when it watches nothing, so the caller knows to end it.
    ask = 1,
    /// Touch nothing: answer whether it is still running. For a service
    /// holding something on a client's behalf, which no exit notice reaches.
    /// The one ending that needs no capability.
    probe = 2,
};

/// How a volume is attached.
pub const MountFlags = packed struct(u32) {
    /// Refuse every write. For a volume being inspected rather than used.
    read_only: bool = false,
    /// The medium may leave without warning. The caller's word about it and
    /// nothing more: every volume is treated as one that can leave.
    removable: bool = false,
    _reserved: u30 = 0,
};

/// How a volume is checked.
pub const CheckFlags = packed struct(u32) {
    /// Report what is wrong and change nothing.
    report_only: bool = false,
    _reserved: u31 = 0,
};

/// What checking a volume found, and what it put right.
///
/// One description for both sides: `fat/check.zig` fills it in and `check`
/// prints it, so a counter added here is added to both at once.
pub const CheckReport = extern struct {
    /// Clusters marked used that no directory record reaches.
    lost: u32 = 0,
    /// How many of those were freed.
    reclaimed: u32 = 0,
    /// Clusters more than one chain claims. Never repaired: assigning one to
    /// either chain takes it from the other.
    crossed: u32 = 0,
    /// Records that named another record's chain from its first cluster,
    /// as a rename cut short leaves: a file is given its own copy of the
    /// content, a directory's second name is removed.
    separated: u32 = 0,
    /// Chains that left the volume or looped back on themselves.
    broken: u32 = 0,
    /// Records whose chain was cut back to the length they claim.
    trimmed: u32 = 0,
    /// Records whose size was reduced to what their chain holds.
    resized: u32 = 0,
    /// Sectors of a second allocation table rewritten from the first.
    mirrored: u32 = 0,
    /// Directories too deeply nested for the walk to enter. Nothing is
    /// reclaimed when this is not zero, because unreached no longer means
    /// unreferenced.
    too_deep: u32 = 0,

    /// Whether the volume is safe to write to afterwards.
    pub fn sound(self: CheckReport) bool {
        return self.crossed == 0 and self.too_deep == 0;
    }

    /// Whether the check found nothing at all. Over the fields rather than a
    /// list of them, so a counter added above is covered here without being
    /// added here too.
    pub fn quiet(self: CheckReport) bool {
        inline for (@typeInfo(CheckReport).@"struct".field_names) |field_name| {
            if (@field(self, field_name) != 0) return false;
        }
        return true;
    }
};

/// What a new filesystem should be.
pub const FormatFlags = packed struct(u32) {
    /// Which width, or `.any` to choose from the volume's size.
    kind: FatKind = .any,
    _reserved: u30 = 0,
};

pub const FatKind = enum(u2) {
    any = 0,
    fat12 = 1,
    fat16 = 2,
    fat32 = 3,
};

/// What growing a volume came to. Sizes are in clusters.
pub const GrowReport = extern struct {
    /// Clusters before and after.
    was: u32 = 0,
    now: u32 = 0,
    /// How far the data area moved. Zero means nothing was moved.
    shifted_sectors: u32 = 0,
    /// Clusters whose data was moved.
    moved: u32 = 0,
};

pub const TtyMode = enum(u32) {
    /// A line at a time, echoed and editable with backspace. What a program
    /// that only wants an answer to a question needs.
    cooked = 0,
    /// Every keystroke as it happens, unechoed, with the keys that produce no
    /// character arriving as the escape sequences a terminal sends for them.
    /// What a program that draws its own input line needs.
    raw = 1,
};

pub const Dirent = struct {
    pub const HEADER = 10; // u32 size, i32 mtime, u8 flags, u8 name_len

    /// Longest name a record can carry, which is what `name_len` being one
    /// byte allows.
    pub const NAME_MAX = 255;

    pub const Flags = packed struct(u8) {
        directory: bool = false,
        _reserved: u7 = 0,
    };

    size: u32 = 0,
    /// Seconds since the Unix epoch, or 0 when the filesystem recorded none.
    mtime: i64 = 0,
    is_dir: bool = false,
    name: []const u8 = "",

    /// Write into `out`, returning the bytes used, or null if it will not fit.
    pub fn encode(self: Dirent, out: []u8) ?usize {
        const total = HEADER + self.name.len;
        if (out.len < total or self.name.len > NAME_MAX) return null;

        std.mem.writeInt(u32, out[0..4], self.size, .little);
        // Signed and 32-bit: FAT cannot express a date outside 1980-2107, so
        // 2038 cannot arise through this path, and a signed field leaves room
        // for a filesystem that can express dates before 1970.
        std.mem.writeInt(i32, out[4..8], @truncate(self.mtime), .little);
        out[8] = @bitCast(Flags{ .directory = self.is_dir });
        out[9] = @intCast(self.name.len);
        @memcpy(out[HEADER..][0..self.name.len], self.name);
        return total;
    }

    /// Read `n` bytes back. Null when the buffer is shorter than it claims.
    pub fn decode(buf: []const u8, n: usize) ?Dirent {
        if (n < HEADER) return null;

        const name_len = buf[9];
        if (HEADER + name_len > n) return null;

        const flags: Flags = @bitCast(buf[8]);
        return .{
            .size = std.mem.readInt(u32, buf[0..4], .little),
            .mtime = std.mem.readInt(i32, buf[4..8], .little),
            .is_dir = flags.directory,
            .name = buf[HEADER..][0..name_len],
        };
    }
};

/// The table. Numbers are permanent once released: append, never renumber.
pub const table = [_]Syscall{
    .{
        .number = 0,
        .name = "exit",
        .summary = "Terminate the calling process.",
        .args = &.{
            .{ .name = "status", .kind = .int, .desc = "Exit status reported to whoever waits for this process." },
        },
        .returns = "does not return",
    },
    .{
        .number = 1,
        .name = "write",
        .summary = "Write bytes to an open handle.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "Destination. STDOUT and STDERR go to the console." },
            .{ .name = "buf", .kind = .cptr, .desc = "Bytes to write." },
            .{ .name = "len", .kind = .len, .desc = "Number of bytes." },
        },
        .returns = "bytes written",
        .errors = &.{ E.badf, E.fault },
        .notes = "Short writes are possible; callers must loop.",
    },
    .{
        .number = 2,
        .name = "read",
        .summary = "Read bytes from an open handle.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "Source." },
            .{ .name = "buf", .kind = .ptr, .desc = "Where to put the bytes." },
            .{ .name = "len", .kind = .len, .desc = "Maximum bytes to read." },
        },
        .returns = "bytes read, or 0 at end of input",
        .errors = &.{ E.badf, E.fault },
        .notes = "Blocks until input is available. On STDIN, input is line-buffered: a read returns once Enter is pressed, and never mid-line.",
    },
    .{
        .number = 3,
        .name = "yield",
        .summary = "Give up the rest of the current time slice.",
        .notes = "A hint, not a guarantee: the scheduler may immediately pick the same thread again if nothing else is runnable.",
    },
    .{
        .number = 4,
        .name = "sleep_us",
        .summary = "Block the calling thread for at least the given time.",
        .args = &.{
            .{ .name = "usec", .kind = .uint, .desc = "Minimum microseconds to sleep." },
        },
        .notes = "Resolution is bounded by the timer tick, so short sleeps round up.",
    },
    .{
        .number = 5,
        .name = "clock_us",
        .summary = "Read the monotonic clock.",
        .args = &.{
            .{ .name = "out", .kind = .ptr, .desc = "Pointer to a u64 that receives microseconds since boot." },
        },
        .errors = &.{E.fault},
        .notes = "Monotonic and never steps backwards. Not wall-clock time; it is unaffected by clock adjustment.",
    },
    .{
        .number = 6,
        .name = "getpid",
        .summary = "Return the calling process's identifier.",
        .returns = "process id",
    },
    .{
        .number = 7,
        .name = "log",
        .summary = "Write a line to the kernel log.",
        .args = &.{
            .{ .name = "buf", .kind = .cptr, .desc = "Message text, without a trailing newline." },
            .{ .name = "len", .kind = .len, .desc = "Message length." },
        },
        .errors = &.{ E.fault, E.inval },
        .notes = "Recorded into the kernel's ring and never printed: display is write()'s " ++
            "business, and a service line reaches the ring even on a quiet boot. The log " ++
            "tool reads the ring back, so what is said here is kept whether or not anyone " ++
            "saw it. Callers gate their own debug lines, which are the ones not worth " ++
            "keeping when nobody asked.",
    },
    .{
        .number = 8,
        .name = "shutdown",
        .summary = "Flush all filesystems and stop the machine.",
        .args = &.{
            .{ .name = "action", .kind = .uint, .desc = "0 power off, 1 reboot, 2 halt." },
        },
        .returns = "does not return",
        .errors = &.{E.inval},
        .notes = "Unmounts every filesystem and flushes every device before acting. FAT has no journal, so this is the only way to guarantee written data reached the medium.",
    },
    .{
        .number = 9,
        .name = "sysinfo",
        .summary = "Read a named piece of system information.",
        .args = &.{
            .{ .name = "key", .kind = .cptr, .desc = "Key name, e.g. \"cpu\", \"mem\", \"board\", \"smbios\"." },
            .{ .name = "key_len", .kind = .len, .desc = "Length of the key." },
            .{ .name = "buf", .kind = .ptr, .desc = "Where the value is written." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity of the buffer." },
        },
        .returns = "bytes written",
        .errors = &.{ E.fault, E.inval },
        .notes = "Values are text, except \"smbios\" which returns the raw DMI structure table for a userspace decoder. A keyed interface rather than a struct, so adding a value is not an ABI break.",
    },
    .{
        .number = 10,
        .name = "open",
        .summary = "Open a file or directory.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Absolute path." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "flags", .kind = .flags, .desc = "OpenFlags: bit 0 directory, 1 write, 2 create, 3 truncate, 4 append." },
        },
        .returns = "a handle",
        .errors = &.{ E.fault, E.inval, E.noent, E.nomem, E.perm, E.nospace, E.io },
        .notes = "With the write flag, opens an existing file for writing or creates one with the create flag. Truncate and append apply at open; writes allocate and extend FAT cluster chains as needed.",
    },
    .{
        .number = 11,
        .name = "close",
        .summary = "Close a handle.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "Handle to release." },
        },
        .errors = &.{E.badf},
        .notes = "Closing a file releases the mount reference it held; a volume with handles still open cannot be unmounted.",
    },
    .{
        .number = 12,
        .name = "seek",
        .summary = "Move a file handle's read position.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "An open file." },
            .{ .name = "offset", .kind = .int, .desc = "Displacement, interpreted per `whence`." },
            .{ .name = "whence", .kind = .uint, .desc = "0 from start, 1 from current, 2 from end." },
        },
        .returns = "the new position",
        .notes = "A position before the start, or one too large to return as a non-negative result, is refused with EINVAL and leaves the position where it was.",
        .errors = &.{ E.badf, E.inval },
    },
    .{
        .number = 13,
        .name = "readdir",
        .summary = "Read the next entry from an open directory.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A directory handle from open() with the directory flag." },
            .{ .name = "buf", .kind = .ptr, .desc = "Receives a DirEntry: u32 size, u8 flags, u8 name_len, then the name." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity of the buffer." },
        },
        .returns = "bytes written, or 0 when the directory is exhausted",
        .errors = &.{ E.badf, E.fault, E.nomem },
    },
    .{
        .number = 14,
        .name = "stat",
        .summary = "Describe a path without opening it.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Absolute path." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "buf", .kind = .ptr, .desc = "Receives the same DirEntry layout readdir() produces." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity of the buffer." },
        },
        .returns = "bytes written",
        .errors = &.{ E.fault, E.noent, E.nomem },
    },
    .{
        .number = 15,
        .name = "spawn",
        .summary = "Load and run a program, and wait for it to finish.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Absolute path to an ELF executable." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "argv", .kind = .cptr, .desc = "Packed arguments: u16 count, then each as u16 length followed by bytes." },
            .{ .name = "argv_len", .kind = .len, .desc = "Length of the packed block." },
            .{ .name = "options", .kind = .cptr, .desc = "A Spawn struct, or 0 for defaults. Bit 0 of its flags returns immediately with the child's id instead of waiting. Its `env` and `env_len` name a packed block of NAME=value strings, in the same shape as `argv`. Its `cwd` and `cwd_len` name the directory the child starts in, which is its parent's when they are zero." },
        },
        .returns = "the program's exit status",
        .errors = &.{ E.fault, E.noent, E.inval, E.nomem },
        .notes = "Synchronous: the caller blocks until the child exits. The status is " ++
            "never negative, so a negative result always means the child never ran: a " ++
            "process that was stopped rather than exiting reports 128 plus the reason, " ++
            "137 for killed and 139 for a fault. Deliberately not fork, see " ++
            "design/00-vibeee.md §13. Asynchronous spawn arrives with job control, which " ++
            "needs somewhere to report a finished background job.",
    },
    .{
        .number = 16,
        .name = "chdir",
        .summary = "Change the working directory.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Directory to move to; may be relative." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
        },
        .errors = &.{ E.fault, E.noent, E.inval },
        .notes = "The directory must exist. A child started afterwards inherits it.",
    },
    .{
        .number = 17,
        .name = "getcwd",
        .summary = "Read the working directory.",
        .args = &.{
            .{ .name = "buf", .kind = .ptr, .desc = "Receives the absolute path." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity of the buffer." },
        },
        .returns = "bytes written",
        .errors = &.{ E.fault, E.nomem },
    },
    .{
        .number = 18,
        .name = "realtime_us",
        .summary = "Read the wall clock.",
        .args = &.{
            .{ .name = "out", .kind = .ptr, .desc = "Pointer to an i64 that receives microseconds since 1970-01-01 UTC." },
        },
        .errors = &.{ E.fault, E.inval },
        .notes = "UTC, never local time. EINVAL until the clock has been set from a source; " ++
            "a machine whose battery-backed clock has failed reports that it does not know the " ++
            "time rather than claiming 1970. Use clock_us for measuring intervals: this one can " ++
            "step when a better source corrects it.",
    },

    // -- IPC (design/00-vibeee.md §6.8) -----------------------------------
    //
    // Four objects and one blocking primitive. Channels carry the small
    // synchronous request and reply; rings carry bulk data; events are what a
    // thread blocks on; the registry is how a client finds a server it did not
    // start. Nothing here blocks except through wait_many and the calls
    // documented as blocking, so a thread's whole set of reasons to stop
    // running is enumerable.
    .{
        .number = 19,
        .name = "event_create",
        .summary = "Create an event.",
        .returns = "handle to the new event",
        .errors = &.{E.nomem},
        .notes = "Events count rather than latch, so a signal delivered before anyone waits is " ++
            "kept and consumed by the next waiter instead of being lost.",
    },
    .{
        .number = 20,
        .name = "event_signal",
        .summary = "Signal an event, releasing one waiter.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "The event to signal." },
        },
        .errors = &.{ E.badf, E.perm },
        .notes = "Signalling is writing to it, and takes the write right. `watch` hands out " ++
            "read-only handles onto events the whole system waits on, the keyboard's among " ++
            "them: anything that could signal one would wake every other waiter at will.",
    },
    .{
        .number = 21,
        .name = "wait_many",
        .summary = "Block until one of several events is signalled.",
        .args = &.{
            .{ .name = "handles", .kind = .cptr, .desc = "Array of u32 event handles." },
            .{ .name = "count", .kind = .len, .desc = std.fmt.comptimePrint(
                "How many, at most {d}.",
                .{@import("limits.zig").MAX_WAIT_HANDLES},
            ) },
            .{ .name = "timeout_us", .kind = .uint, .desc = "0 to poll, 0xFFFFFFFF to block forever, else microseconds." },
        },
        .returns = "index of the event that fired",
        .errors = &.{ E.badf, E.fault, E.inval, E.timedout },
        .notes = "The only blocking primitive: a server with a channel, a ring and a timer waits " ++
            "in one call rather than one thread each. When several are already signalled the " ++
            "lowest index wins, so priority is argument order.",
    },
    .{
        .number = 22,
        .name = "svc_register",
        .summary = "Create a channel and publish it under a name.",
        .args = &.{
            .{ .name = "name", .kind = .cptr, .desc = "Service name: lowercase, digits, dot and dash." },
            .{ .name = "name_len", .kind = .len, .desc = "Length of the name." },
        },
        .returns = "handle to the serving end of the channel",
        .errors = &.{ E.fault, E.inval, E.nomem, E.exists, E.perm },
        .notes = "The names the system's own services answer to are held back: taking one of " ++
            "them needs the `service` capability, because a program that answered to `cfg` or " ++
            "`gui` would be asked every settings question on the machine or handed every key " ++
            "its owner types. Every other name is anybody's, so an ordinary program can still " ++
            "be a service. " ++
            "Closing the returned handle withdraws the name and fails every call still " ++
            "waiting on a reply, which is what lets a client tell a crashed server from a slow one.",
    },
    .{
        .number = 23,
        .name = "svc_connect",
        .summary = "Open a channel to a registered service.",
        .args = &.{
            .{ .name = "name", .kind = .cptr, .desc = "Service name." },
            .{ .name = "name_len", .kind = .len, .desc = "Length of the name." },
        },
        .returns = "handle to the calling end of the channel",
        .errors = &.{ E.fault, E.noent, E.nomem },
        .notes = "Clients hold a name rather than a handle to one instance, so reconnecting to a " ++
            "restarted server is a lookup rather than a redesign.",
    },
    .{
        .number = 24,
        .name = "call",
        .summary = "Send a request and block until the server replies.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A channel from svc_connect." },
            .{ .name = "request", .kind = .cptr, .desc = "A Message to send." },
            .{ .name = "reply", .kind = .ptr, .desc = "Receives the reply Message." },
            .{ .name = "patience", .kind = .uint, .desc = "Microseconds to wait for the reply; 0 waits without limit." },
        },
        .returns = "bytes of reply payload",
        .errors = &.{ E.badf, E.fault, E.inval, E.pipe, E.timedout },
        .notes = "A payload is at most `MAX_PAYLOAD` bytes: anything larger is bulk data and belongs in a " ++
            "shared ring, and the message carries the handle to that ring. Up to four handles " ++
            "travel with a message; the receiver gets fresh numbers for the same objects. " ++
            "EPIPE means the serving end closed. ETIMEDOUT means the patience ran out; the request " ++
            "is withdrawn, so a late reply is not delivered.",
    },
    .{
        .number = 25,
        .name = "recv",
        .summary = "Block until a request arrives on a served channel.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A channel from svc_register." },
            .{ .name = "msg", .kind = .ptr, .desc = "Receives the request Message, including any handles." },
            .{ .name = "token", .kind = .ptr, .desc = "Receives a u32 naming this call, to pass to reply()." },
            .{ .name = "timeout_us", .kind = .uint, .desc = "0 to poll, 0xFFFFFFFF to block forever, else microseconds." },
        },
        .returns = "bytes of request payload",
        .notes = "The message's `sender` field is filled in with the calling process's id. A " ++
            "server with many clients on one channel needs to know which is talking, and the " ++
            "kernel is the only party that cannot be lied to about it.",
        .errors = &.{ E.badf, E.fault, E.inval, E.timedout },
    },
    .{
        .number = 26,
        .name = "reply",
        .summary = "Answer a call taken by recv().",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "The channel the call arrived on." },
            .{ .name = "token", .kind = .uint, .desc = "The token recv() produced." },
            .{ .name = "msg", .kind = .cptr, .desc = "The reply Message, which may carry handles." },
        },
        .errors = &.{ E.badf, E.fault, E.inval },
        .notes = "The token carries a generation, so a reply to a call that has already been " ++
            "abandoned is rejected rather than landing on whichever call inherited the slot.",
    },
    .{
        .number = 27,
        .name = "wait",
        .summary = "Collect a child that has exited.",
        .args = &.{
            .{ .name = "pid", .kind = .uint, .desc = "Which child, or 0 for whichever exits first." },
            .{ .name = "timeout_us", .kind = .uint, .desc = "0 to poll, 0xFFFFFFFF to block forever, else microseconds." },
            .{ .name = "status", .kind = .ptr, .desc = "Receives the child's i32 exit status." },
        },
        .returns = "the process id that exited",
        .errors = &.{ E.fault, E.child, E.timedout },
        .notes = "A process that has exited stays as a corpse until collected, so a status is " ++
            "never lost before its parent can read it. Children of a process that dies are " ++
            "re-parented onto init, which collects them; ECHILD means there is nothing to wait " ++
            "for, now or ever.",
    },
    .{
        .number = 28,
        .name = "shm_create",
        .summary = "Allocate a shared-memory segment.",
        .args = &.{
            .{ .name = "size", .kind = .len, .desc = "Bytes, rounded up to a page." },
        },
        .returns = "handle to the segment",
        .errors = &.{ E.inval, E.nomem },
        .notes = "The segment is zeroed, and is not mapped anywhere until shm_map. Pass the " ++
            "handle over a channel to share it: the segment outlives any one mapping, and its " ++
            "frames are freed only when the last reference goes.",
    },
    .{
        .number = 29,
        .name = "shm_map",
        .summary = "Map a segment into the calling process.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A segment from shm_create or received over a channel." },
            .{ .name = "flags", .kind = .flags, .desc = "Bit 0 set maps it writable." },
        },
        .returns = "address the segment is mapped at",
        .errors = &.{ E.badf, E.nomem },
        .notes = "Mapping the same segment twice returns two addresses onto the same memory. " ++
            "A mapping goes at the lowest address with room for it, and one taken out with " ++
            "shm_unmap leaves its addresses for the next.",
    },
    .{
        .number = 30,
        .name = "unlink",
        .summary = "Remove a file.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Path to the file." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
        },
        .errors = &.{ E.fault, E.noent, E.inval, E.io },
        .notes = "Directories are not removed by this call; rmdir removes an empty one. Clusters " ++
            "are freed immediately, so a handle still open on the file will read whatever claims " ++
            "them next.",
    },
    .{
        .number = 31,
        .name = "pointer_read",
        .summary = "Read pending pointer events.",
        .args = &.{
            .{ .name = "buf", .kind = .ptr, .desc = "Receives an array of PointerEvent." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity in bytes." },
            .{ .name = "timeout_us", .kind = .uint, .desc = "0 to poll, 0xFFFFFFFF to block forever, else microseconds." },
        },
        .returns = "bytes written",
        .errors = &.{ E.fault, E.inval, E.timedout, E.perm },
        .notes = "Requires Caps.display. Events rather than pollable state: a press and release between two polls would " ++
            "vanish, and the boundaries of a drag would blur. Motion carries the button mask, so " ++
            "a drag is motion with a button already held. Motion may be dropped when the queue " ++
            "fills; a button transition never is.",
    },
    .{
        .number = 32,
        .name = "display_acquire",
        .summary = "Take exclusive ownership of the screen.",
        .args = &.{
            .{ .name = "info", .kind = .ptr, .desc = "Receives a DisplayInfo describing the screen." },
        },
        .returns = "handle to the scanout buffer, mappable with shm_map",
        .errors = &.{ E.fault, E.busy, E.noent, E.nomem },
        .notes = "Exactly one process may own the display: a compositor and the kernel console " ++
            "both drawing into one framebuffer produce a mess neither can recover from. " ++
            "Acquiring stops the console drawing; closing the handle gives it back, cleared. " ++
            "The buffer is an ordinary shared-memory handle, so it maps like any other.",
    },
    .{
        .number = 33,
        .name = "key_read",
        .summary = "Read raw key events, claiming the keyboard.",
        .args = &.{
            .{ .name = "buf", .kind = .ptr, .desc = "Receives an array of KeyEvent." },
            .{ .name = "buf_len", .kind = .len, .desc = "Capacity in bytes." },
            .{ .name = "timeout_us", .kind = .uint, .desc = "0 to poll, 0xFFFFFFFF to block forever, else microseconds." },
        },
        .returns = "bytes written",
        .errors = &.{ E.fault, E.inval, E.timedout, E.busy, E.perm },
        .notes = "Requires Caps.display. A keyboard another program is holding is refused rather than shared: two " ++
            "programs cannot both take the same keystroke, and one that took the claim would " ++
            "leave the other racing it for every key and flush what it had not read on the way " ++
            "out. " ++
            "The first call claims the keyboard: events stop reaching the line discipline " ++
            "and arrive here instead, because a shell reading lines and a compositor reading " ++
            "keys cannot both consume the same keystroke. The claim is released when the " ++
            "process exits. Presses and releases both arrive, with the keycode for shortcuts " ++
            "and the codepoint for text.",
    },
    .{
        .number = 34,
        .name = "kill",
        .summary = "End another process, now or by asking it.",
        .args = &.{
            .{ .name = "pid", .kind = .uint, .desc = "Process to end." },
            .{ .name = "how", .kind = .uint, .desc = "An Ending: 0 now, 1 ask." },
        },
        .returns = "0 on success",
        .errors = &.{ E.noent, E.perm, E.notconn, E.inval },
        .notes = "There are no signals. `now` ends the process: it dies at its next return to " ++
            "userspace, so kernel state it holds is unwound rather than abandoned, and one " ++
            "blocked or sleeping is woken so that happens at once. `ask` raises the quit event " ++
            "the process watches and leaves the ending to it, which is how a service finishes " ++
            "what it holds before it goes; a process watching nothing cannot be asked, and " ++
            "the caller ends it. Ending `init` is refused, since nothing would collect what " ++
            "it adopts.",
    },
    .{
        .number = 35,
        .name = "pipe",
        .summary = "Create a pipe.",
        .args = &.{
            .{ .name = "out", .kind = .ptr, .desc = "Receives two u32 handles: the read end then the write end." },
        },
        .returns = "0 on success",
        .errors = &.{ E.fault, E.nomem },
        .notes = "Reading blocks until there are bytes, and returns 0 once every writer has " ++
            "closed. Writing blocks while the pipe is full, and fails with EPIPE once every " ++
            "reader has closed. The read end can be passed to wait_many, so a process waiting " ++
            "on a pipe and on something else has one blocking call.",
    },
    .{
        .number = 36,
        .name = "irq_attach",
        .summary = "Take a device interrupt line.",
        .args = &.{
            .{ .name = "gsi", .kind = .uint, .desc = "Global interrupt number, as the firmware describes it." },
        },
        .returns = "a handle",
        .errors = &.{ E.busy, E.inval, E.nomem },
        .notes = "The handle can be passed to wait_many. The line stays masked until the " ++
            "first wait, so a driver may attach before it is ready to service the device. " ++
            "The kernel's own handler masks the line and signals; everything else about the " ++
            "interrupt happens in the driver. Closing the handle gives the line back, masked.",
    },
    .{
        .number = 37,
        .name = "irq_ack",
        .summary = "Say the device has been serviced, so its line may fire again.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A handle from irq_attach." },
        },
        .returns = "0 on success",
        .errors = &.{E.badf},
        .notes = "Acknowledging a line that was not held is not an error: a driver that " ++
            "found nothing to do should say so rather than track whether one was outstanding.",
    },
    .{
        .number = 38,
        .name = "mkdir",
        .summary = "Create a directory.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Absolute or relative path." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
        },
        .returns = "0 on success",
        .errors = &.{ E.fault, E.inval, E.exists, E.noent, E.nospace, E.perm },
        .notes = "Only the last component is created; the parent must already exist. " ++
            "The new directory is written with its `.` and `..` already in place.",
    },
    .{
        .number = 39,
        .name = "set_mode",
        .summary = "Ask the display adapter for a mode.",
        .args = &.{
            .{ .name = "width", .kind = .uint, .desc = "Pixels across." },
            .{ .name = "height", .kind = .uint, .desc = "Pixels down." },
            .{ .name = "bpp", .kind = .uint, .desc = "Bits per pixel, or 0 for whatever the adapter prefers." },
        },
        .returns = "0 on success",
        .errors = &.{ E.inval, E.busy, E.perm, E.io },
        .notes = "Refused while something owns the display: changing the mode under a " ++
            "compositor would hand it a buffer of a different shape than the one it is " ++
            "drawing into. EPERM means no backend can drive this adapter, in which case " ++
            "what the firmware set is what there is.",
    },
    .{
        .number = 40,
        .name = "ioport_grant",
        .summary = "Allow this process to use a range of I/O ports directly.",
        .args = &.{
            .{ .name = "base", .kind = .uint, .desc = "First port." },
            .{ .name = "count", .kind = .len, .desc = "How many ports from there." },
        },
        .returns = "0 on success",
        .errors = &.{ E.perm, E.inval, E.nomem },
        .notes = "Needs the driver capability. Granted through the CPU's I/O permission " ++
            "bitmap rather than by mediating each access, so `in` and `out` then run at " ++
            "full speed from Ring 3. Grants accumulate and last until the process exits; " ++
            "there is no revoke, because a driver that no longer wants its ports is a " ++
            "driver that should exit.",
    },
    .{
        .number = 41,
        .name = "map_device",
        .summary = "Map a device's registers into this process.",
        .args = &.{
            .{ .name = "phys", .kind = .uint, .desc = "Physical address of the aperture." },
            .{ .name = "len", .kind = .len, .desc = "Bytes to map, rounded up to a page." },
        },
        .returns = "the address it was mapped at",
        .errors = &.{ E.perm, E.inval, E.nomem },
        .notes = "Needs the driver capability. Mapped uncached, since a write to a " ++
            "register that sat in the cache would never reach the device, and marked as " ++
            "belonging elsewhere so ending the process unmaps it without handing device " ++
            "memory to the page allocator. The mapping is taken out with shm_unmap, like " ++
            "any other. What it maps is any physical range the page allocator does not own, on the driver's word: an aperture above RAM, or the firmware's tables inside it. That is the contract rather than a bounded window, because a driver that could only map what the kernel had enumerated could not bring up a device the kernel does not know. The trust is the capability's, held by the first-party drivers in etc/services and nothing else.",
    },
    .{
        .number = 42,
        .name = "tty_mode",
        .summary = "Choose how the console delivers what is typed.",
        .args = &.{
            .{ .name = "mode", .kind = .uint, .desc = "A TtyMode: 0 cooked, 1 raw." },
        },
        .returns = "the mode in effect before the call",
        .errors = &.{E.inval},
        .notes = "Raw mode is what a shell drawing its own input line needs: it does its " ++
            "own echoing, so the kernel must not, and it needs the arrow keys, which " ++
            "produce no character and arrive as the escape sequences every terminal " ++
            "sends. The mode belongs to the console rather than to a handle, because " ++
            "there is one keyboard. A program that changes it puts it back.",
    },
    .{
        .number = 43,
        .name = "watch",
        .summary = "An event that fires when something happens.",
        .args = &.{
            .{ .name = "what", .kind = .uint, .desc = "A Watchable: 0 keys, 1 pointer, 2 children, 3 stop (Ctrl+C), 4 quit (asked to end), 5 registry (a name came or went)." },
        },
        .returns = "an event handle",
        .errors = &.{ E.inval, E.nomem },
        .notes = "For a program with more than one thing to listen to. Each of these can " ++
            "otherwise only be waited for by the call that consumes it, which forces a " ++
            "program watching several into asking each in turn. This hands back the event " ++
            "that call would have waited on, so it goes into a wait_many with everything " ++
            "else and every read afterwards is one that never blocks.",
    },
    .{
        .number = 44,
        .name = "rename",
        .summary = "Move a file or directory, replacing what is already there.",
        .args = &.{
            .{ .name = "from", .kind = .cptr, .desc = "What to move." },
            .{ .name = "from_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "to", .kind = .cptr, .desc = "Where it goes." },
            .{ .name = "to_len", .kind = .len, .desc = "Length of the path." },
        },
        .errors = &.{ E.fault, E.noent, E.exists, E.inval, E.io, E.perm },
        .notes = "Within one volume: across two this would be a copy and a delete, which " ++
            "takes time proportional to the file and fails differently, so it is refused " ++
            "rather than done silently. Replacing an existing file repoints the record " ++
            "that is already there, so the name means the old content or the new one and " ++
            "never nothing, which is what makes write-then-rename worth doing on FAT. " ++
            "A directory cannot replace or be replaced.",
    },
    .{
        .number = 45,
        .name = "set_keymap",
        .summary = "Choose which keyboard layout the keys mean.",
        .args = &.{
            .{ .name = "layout", .kind = .uint, .desc = "A keymaps.Name, which is its index in the layout table." },
        },
        .errors = &.{E.inval},
        .notes = "The layouts are compiled into the kernel and userspace names them by the " ++
            "same list, so the number crossing here means the same layout on both sides. " ++
            "There is no call to read it back: the setting is where it is written down and " ++
            "reading the file is reading the answer.",
    },
    .{
        .number = 46,
        .name = "mount",
        .summary = "Attach a volume at a path.",
        .args = &.{
            .{ .name = "device", .kind = .cptr, .desc = "Volume name, as `disk` lists it." },
            .{ .name = "device_len", .kind = .len, .desc = "Length of the name." },
            .{ .name = "path", .kind = .cptr, .desc = "Where it goes. Must exist as a directory of the mount above it." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "flags", .kind = .flags, .desc = "MountFlags: bit 0 read-only, bit 1 removable." },
        },
        .errors = &.{ E.fault, E.noent, E.exists, E.inval, E.nomem, E.perm },
        .notes = "Requires Caps.mount. The longest mount path matching a lookup wins, so a " ++
            "volume attached deeper shadows what the one above it had there.",
    },
    .{
        .number = 47,
        .name = "unmount",
        .summary = "Detach the volume at a path, flushing it first.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "A mount point, exactly as it was mounted." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
        },
        .errors = &.{ E.fault, E.noent, E.busy, E.perm },
        .notes = "Requires Caps.mount. Refused while anything on the volume is open, because " ++
            "a handle to a volume that no longer exists has no answer to give. FAT has no " ++
            "journal, so the flush is the only thing that puts written data on the medium.",
    },
    .{
        .number = 48,
        .name = "ftruncate",
        .summary = "Make an open file exactly this long.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "An open file." },
            .{ .name = "size", .kind = .len, .desc = "Bytes the file should end up holding." },
        },
        .errors = &.{ E.badf, E.inval, E.io, E.perm },
        .notes = "Shrinking gives back what is past the new end. Growing only moves the end: " ++
            "the space between is allocated when something writes into it, so a file made " ++
            "large and left alone costs a directory entry and nothing more.",
    },
    .{
        .number = 49,
        .name = "quiesce",
        .summary = "Flush and unmount everything, and return.",
        .errors = &.{E.perm},
        .notes = "Requires Caps.power. The half of a shutdown only the kernel can do, for a " ++
            "caller that will finish it: entering a sleep state properly means evaluating " ++
            "the firmware's own methods first, which is an interpreter's job. Nothing is " ++
            "mounted afterwards, so a caller that needs a file should have read it already.",
    },
    .{
        .number = 50,
        .name = "dma_alloc",
        .summary = "Allocate physically contiguous DMA memory.",
        .args = &.{
            .{ .name = "size", .kind = .len, .desc = "Bytes, rounded up to a page." },
            .{ .name = "phys", .kind = .cptr, .desc = "Where the physical base is written." },
        },
        .returns = "handle to map with shm_map",
        .errors = &.{ E.perm, E.fault, E.inval, E.nomem },
        .notes = "Requires Caps.driver. The promise shm_create does not make: one " ++
            "contiguous physical run, addressable by a DMA engine. Maps cached; the " ++
            "frames go back to the allocator when the last reference closes.",
    },
    .{
        .number = 51,
        .name = "claim_device",
        .summary = "Say a userspace driver now drives this device.",
        .args = &.{
            .{ .name = "bus", .kind = .uint, .desc = "PCI bus number." },
            .{ .name = "device", .kind = .uint, .desc = "PCI device number." },
            .{ .name = "function", .kind = .uint, .desc = "PCI function number." },
        },
        .returns = "0",
        .errors = &.{ E.perm, E.noent, E.busy, E.inval },
        .notes = "Requires Caps.driver. Claims are exclusive and must be taken before " ++
            "enabling MMIO, interrupts or bus mastering. A claim is released explicitly " ++
            "after failed bring-up or automatically when the process exits.",
    },
    .{
        .number = 52,
        .name = "pci_read",
        .summary = "Read one dword of PCI configuration space.",
        .args = &.{
            .{ .name = "location", .kind = .uint, .desc = "bus << 8 | device << 3 | function." },
            .{ .name = "offset", .kind = .uint, .desc = "Register offset, dword aligned." },
        },
        .returns = "the register's value",
        .errors = &.{ E.perm, E.inval },
        .notes = "Requires Caps.driver. The two configuration ports are one shared " ++
            "index pair; every access in the system goes through the kernel so no " ++
            "two of them can interleave. Narrower reads are cut from the dword by " ++
            "the caller.",
    },
    .{
        .number = 53,
        .name = "pci_write",
        .summary = "Write one dword of PCI configuration space.",
        .args = &.{
            .{ .name = "location", .kind = .uint, .desc = "bus << 8 | device << 3 | function." },
            .{ .name = "offset", .kind = .uint, .desc = "Register offset, dword aligned." },
            .{ .name = "value", .kind = .uint, .desc = "The dword to write." },
        },
        .returns = "0",
        .errors = &.{ E.perm, E.inval },
        .notes = "Requires Caps.driver. Read-modify-write for narrower widths is the " ++
            "caller's, made safe by every access sharing the kernel's one pair.",
    },
    .{
        .number = 54,
        .name = "console_claim",
        .summary = "Become the console's foreground.",
        .args = &.{},
        .returns = "0",
        .errors = &.{E.perm},
        .notes = "Requires Caps.display. From this call on, only the claimer and its descendants render to " ++
            "the console; everything else's lines go to the kernel's ring alone, " ++
            "where the log tool reads them. The boot narrates onto the console " ++
            "because nothing has claimed it yet; the shell claims it when the " ++
            "console becomes a conversation.",
    },
    .{
        .number = 55,
        .name = "release_device",
        .summary = "Release a userspace driver's PCI device claim.",
        .args = &.{
            .{ .name = "bus", .kind = .uint, .desc = "PCI bus number." },
            .{ .name = "device", .kind = .uint, .desc = "PCI device number." },
            .{ .name = "function", .kind = .uint, .desc = "PCI function number." },
        },
        .returns = "0",
        .errors = &.{ E.perm, E.noent, E.inval },
        .notes = "Requires Caps.driver. PCI decoding, bus mastering and INTx are disabled " ++
            "before the claim is released. Process exit performs the same quiesce before " ++
            "freeing DMA memory.",
    },
    .{
        .number = 56,
        .name = "boot_ok",
        .summary = "Report that the boot has reached a usable state.",
        .returns = "0 on success",
        .errors = &.{E.perm},
        .notes = "Requires Caps.power, which makes it init's call. Stands the kernel's " ++
            "boot watchdog down: without the report, a boot that stops making progress " ++
            "ends in the panic screen instead of a frozen panel. Nothing else changes; " ++
            "the call is the milestone, not a mode.",
    },
    .{
        .number = 57,
        .name = "stop_all",
        .summary = "End every other process and wait for them to exit.",
        .returns = "how many threads were still exiting when the wait ended",
        .errors = &.{E.perm},
        .notes = "Requires Caps.power. The orderly half of a shutdown: drivers and " ++
            "services hold resources that only their exit releases, so they are asked " ++
            "to leave and seen out before anything is flushed or powered. The caller " ++
            "is left alone. A thread that will not unwind is left behind and reported " ++
            "in the return value rather than waited for forever.",
    },
    .{
        .number = 58,
        .name = "volume_attach",
        .summary = "Offer a volume the kernel's filesystems can mount, served by this process.",
        .args = &.{
            .{ .name = "name", .kind = .cptr, .desc = "What the volume is called, as `disk` lists it." },
            .{ .name = "name_len", .kind = .len, .desc = "Length of the name." },
            .{ .name = "info", .kind = .cptr, .desc = "A ublk.Attach: geometry in, handles out." },
        },
        .returns = "the volume's number, for the calls that serve it",
        .errors = &.{ E.fault, E.inval, E.nomem, E.perm },
        .notes = "Requires Caps.driver. The disk on a bus this kernel does not drive is " ++
            "still a disk: this is how the process driving it offers one. The reply " ++
            "carries an event to wait on and a shared area the bytes travel in, so a " ++
            "transfer is copied once rather than twice. The volume is scanned for " ++
            "partitions as it is registered, the way a disk found at boot is.",
    },
    .{
        .number = 59,
        .name = "volume_next",
        .summary = "Take the next request on a volume this process serves.",
        .args = &.{
            .{ .name = "volume", .kind = .uint, .desc = "A volume number from volume_attach." },
            .{ .name = "request", .kind = .cptr, .desc = "Where a ublk.Request is written." },
        },
        .returns = "1 when a request was taken, 0 when there was none",
        .errors = &.{ E.fault, E.inval, E.perm },
        .notes = "Requires Caps.driver. Never blocks: the server waits on the event " ++
            "volume_attach gave it and drains what is waiting, which is what keeps an " ++
            "idle disk free.",
    },
    .{
        .number = 60,
        .name = "volume_done",
        .summary = "Answer a request, waking whatever asked for it.",
        .args = &.{
            .{ .name = "volume", .kind = .uint, .desc = "A volume number from volume_attach." },
            .{ .name = "tag", .kind = .uint, .desc = "The tag the request carried." },
            .{ .name = "status", .kind = .uint, .desc = "A ublk.Status: zero is success." },
            .{ .name = "sectors", .kind = .uint, .desc = "How many sectors actually moved." },
        },
        .returns = "0 on success",
        .errors = &.{ E.inval, E.perm },
        .notes = "Requires Caps.driver. A request answered twice, or never taken, is " ++
            "ignored rather than refused: the server is not the place to work out which " ++
            "of its own answers arrived first.",
    },
    .{
        .number = 61,
        .name = "volume_detach",
        .summary = "Withdraw a volume, failing everything still waiting on it.",
        .args = &.{
            .{ .name = "volume", .kind = .uint, .desc = "A volume number from volume_attach." },
        },
        .returns = "0 on success",
        .errors = &.{ E.inval, E.perm },
        .notes = "Requires Caps.driver. What a medium being taken out looks like from " ++
            "the other side. Callers waiting on the volume are told the disk is gone " ++
            "rather than left to their deadlines.",
    },
    .{
        .number = 62,
        .name = "key_post",
        .summary = "Report keys from a keyboard this process drives.",
        .args = &.{
            .{ .name = "keys", .kind = .cptr, .desc = "An array of KeyReport: a KeyCode and whether it went down." },
            .{ .name = "count", .kind = .uint, .desc = "How many." },
        },
        .returns = "how many were taken",
        .errors = &.{ E.fault, E.inval, E.perm },
        .notes = "Requires Caps.driver. What a key *means* stays the kernel's: the layout, " ++
            "the modifiers, the composition and the layout-switch key are applied here, so " ++
            "a key on a keyboard reached over a bus and the same key on the built-in one " ++
            "mean the same thing. A driver says which key and whether it went down.",
    },
    .{
        .number = 63,
        .name = "pointer_post",
        .summary = "Report movement from a pointing device this process drives.",
        .args = &.{
            .{ .name = "reports", .kind = .cptr, .desc = "An array of PointerReport: deltas, wheel and buttons." },
            .{ .name = "count", .kind = .uint, .desc = "How many." },
        },
        .returns = "how many were taken",
        .errors = &.{ E.fault, E.inval, E.perm },
        .notes = "Requires Caps.driver. Deltas rather than positions: where the pointer " ++
            "ends up depends on the screen, which is the kernel's to know and not a " ++
            "driver's.",
    },
    .{
        .number = 64,
        .name = "realtime_set",
        .summary = "Set the wall clock from a trustworthy source.",
        .args = &.{
            .{ .name = "epoch_us", .kind = .ptr, .desc = "Pointer to an i64: microseconds since 1970-01-01 UTC." },
            .{ .name = "source", .kind = .ptr, .desc = "A short name for where the time came from, for the log." },
            .{ .name = "source_len", .kind = .len, .desc = "Length of that name." },
        },
        .errors = &.{ E.fault, E.perm, E.inval },
        .notes = "Needs the time capability. The offset is what is stored, so the clock keeps " ++
            "running from the monotonic counter and a correction steps it rather than restarting " ++
            "it. Measuring an interval across a call to this is what clock_us is for.",
    },
    .{
        .number = 65,
        .name = "shm_size",
        .summary = "How many bytes a segment holds.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "A segment, from shm_create or received over a channel." },
        },
        .returns = "the segment's size in bytes",
        .errors = &.{E.badf},
        .notes = "For whoever is handed a segment and told what is in it: a compositor given a " ++
            "surface and its geometry checks the geometry against this before reading a pixel, " ++
            "because the geometry is the client's word and the size is the kernel's.",
    },
    .{
        .number = 66,
        .name = "sync",
        .summary = "Push everything written so far through to the media.",
        .args = &.{},
        .returns = "0",
        .errors = &.{E.io},
        .notes = "Every open file's record is written with the size and time its writes " ++
            "left, as a close would. Every write already reaches the device: the block cache " ++
            "is write-through. " ++
            "What this adds is the device's own flush, so that what the drive has accepted " ++
            "into its cache is on the medium before the call returns. A program that has " ++
            "just replaced a file it must not lose calls this after the rename; nothing " ++
            "calls it after every write, because that would make every write as slow as a " ++
            "flush. Best effort on a drive whose firmware says it cannot: the call still " ++
            "returns, and the residual is the drive's, not the host's.",
    },
    .{
        .number = 67,
        .name = "pci_rescan",
        .summary = "Walk the PCI bus again, so the device table says what is there now.",
        .args = &.{},
        .returns = "0",
        .errors = &.{ E.perm, E.nosys },
        .notes = "Requires Caps.driver. The bus has no way of announcing that something " ++
            "arrived or left, so a device switched on by a firmware method is invisible " ++
            "until somebody looks again. What turns up is offered for binding and what " ++
            "stopped answering is taken out, quiesced first. A device already there keeps " ++
            "its entry and its claim: a walk over a machine that has not changed changes " ++
            "nothing.",
    },
    .{
        .number = 68,
        .name = "random",
        .summary = "Fill a buffer with unpredictable bytes.",
        .args = &.{
            .{ .name = "into", .kind = .ptr, .desc = "Buffer to fill." },
            .{ .name = "len", .kind = .len, .desc = "How many bytes to draw." },
        },
        .returns = "1 if the machine has heard enough for the bytes to be unguessable, 0 if they are only unrepeatable",
        .errors = &.{E.fault},
        .notes = "The machine has no hardware random source, so the kernel collects the " ++
            "gaps between interrupts, which vary with caches, memory refresh, bus " ++
            "traffic and the devices themselves. Those seed a stream cipher that answers " ++
            "every request, so two callers never draw the same bytes and no draw says " ++
            "anything about another. Early in a boot too little has been collected to " ++
            "call any of it unguessable: the call still fills the buffer, and returns 0 " ++
            "to say so. Anything keeping a secret has to read that answer; anything " ++
            "wanting a number nobody else picked does not.",
    },
    .{
        .number = 69,
        .name = "random_stir",
        .summary = "Add to the pool the machine's randomness is drawn from.",
        .args = &.{
            .{ .name = "bytes", .kind = .cptr, .desc = "Whatever the caller has that is hard to predict." },
            .{ .name = "len", .kind = .len, .desc = "How many bytes." },
        },
        .returns = "0",
        .errors = &.{ E.perm, E.fault },
        .notes = "Requires Caps.driver. For a server holding a source the kernel cannot " ++
            "see: a radio hears the exact moment a frame lands, and the frames it could " ++
            "not decode at all are the band's noise. Nothing stirred in can make the " ++
            "pool worse, so the kernel does not judge what it is given, and a caller " ++
            "with nothing surprising to offer only wastes its own time. What one driver " ++
            "hears improves what every program draws.",
    },
    .{
        .number = 70,
        .name = "shm_unmap",
        .summary = "Take a mapping out of the calling process.",
        .args = &.{
            .{ .name = "at", .kind = .uint, .desc = "Any address within the mapping." },
        },
        .returns = "0",
        .errors = &.{E.inval},
        .notes = "The pages stop naming the segment's frames and the addresses are free for the " ++
            "next mapping. The segment lives on for as long as anything else holds it: a " ++
            "handle, or another mapping. A device aperture from map_device is taken out the " ++
            "same way.",
    },
    .{
        .number = 71,
        .name = "cursor_image",
        .summary = "Give the display's own pointer its picture.",
        .args = &.{
            .{ .name = "argb", .kind = .cptr, .desc = "Pixels, alpha in the top byte, row after row." },
            .{ .name = "argb_len", .kind = .len, .desc = "How many bytes of them there are." },
            .{ .name = "wide", .kind = .uint, .desc = "Pixels across; the rest is how many rows." },
            .{ .name = "hot_x", .kind = .uint, .desc = "Where the point sits across the picture." },
            .{ .name = "hot_y", .kind = .uint, .desc = "Where the point sits down it." },
        },
        .returns = "0",
        .errors = &.{ E.fault, E.perm, E.inval, E.nodev },
        .notes = "The display engine carries this over the screen, so moving the pointer costs " ++
            "a register write rather than reading back what it covered and putting it again. " ++
            "ENODEV means the adapter has no plane, which is the answer on most machines and " ++
            "is why DisplayInfo says whether there is one: a caller that asks anyway draws " ++
            "its own pointer. Only the display's owner may set it.",
    },
    .{
        .number = 72,
        .name = "cursor_move",
        .summary = "Put the display's own pointer somewhere, or take it off the screen.",
        .args = &.{
            .{ .name = "x", .kind = .int, .desc = "Across, from the screen's corner." },
            .{ .name = "y", .kind = .int, .desc = "Down from it." },
            .{ .name = "shown", .kind = .uint, .desc = "Non-zero to show it, zero to take it off." },
        },
        .returns = "0",
        .errors = &.{ E.perm, E.nodev },
        .notes = "Signed, because a pointer whose point is near the left or the top edge has " ++
            "its picture hanging off it. The whole cost of moving the pointer once a picture " ++
            "has been given: nothing is drawn and nothing is read.",
    },
    .{
        .number = 73,
        .name = "log_read",
        .summary = "Read what the record has gained since a reader last looked.",
        .args = &.{
            .{ .name = "cursor", .kind = .ptr, .desc = "A LogCursor: read for where the reader got to, written with where it is now." },
            .{ .name = "buf", .kind = .ptr, .desc = "Where the bytes go." },
            .{ .name = "buf_len", .kind = .len, .desc = "How much room there is." },
        },
        .returns = "How many bytes were written into buf",
        .errors = &.{ E.fault, E.inval },
        .notes = "The position is a total ever written rather than a place in the ring, so it " ++
            "does not wrap and a reader holds one number. A reader further behind than the " ++
            "ring is deep is taken to the oldest byte still held and told how much it lost, " ++
            "rather than handed a record with a silent hole in it. A cursor starting at zero " ++
            "gets whatever the ring holds. Answers at once whether or not there is anything: " ++
            "a reader waits on log_watch and drains here.",
    },
    .{
        .number = 74,
        .name = "log_watch",
        .summary = "An event signalled whenever the record grows.",
        .args = &.{},
        .returns = "A handle to wait on",
        .errors = &.{E.nomem},
        .notes = "One event for the machine, handed to whoever asks. Signalled once and not " ++
            "again until somebody reads, so a boot that says a hundred things wakes a " ++
            "follower once per pass rather than a hundred times. What it is for is carrying " ++
            "the machine's own account of itself out of it: this machine has no serial port " ++
            "of its own, so a follower writing to a USB one is the only way a boot is read " ++
            "as text rather than photographed.",
    },
    .{
        .number = 75,
        .name = "suspend_to_memory",
        .summary = "Stop the machine with its memory alive, and return when it wakes.",
        .args = &.{},
        .returns = "1 if it slept and woke, 0 if the machine refused",
        .errors = &.{ E.perm, E.nodev },
        .notes = "A call that takes as long as the sleep does and then comes back, which is " ++
            "the whole difference from shutdown. The caller is left running and every other " ++
            "program with it: what the kernel does here is write the filesystems out, save " ++
            "what the processor will not keep, and put that back on the other side. Quieting " ++
            "the devices and waking them again is each service's own to do around this call. " ++
            "Refused on a machine whose firmware names no such state, which is what nodev " ++
            "says.",
    },
    .{
        .number = 76,
        .name = "wake_watch",
        .summary = "An event signalled whenever the machine has woken from a suspend.",
        .args = &.{},
        .returns = "A handle to wait on",
        .errors = &.{ E.nomem, E.perm },
        .notes = "Requires Caps.driver or Caps.display: the table of watchers is small, and " ++
            "a program holding none of the machine's hardware has nothing to take back. " ++
            "One event per watcher, each signalled on every wake. What a service that " ++
            "drives hardware waits on: a part that lost its power lost everything its " ++
            "driver believed about it, and nothing but that driver can say what it should " ++
            "hold instead. An event rather than being told directly, because whoever did " ++
            "the telling would be inside its own request while it told, and a driver taking " ++
            "its device back has questions for the other services as it does so.",
    },
    .{
        .number = 77,
        .name = "check_volume",
        .summary = "Check a mounted volume against itself, repairing what can be repaired.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "A mount point, exactly as it was mounted." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
            .{ .name = "report", .kind = .ptr, .desc = "Where to write the CheckReport." },
            .{ .name = "flags", .kind = .flags, .desc = "CheckFlags: bit 0 report only." },
        },
        .errors = &.{ E.fault, E.noent, E.busy, E.nomem, E.perm, E.io },
        .notes = "Requires Caps.mount. Runs at mount time by itself on a volume that was " ++
            "not unmounted cleanly; this is the same check asked for by hand. Repairs are " ++
            "refused on a read-only volume, which reports and changes nothing. A volume " ++
            "holding clusters claimed by two chains is reported and not repaired, because " ++
            "nothing on the medium says which chain has the better claim.",
    },
    .{
        .number = 78,
        .name = "format_volume",
        .summary = "Make a new filesystem on a volume, destroying what is on it.",
        .args = &.{
            .{ .name = "device", .kind = .cptr, .desc = "Volume name, as `disk` lists it." },
            .{ .name = "device_len", .kind = .len, .desc = "Length of the name." },
            .{ .name = "flags", .kind = .flags, .desc = "FormatFlags: bits 0-1 the FAT width, 0 to choose." },
        },
        .errors = &.{ E.fault, E.noent, E.busy, E.inval, E.perm, E.io },
        .notes = "Requires Caps.mount. Refused while the volume is mounted. Everything on " ++
            "the volume becomes unreachable: the tables and the root are written afresh, " ++
            "and nothing reads the data area again.",
    },
    .{
        .number = 79,
        .name = "grow_volume",
        .summary = "Extend the filesystem on a volume over the whole of it.",
        .args = &.{
            .{ .name = "device", .kind = .cptr, .desc = "Volume name, as `disk` lists it." },
            .{ .name = "device_len", .kind = .len, .desc = "Length of the name." },
            .{ .name = "report", .kind = .ptr, .desc = "Where to write the GrowReport." },
        },
        .errors = &.{ E.fault, E.noent, E.busy, E.inval, E.nomem, E.perm, E.io },
        .notes = "Requires Caps.mount. Refused while the volume is mounted, and refused " ++
            "when the filesystem already fills it or when the larger volume would need a " ++
            "wider FAT than it has. A bigger volume needs a bigger table, and the table " ++
            "sits in front of the data, so the data moves: losing power part way through " ++
            "that leaves the volume unreadable, since FAT has no journal.",
    },
    .{
        .number = 80,
        .name = "fsync",
        .summary = "Put one open file on the medium: its record, then the drive's cache.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "An open file." },
        },
        .returns = "0",
        .errors = &.{ E.badf, E.io, E.nodev },
        .notes = "A file's size and time reach its record on close, on this call, on sync " ++
            "and before a suspend, and not on every write. A program that must not lose " ++
            "what it has written so far, while keeping the file open, calls this.",
    },
    .{
        .number = 81,
        .name = "broadcast_create",
        .summary = "Create a broadcast: one thing told to many listeners.",
        .returns = "handle to the new broadcast",
        .errors = &.{E.nomem},
        .notes = "An event releases one waiter per signal, so a service with several " ++
            "watchers gives each its own event, from broadcast_listen, and signals them all " ++
            "with broadcast_signal. The broadcast itself stays with this process: it cannot " ++
            "be sent or inherited, so only its maker can signal it.",
    },
    .{
        .number = 82,
        .name = "broadcast_listen",
        .summary = "A new listener's event on a broadcast.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "The broadcast." },
        },
        .returns = "handle to the listener's event, to send to the watcher and close",
        .errors = &.{ E.badf, E.nomem },
        .notes = std.fmt.comptimePrint(
            "The broadcast keeps a hold on each event; one whose every other holder has " ++
                "closed it is let go of at the next listen or signal. At most {d} listeners " ++
                "listen at once; nomem past that.",
            .{@import("limits.zig").BROADCAST_LISTENERS},
        ),
    },
    .{
        .number = 83,
        .name = "broadcast_signal",
        .summary = "Signal every listener of a broadcast.",
        .args = &.{
            .{ .name = "handle", .kind = .handle, .desc = "The broadcast." },
        },
        .errors = &.{E.badf},
    },
    .{
        .number = 84,
        .name = "medium_watch",
        .summary = "An event signalled once the boot medium's own volumes are all mounted.",
        .args = &.{},
        .returns = "A handle to wait on",
        .errors = &.{ E.noent, E.nomem, E.perm },
        .notes = "Requires Caps.spawn: what waits on this decides what starts. noent when " ++
            "no volume the boot medium carries is still to come, which is the answer where " ++
            "they were mounted before the first program ran. A medium behind a bus that " ++
            "starts late, as a card reader on USB is, has its settings and home volumes " ++
            "mounted after the services start; what reads them once at start waits on this " ++
            "first. Checked and listened for in one step, so a volume arriving between the " ++
            "two still signals.",
    },
    .{
        .number = 85,
        .name = "rmdir",
        .summary = "Remove an empty directory.",
        .args = &.{
            .{ .name = "path", .kind = .cptr, .desc = "Path to the directory." },
            .{ .name = "path_len", .kind = .len, .desc = "Length of the path." },
        },
        .errors = &.{ E.fault, E.noent, E.inval, E.notempty, E.busy, E.perm, E.io },
        .notes = "Empty is what the FAT specification calls empty: nothing but the . and .. " ++
            "records. A directory holding anything is refused with ENOTEMPTY, and removing what " ++
            "is inside it first is the caller's to do. A mount point is busy.",
    },
};

// Numbers must be unique and contiguous from zero: the dispatcher indexes the
// table directly, and a gap would silently dispatch the wrong call.
comptime {
    for (table, 0..) |sc, i| {
        if (sc.number != i) @compileError(
            "syscall table must be contiguous and in order; entry '" ++ sc.name ++ "' is out of place",
        );
    }
}

pub fn find(name: []const u8) ?Syscall {
    for (table) |sc| {
        if (std.mem.eql(u8, sc.name, name)) return sc;
    }
    return null;
}

test "a child never gets more than its parent had" {
    const parent = Caps{ .spawn = true, .display = true };

    // Asking for everything keeps what the parent has, and no more.
    const kept = parent.intersect(Caps.all);
    try std.testing.expect(kept.has(.{ .spawn = true, .display = true }));
    try std.testing.expect(!kept.has(.{ .driver = true }));

    // Asking for something the parent lacks does not conjure it.
    const asked = parent.intersect(.{ .driver = true, .spawn = true });
    try std.testing.expect(asked.has(.{ .spawn = true }));
    try std.testing.expect(!asked.has(.{ .driver = true }));
}

test "capabilities only ever shrink down the tree" {
    var caps = Caps.all;
    // Three generations, each dropping one.
    caps = caps.intersect(.{ .spawn = true, .kill = true, .display = true });
    caps = caps.intersect(.{ .spawn = true, .kill = true });
    caps = caps.intersect(.{ .spawn = true });

    try std.testing.expect(caps.has(.{ .spawn = true }));
    try std.testing.expect(!caps.has(.{ .kill = true }));
    try std.testing.expect(!caps.has(.{ .display = true }));
}

test "holding several is all of them, not any of them" {
    const caps = Caps{ .spawn = true };
    try std.testing.expect(!caps.has(.{ .spawn = true, .kill = true }));
    try std.testing.expect(Caps.all.has(.{ .spawn = true, .kill = true }));
}
