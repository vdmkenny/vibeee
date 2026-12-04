#!/bin/sh
# Boot a target in QEMU, optionally type at it, capture the screen as PNG.
#
# Exists because "screenshot the running kernel" is the main way to see what
# happened on a machine with no serial port, and it should be one command.
#
#   tools/qemu-shot.sh <out.png> [-t "text to type"] [-m "monitor commands"]
#                      [-w seconds] [-d seconds] [-p seconds] [-s seconds]
#                      [-- qemu args]
#
# `-w` is how long to wait for the boot to report itself done before typing;
# the wait ends as soon as it does. `-d` is how much longer to wait after
# that, for a machine whose removable storage arrives once the boot has
# reported: a volume is mounted when the bus finds it, which is after.
#
# `-p` is the pause after each typed line, for a line whose command takes
# longer than a moment: keys typed while it runs are not read by the shell.
#
# `-m` sends raw QEMU monitor commands after the typing, one per line, which is
# how the pointing device is exercised: `mouse_move dx dy`, `mouse_button mask`
# with 1 left, 2 middle, 4 right. A line of `wait-for TEXT` is not a monitor
# command: it holds the rest of the sequence until the machine says TEXT, which
# is how a step that has to happen in order stays in order on a loaded host. A
# line of `wait-new TEXT` holds it until TEXT is said once more than it had
# been when the line was reached, for a machine that says the same thing
# again, such as a second boot after a reboot. A line of `type TEXT` types
# TEXT and enters it, as a line of `-t` is, at that point in the sequence.
#
# The CPU model comes from QEMU_CPU, which the Makefile exports. It must match
# the target: emulating something less capable than the real Celeron M makes
# user code fault on instructions the hardware would have run, which looks
# exactly like a kernel bug and is not one.
set -e

: "${QEMU_CPU:=pentium3,+sse2,+pae,+nx,-sse3}"
: "${QEMU_MEM:=512M}"

OUT="$1"; shift
TYPE=""
# How long to leave the machine alone before the shot. A program that reads
# a large file has not drawn anything yet a second after being asked to run,
# and a screenshot taken then says nothing about whether it works.
SETTLE=1
MONITOR=""
# The longest the machine is given to report a finished boot before it is
# typed at anyway. A boot that never reports is a boot worth screenshotting.
BOOT_WAIT=3
# What a finished boot says. Every image runs the same init.
READY="boot reported done"
# How long the machine is left alone after that. The prompt is drawn before
# it, so this is only for what is still arriving as the boot reports.
AFTER_READY=0.5
PAUSE=0.6

while [ $# -gt 0 ]; do
    case "$1" in
        -t) TYPE="$2"; shift 2 ;;
        -m) MONITOR="$2"; shift 2 ;;
        -w) BOOT_WAIT="$2"; shift 2 ;;
        -d) AFTER_READY="$2"; shift 2 ;;
        -p) PAUSE="$2"; shift 2 ;;
        -s) SETTLE="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done

SOCK=$(mktemp -u /tmp/vibeee-mon.XXXXXX)
PPM=$(mktemp -u /tmp/vibeee-shot.XXXXXX).ppm

# The console is mirrored to the serial port (platform.zig), so the whole boot
# log and every command's output land here as text. The target machine has no
# serial port, which is why the QR panic screen exists, but QEMU does: reading
# a transcript beats reading a screenshot for everything except what the screen
# itself looks like.
LOG="${OUT%.png}.log"

# The previous boot's emulator holds this disk image's lock until it has
# actually gone, and it is not always gone the instant it was asked to be. A
# launch that loses that race exits at once and says so, so the answer is to
# wait a moment and ask again rather than to guess how long is long enough
# beforehand.
start() {
    # The socket file is what says it is running, so a previous attempt's
    # must not be lying there: the emulator creates its monitor socket and
    # then exits on the disk image's lock in the same instant, and the
    # socket it left behind reads exactly like one that is being listened
    # on. Cleared before every attempt.
    rm -f "$SOCK"

    qemu-system-i386 -machine pc -cpu "$QEMU_CPU" -m "$QEMU_MEM" -no-reboot \
        -display none -vga none -device VGA,edid=on,xres=800,yres=600 -serial "file:$LOG" \
        -monitor "unix:$SOCK,server,nowait" "$@" &
    QPID=$!

    # Up to fifteen seconds for the monitor socket, which is what says it is
    # running. A loaded host is slow to get there, and the wait costs nothing
    # on one that is not: it ends as soon as the socket appears.
    i=0
    while [ ! -S "$SOCK" ] && [ $i -lt 150 ]; do
        if ! kill -0 "$QPID" 2>/dev/null; then QPID=""; return 1; fi
        sleep 0.1
        i=$((i + 1))
    done
    # Alive as well as listening: the socket appears a moment before an
    # emulator that cannot take the image gives up, so a socket alone is
    # not a machine that started.
    if [ -S "$SOCK" ] && kill -0 "$QPID" 2>/dev/null; then return 0; fi
    if ! kill -0 "$QPID" 2>/dev/null; then QPID=""; rm -f "$SOCK"; return 1; fi

    # Alive, but it never opened its monitor. Left running it would keep the
    # image's write lock, and every later attempt would fail to take it: the
    # one this gives up on is stopped before the next is started.
    kill "$QPID" 2>/dev/null || true
    i=0
    while kill -0 "$QPID" 2>/dev/null && [ $i -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    QPID=""
    return 1
}

# Killed and then waited out, by asking whether it is still there: the next
# boot opens the same image, and the lock outlives the request to stop.
gone() {
    [ -n "$QPID" ] || { rm -f "$SOCK"; return; }
    kill "$QPID" 2>/dev/null || true
    i=0
    while kill -0 "$QPID" 2>/dev/null && [ $i -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    # Asked to stop and still there: the image's write lock outlives the
    # process, and the next boot opens the same image. Taken away rather than
    # left, because a run that cannot start says nothing about the system.
    if kill -0 "$QPID" 2>/dev/null; then
        kill -9 "$QPID" 2>/dev/null || true
        while kill -0 "$QPID" 2>/dev/null; do sleep 0.1; done
    fi
    rm -f "$SOCK"
}
trap gone EXIT

# Long enough to outlast the previous boot letting go of the image: the lock
# is released when that process is reaped, which under load is seconds after
# it was asked to stop.
QPID=""
tries=0
while [ $tries -lt 40 ]; do
    if start "$@"; then break; fi
    tries=$((tries + 1))
    sleep 0.5
done

if [ ! -S "$SOCK" ]; then
    echo "the emulator would not start after $tries attempts; its own reason is above" >&2
    exit 1
fi

# And for the machine, on the same principle. A key sent before the shell
# reads it is dropped by the keyboard controller, and the command it belonged
# to reads afterwards like one that ran and printed nothing. The boot says
# when it is done on the serial line the rest of the transcript arrives on,
# so the wait ends on that; `-w` is only how long to wait for it.
ticks=$(awk -v s="$BOOT_WAIT" 'BEGIN { printf "%d", (s * 10) + 0.5 }')
i=0
while [ $i -lt "$ticks" ]; do
    grep -q "$READY" "$LOG" 2>/dev/null && break
    sleep 0.1
    i=$((i+1))
done
sleep "$AFTER_READY"

# One monitor command. The monitor serves one connection at a time and refuses
# a connection made while it is busy, so a refused one is made again, up to 50
# times.
monitor() {
    refused=0
    until printf '%s\n' "$1" | nc -U "$SOCK" >/dev/null 2>&1; do
        refused=$((refused + 1))
        [ "$refused" -lt 50 ] || return 0
        sleep 0.05
    done
}

# Translate a character to the QEMU monitor's key name. The monitor speaks
# scancode names, not text, so anything typed has to be spelled out.
keyname() {
    case "$1" in
        ' ') echo spc ;;
        '/') echo slash ;;
        '-') echo minus ;;
        '.') echo dot ;;
        ',') echo comma ;;
        '=') echo equal ;;
        ';') echo semicolon ;;
        "'") echo apostrophe ;;
        '[') echo bracket_left ;;
        ']') echo bracket_right ;;
        '\\') echo backslash ;;
        # Shifted punctuation. The monitor speaks scancodes, so anything
        # needing shift on a US layout has to say so; an unmapped character is
        # dropped silently, which makes a test line run as something else.
        '>') echo shift-dot ;;
        '<') echo shift-comma ;;
        '|') echo shift-backslash ;;
        '_') echo shift-minus ;;
        '+') echo shift-equal ;;
        ':') echo shift-semicolon ;;
        '"') echo shift-apostrophe ;;
        '?') echo shift-slash ;;
        '!') echo shift-1 ;;
        '@') echo shift-2 ;;
        '#') echo shift-3 ;;
        '$') echo shift-4 ;;
        '%') echo shift-5 ;;
        '^') echo shift-6 ;;
        '&') echo shift-7 ;;
        '*') echo shift-8 ;;
        '(') echo shift-9 ;;
        ')') echo shift-0 ;;
        [a-z0-9]) echo "$1" ;;
        [A-Z]) echo "shift-$(printf '%s' "$1" | tr 'A-Z' 'a-z')" ;;
        *) echo "" ;;
    esac
}

# Type one line and enter it. Keys go one at a time with a pause: the guest's
# keyboard interrupt has to drain the controller between them, and a burst gets
# coalesced into missing characters.
typeLine() {
    i=1
    while [ $i -le ${#1} ]; do
        ch=$(printf '%s' "$1" | cut -c$i)
        key=$(keyname "$ch")
        [ -n "$key" ] && monitor "sendkey $key"
        sleep 0.06
        i=$((i+1))
    done
    monitor "sendkey ret"
}

if [ -n "$TYPE" ]; then
    printf '%s\n' "$TYPE" | while IFS= read -r line; do
        typeLine "$line"
        sleep "$PAUSE"
    done
fi

# A monitor line of `wait-for TEXT` is not sent to the emulator: it holds the
# rest of the sequence until that text appears in the transcript. Counting
# delays instead is what a loaded host turns into a flake, and the machine
# says when it has got somewhere far better than any number of seconds does.
awaitLine() {
    i=0
    while [ $i -lt 400 ]; do
        grep -q "$1" "$LOG" 2>/dev/null && return 0
        sleep 0.1
        i=$((i + 1))
    done
    echo "qemu-shot: nothing said \"$1\" within forty seconds" >&2
    return 1
}

# How many lines of the transcript say TEXT.
saidCount() { grep -c "$1" "$LOG" 2>/dev/null || true; }

awaitNewLine() {
    before=$(saidCount "$1")
    i=0
    while [ $i -lt 400 ]; do
        [ "$(saidCount "$1")" -gt "$before" ] && return 0
        sleep 0.1
        i=$((i + 1))
    done
    echo "qemu-shot: nothing said \"$1\" again within forty seconds" >&2
    return 1
}

if [ -n "$MONITOR" ]; then
    printf '%s\n' "$MONITOR" | while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            "wait-for "*) awaitLine "${line#wait-for }" || true ;;
            "wait-new "*) awaitNewLine "${line#wait-new }" || true ;;
            "type "*) typeLine "${line#type }" ;;
            *) monitor "$line" ;;
        esac
        sleep 0.3
    done
fi

sleep "$SETTLE"
monitor "screendump $PPM"

# The emulator writes the screendump in its own time, and under load that is
# not within any particular second. Waited for rather than slept on, and
# waited for twice over: the file appears before it has finished being
# written, so a size that has stopped changing is what says it is done.
waited=0
while [ "$waited" -lt 100 ]; do
    if [ -s "$PPM" ]; then
        was=$(wc -c < "$PPM")
        sleep 0.1
        [ "$was" = "$(wc -c < "$PPM")" ] && break
    else
        # The monitor command is sent over a socket and its delivery is
        # not guaranteed: a screendump that was never heard never arrives,
        # however long it is waited for. So it is asked for again while it
        # is waited for, which costs nothing when the first was heard.
        if [ $((waited % 10)) -eq 9 ]; then monitor "screendump $PPM"; fi
        sleep 0.1
    fi
    waited=$((waited + 1))
done
[ -s "$PPM" ] || { echo "no screendump: guest may have died"; exit 1; }
if command -v sips >/dev/null 2>&1; then
    sips -s format png "$PPM" --out "$OUT" >/dev/null
elif command -v magick >/dev/null 2>&1; then
    magick "$PPM" "$OUT"
else
    convert "$PPM" "$OUT"
fi
rm -f "$PPM"
echo "$OUT"
# Named only when there is one, and not as the script's own answer: a
# missing log is not a failed run, and this is the last line of the script.
if [ -s "$LOG" ]; then echo "$LOG"; fi
