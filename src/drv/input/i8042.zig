//! i8042 keyboard controller.
//!
//! Verified present on the target: PS/2 keyboard on IRQ1 and touchpad on IRQ12,
//! through the ENE KB3310 embedded controller acting as the KBC.
//!
//! Scancode **set 1** is decoded, which is what the controller produces with
//! its default translation enabled. Set 2 without translation is arguably
//! cleaner, but switching means talking the keyboard out of a state the BIOS
//! left it in, and getting that wrong on a machine with no serial port means a
//! dead keyboard and no way to see why.

const console = @import("../../kernel/console.zig");
const input = @import("../../kernel/input.zig");
const keymap = @import("../../kernel/keymap.zig");
const hal = @import("../../kernel/hal.zig");
const lib = @import("lib");
const clock = @import("../../kernel/clock.zig");
const sched = @import("../../kernel/sched.zig");

pub const DATA = 0x60;
pub const STATUS = 0x64;
pub const COMMAND = 0x64;

/// The ISA line the keyboard half of this controller is wired to.
const KEYBOARD_LINE = 1;

/// The status register, one read.
pub const Status = packed struct(u8) {
    /// A byte is waiting to be read.
    output_full: bool = false,
    /// The controller has not yet taken the last byte written.
    input_full: bool = false,
    _2: u3 = 0,
    /// The waiting byte came from the second port rather than the keyboard.
    from_aux: bool = false,
    _6: u2 = 0,
};

pub fn status() Status {
    return @bitCast(hal.inb(STATUS));
}

/// One controller, two devices. The keyboard is below; the pointing device
/// lives in `ps2mouse.zig` and reaches the controller through these.
pub fn waitInputClear() void {
    var spins: u32 = 0;
    while (status().input_full and spins < 100_000) : (spins += 1) {}
}

/// Wait for a byte to be available, then take it.
pub fn readData() ?u8 {
    var spins: u32 = 0;
    while (!status().output_full) : (spins += 1) {
        if (spins >= 100_000) return null;
    }
    return hal.inb(DATA);
}

pub fn command(byte: u8) void {
    waitInputClear();
    hal.outb(COMMAND, byte);
}

/// The command that pulses the machine's reset line.
const PULSE_RESET = 0xFE;

/// Restart the machine through the controller's reset line.
///
/// Here because this file owns the controller: the ports, the status bits and
/// the commands are all its, and a caller reaching around it to write 0xFE to
/// port 0x64 would be a second place that knows them.
///
/// Polled asleep rather than spun on: a restart costs nothing before the line
/// is written, and the controller answers in microseconds, so the first look
/// usually ends the wait.
pub fn resetMachine() void {
    const deadline = sched.deadlineIn(50_000);
    while (status().input_full and hal.monotonicMicros() < deadline) {
        sched.sleepMicros(1_000);
    }
    command(PULSE_RESET);
}

pub fn writeData(byte: u8) void {
    waitInputClear();
    hal.outb(DATA, byte);
}

/// The controller's configuration byte.
///
/// Named fields rather than a comment beside a mask: which bit does what here
/// is not guessable from the number, and the one line that changes it should
/// say what it is turning on.
pub const Config = packed struct(u8) {
    keyboard_interrupt: bool = false,
    mouse_interrupt: bool = false,
    /// Set by the firmware once it has finished its own self-test.
    system_flag: bool = false,
    _zero: u1 = 0,
    keyboard_clock_off: bool = false,
    mouse_clock_off: bool = false,
    /// Scan code set 1 translation, which the firmware has usually enabled.
    translate: bool = false,
    _reserved: u1 = 0,
};

/// The controller's configuration byte, or null when the controller did
/// not answer or never gave the same byte twice. A byte of zeros would be as
/// good an answer as any, and writing it back with one bit changed would
/// silently switch off the translation and the clocks the firmware set up.
pub fn config() ?Config {
    var port = ConfigPort{};
    return @bitCast(lib.ps2.settledConfig(&port) orelse return null);
}

const ConfigPort = struct {
    pub fn read(_: *ConfigPort) ?u8 {
        command(0x20);
        return readData();
    }

    pub fn pause(_: *ConfigPort) void {
        clock.stallMicros(lib.ps2.CONFIG_PAUSE_US);
    }
};

/// What the controller can physically hold in its output buffer. A drain
/// that reads more than this is reading a stuck flag, and must cost one
/// pass rather than the machine.
pub const BUFFERED_MAX = 32;

/// Throw away whatever is in the output buffer, up to what it can hold:
/// what the firmware left there, or what a probe left half done.
pub fn drain() void {
    var drained: u32 = 0;
    while (status().output_full and drained < BUFFERED_MAX) : (drained += 1) {
        _ = hal.inb(DATA);
    }
}

pub fn setConfig(value: Config) void {
    command(0x60);
    writeData(@bitCast(value));
}

const KeyCode = input.KeyCode;

/// Scancode set 1, unprefixed. Index is the make code; break codes are the
/// make code with bit 7 set.
const SET1 = blk: {
    var t: [128]KeyCode = @splat(.none);
    t[0x01] = .escape;
    t[0x02] = .n1;
    t[0x03] = .n2;
    t[0x04] = .n3;
    t[0x05] = .n4;
    t[0x06] = .n5;
    t[0x07] = .n6;
    t[0x08] = .n7;
    t[0x09] = .n8;
    t[0x0A] = .n9;
    t[0x0B] = .n0;
    t[0x0C] = .minus;
    t[0x0D] = .equal;
    t[0x0E] = .backspace;
    t[0x0F] = .tab;
    t[0x10] = .q;
    t[0x11] = .w;
    t[0x12] = .e;
    t[0x13] = .r;
    t[0x14] = .t;
    t[0x15] = .y;
    t[0x16] = .u;
    t[0x17] = .i;
    t[0x18] = .o;
    t[0x19] = .p;
    t[0x1A] = .bracket_left;
    t[0x1B] = .bracket_right;
    t[0x1C] = .enter;
    t[0x1D] = .control_left;
    t[0x1E] = .a;
    t[0x1F] = .s;
    t[0x20] = .d;
    t[0x21] = .f;
    t[0x22] = .g;
    t[0x23] = .h;
    t[0x24] = .j;
    t[0x25] = .k;
    t[0x26] = .l;
    t[0x27] = .semicolon;
    t[0x28] = .apostrophe;
    t[0x29] = .grave;
    t[0x2A] = .shift_left;
    t[0x2B] = .backslash;
    t[0x2C] = .z;
    t[0x2D] = .x;
    t[0x2E] = .c;
    t[0x2F] = .v;
    t[0x30] = .b;
    t[0x31] = .n;
    t[0x32] = .m;
    t[0x33] = .comma;
    t[0x34] = .period;
    t[0x35] = .slash;
    t[0x36] = .shift_right;
    t[0x37] = .keypad_asterisk;
    t[0x38] = .alt_left;
    t[0x39] = .space;
    t[0x3A] = .caps_lock;
    t[0x3B] = .f1;
    t[0x3C] = .f2;
    t[0x3D] = .f3;
    t[0x3E] = .f4;
    t[0x3F] = .f5;
    t[0x40] = .f6;
    t[0x41] = .f7;
    t[0x42] = .f8;
    t[0x43] = .f9;
    t[0x44] = .f10;
    t[0x45] = .num_lock;
    t[0x46] = .scroll_lock;
    t[0x47] = .kp7;
    t[0x48] = .kp8;
    t[0x49] = .kp9;
    t[0x4A] = .kp_minus;
    t[0x4B] = .kp4;
    t[0x4C] = .kp5;
    t[0x4D] = .kp6;
    t[0x4E] = .kp_plus;
    t[0x4F] = .kp1;
    t[0x50] = .kp2;
    t[0x51] = .kp3;
    t[0x52] = .kp0;
    t[0x53] = .kp_period;
    // The extra key ISO keyboards have beside left shift. AZERTY uses it, so
    // omitting it would lose `< > \` on the target machine's own keyboard.
    t[0x56] = .iso_extra;
    t[0x57] = .f11;
    t[0x58] = .f12;
    break :blk t;
};

/// Keys that arrive prefixed with 0xE0.
const SET1_EXTENDED = blk: {
    var t: [128]KeyCode = @splat(.none);
    t[0x1C] = .kp_enter;
    t[0x1D] = .control_right;
    t[0x35] = .kp_slash;
    t[0x38] = .alt_right;
    t[0x47] = .home;
    t[0x48] = .up;
    t[0x49] = .page_up;
    t[0x4B] = .left;
    t[0x4D] = .right;
    t[0x4F] = .end;
    t[0x50] = .down;
    t[0x51] = .page_down;
    t[0x52] = .insert;
    t[0x53] = .delete;
    t[0x5B] = .super_left;
    t[0x5C] = .super_right;
    t[0x5D] = .menu;
    break :blk t;
};

var expecting_extended = false;

/// Bytes of a Pause sequence still to come after its 0xE1. The sequence is
/// E1 1D 45 E1 9D C5: each prefix carries two bytes that are not keys of
/// their own (scan set 1; Linux atkbd counts them off the same way).
var pause_left: u2 = 0;

/// Called for a key event that no text consumer should see, e.g. the layout
/// switch. Returning true swallows the event.
/// Interrupt handler for IRQ1.
pub fn onKeyboardInterrupt() void {
    // Drain, because the controller may have more than one byte buffered and a
    // single read per interrupt would fall permanently behind under fast typing.
    // Bounded by what the controller can physically buffer: a stuck flag with
    // nothing behind it must cost one interrupt, not the machine.
    var drained: u8 = 0;
    while (drained < BUFFERED_MAX) : (drained += 1) {
        const now = status();
        if (!now.output_full) break;
        // Both devices share one output buffer. A byte flagged as coming from
        // the second port is the pointing device's, and reading it here would
        // consume half a movement packet.
        if (now.from_aux) return;

        const byte = hal.inb(DATA);

        if (byte == 0xE0) {
            expecting_extended = true;
            continue;
        }
        // Pause produces no key. Its prefix and the two bytes after each
        // are skipped; read alone they are Control and Num Lock.
        if (pause_left > 0) {
            pause_left -= 1;
            continue;
        }
        if (byte == 0xE1) {
            pause_left = 2;
            continue;
        }

        const released = byte & 0x80 != 0;
        const make = byte & 0x7F;

        const code = if (expecting_extended) SET1_EXTENDED[make] else SET1[make];
        expecting_extended = false;

        // What a key means is the input core's decision, not this
        // controller's: this file knows scancodes and nothing else.
        input.postKey(code, !released);
    }
}

pub fn init() void {
    // Interrupts off while the controller is configured: reading the
    // configuration byte takes two round trips through the shared output
    // buffer, and anything that reads from it in between corrupts the value
    // written back.
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    // Flush anything the BIOS left buffered, so the first real keystroke is not
    // preceded by a stale one.
    drain();

    // Enable the keyboard's interrupt in the controller's configuration byte.
    // The rest of the byte is left as the BIOS set it: it has already worked out
    // this machine's translation and clock settings, and second-guessing that
    // on hardware with no serial port risks a keyboard that cannot report why
    // it is dead. A controller that does not say what it is set to is left
    // as it is, and the keyboard's interrupt is whatever the firmware left.
    if (config()) |read| {
        var cfg = read;
        cfg.keyboard_interrupt = true;
        setConfig(cfg);
    } else {
        console.warn("kbd: controller did not answer for its configuration; left as it is", .{});
    }

    hal.claimLegacyIrq(KEYBOARD_LINE, onIrq);

    console.info("kbd", "i8042 ready, layout {s}", .{keymap.current().name});
}

fn onIrq(_: *hal.InterruptFrame) void {
    onKeyboardInterrupt();
}

/// The controller's configuration as it stood, so it can be put back.
///
/// The translation setting is the point. Firmware works out how this
/// machine's keyboard reports and sets the controller to convert accordingly,
/// and `init` above deliberately keeps whatever it found: it is the one thing
/// about this controller nothing here could work out again. A suspend to
/// memory takes it, and a controller that comes back without it hands over
/// codes from a different set, which reads as a keyboard typing other
/// people's letters rather than as a keyboard that is broken.
var stowed: ?Config = null;

pub fn stow() void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    stowed = config();
}

/// Set it up again after the power has been off it.
///
/// The configuration goes back as it was rather than being read and amended,
/// because what is there to read is the part's own reset value and says
/// nothing about this machine.
pub fn restore() void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    drain();
    if (stowed) |cfg| {
        setConfig(cfg);
    } else {
        console.warn("kbd: nothing was stowed to put back; the controller is as it woke", .{});
    }
    hal.claimLegacyIrq(KEYBOARD_LINE, onIrq);

    console.info("kbd", "i8042 ready again, layout {s}", .{keymap.current().name});
}

/// Re-check the configuration after the firmware has been asked to stop
/// emulating USB input. Firmware that proxied this controller through SMM can
/// hand it back configured for the proxy rather than for the kernel, and a
/// controller handed back with its interrupt off is a dead keyboard with no
/// error anywhere.
pub fn reassert() void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    drain();

    var cfg = config() orelse {
        console.warn("kbd: controller did not answer for its configuration; left as it is", .{});
        return;
    };
    if (cfg.keyboard_interrupt) {
        console.debug("kbd", "controller kept its interrupt enable", .{});
        return;
    }
    cfg.keyboard_interrupt = true;
    setConfig(cfg);
    console.debug("kbd", "controller lost its interrupt enable, restored", .{});
}
