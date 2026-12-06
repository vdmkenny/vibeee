# Vendored third-party code

Each entry is pinned, unmodified, and used under its own licence. Nothing here
is edited in place: adaptations belong in a wrapper under `src/`, so an update
is a re-fetch rather than a merge.

## spleen

A bitmap console font by Frederic Cambus, BSD 2-Clause. See `spleen/LICENSE`.
Pinned at release `2.3.0` (2026-11-17).

Used for the framebuffer console. The `.bdf` files are the source of truth;
`src/mkfont.zig` converts them to Zig arrays at build time (`zig build fonts`),
so the generated tables in `src/fonts/` are never hand-edited.

Chosen over the video ROM's own font because it is designed for terminals and is
markedly more legible on a 7-inch panel at 133 DPI, where a glyph is about three
millimetres tall. Bitmaps rather than a scalable face: at sixteen pixels a
hand-tuned bitmap beats anything a rasteriser produces, with no hinting to get
wrong.

## ark-pixel

TakWolf's Ark Pixel font, SIL OFL 1.1. See `ark-pixel/LICENSE`.

Three faces of one family: the proportional 12px for interface text, the
monospaced 12px for the terminal, so a label and a shell share one voice, and
the proportional 16px for what is set large, a title or a figure, so large
text is a larger drawing of the same letters rather than the small ones
doubled. The 12px faces are pinned at release `2026.11.10`; the 16px face,
which later releases do not carry, at `2026.08.11`. The files are the
releases' `latin` BDF builds, unmodified: `latin` is the glyph style, not a
subset. Each covers Latin, Greek, Cyrillic and symbols, the 12px ones CJK
too. No release has currency signs, so € is not drawn. Its box-drawing glyphs are
full-width in the East Asian convention; the terminal draws its own line
glyphs from cell geometry instead, as terminals conventionally do.

`zig build fonts` converts the source to the tables in `src/lib/fonts/`,
keeping the blocks `font.Subset.interface` names, everything short of CJK,
and the image build packs those three faces into `/share/fonts.pack`. No GUI program
links them: the window manager reads the pack into a shared segment and hands
it to each client, so the glyphs are in memory once rather than once per
window.

## uACPI

Daniil Tatianin's ACPI implementation, MIT. See `uacpi/LICENSE`. Pinned at
release `7.0.0`, commit `686a9a52d9ad72690406d7cada82801377d5e2fa`
(2026-10-16). Vendored: `include` and `source`, without upstream's
`source/files.cmake`.

Chosen over writing an AML interpreter, which is what the platform design
called for before there was a C toolchain here. The reasoning that made a
hand-written one look necessary has not changed: the methods this machine needs
evaluated poke embedded-controller lines whose identities nobody has published,
so only the firmware's own bytecode knows what to do, and a table of register
offsets copied from a forum post is a way to turn off a power rail that should
have stayed on.

What changed is the cost of not writing one. uACPI includes nothing but
`stdint.h` and its neighbours, so it needs no library at all, and at some thirty
thousand lines it fits inside the size cap the design had already set aside for
a smaller interpreter of our own. An interpreter is a thing to be correct at,
not a thing to have written.

It runs in `platd` rather than in the kernel. This is bytecode from a 2007 AMI
BIOS, interpreted at runtime, and its job is to poke hardware: that belongs in a
restartable process holding a capability, not in ring 0.

## stb_image

Sean Barrett's image loader, public domain or MIT at the reader's choice. See
`stb/LICENSE`. Pinned at `1da9ade1e66195252114f5da497f244704a6c58d`, v2.34.

Chosen over writing decoders, as `design/00-vibeee.md` decided. PNG alone is
an inflate implementation and a filter pass with a decade of corner cases
behind it, and JPEG is a Huffman decoder, a dequantiser and an inverse DCT.
None of that is interesting work, all of it is work that has to be exactly
right, and this is one header with no I/O in it: the caller reads the bytes
and passes them, which is the shape a system with no standard library wants.

The blocker the design recorded is gone. It needed `malloc`, `memcpy`,
`assert` and a freestanding C toolchain, and `eeelibc` provides all of them
for uACPI and lwIP already.

Beside it, `stb_image_write.h` from the same collection, v1.19, pinned at
`6b5799bae8a1fe3792691ef4b72ae26434c3e799`, for the one thing written back:
a portrait shrunk small and kept as JPEG inside a character journal. The
wrapper calls only its JPEG path.

Which formats a binary carries is a build decision, one `-DSTBI_ONLY_` flag
each: the viewer opens photographs, and a program that only needs a wallpaper
should not carry a JPEG decoder to do it.

It decodes and nothing else. What a camera wrote beside the picture, the
orientation above all, it steps over, so `src/lib/exif.zig` reads that here.

## lwIP

The lwIP TCP/IP stack, BSD 3-Clause. See `lwip/COPYING`. Pinned at release
`STABLE-2_2_1_RELEASE` (2.2.1), commit
`77dcd25a72509eb83f72b033d219b1d40cd8eb95`. `lwip/COMMIT` records upstream,
tag, commit and date.

Nothing under `lwip/` is edited. Vendored: `src/core`, `src/include` and
`src/netif`, which is what netd compiles and the headers those sources include.
`src/api` and `src/apps` are absent because nothing builds them. Configuration
is `src/user/netd/lwipport/lwipopts.h`; the platform hooks, the struct mirror
and the C-calls-Zig boundary are `src/user/netd/lwip.zig` and
`src/user/netd/lwipport/arch/cc.h`. Updating is a re-fetch of a release, not a
merge.

It is compiled into netd and only netd, in `NO_SYS` mode with the raw callback
API: one thread, one event loop, timers driven from that loop's wait deadline.

2.2.1 rather than the 2.2.0 this tree arrived with because the releases between
them fix `dhcp.c`, `dns.c` and `ip4_frag.c`, which parse what anybody on the
network can send.

## ath_hal (Atheros radio reference)

FreeBSD's Atheros Hardware Access Layer, ISC and BSD-2-Clause. See the
permission headers in each file. Pinned at
`7ca0c1eba2e4c49ac92499ef0f6adf27c8b930d4`; `ath_hal/COMMIT` records where it
came from.

**Reference only. None of it is compiled.** It is here the way `spleen`'s
`.bdf` files are here: as the source of truth for data that is transcribed
into Zig, not as code that is built. The AR2425 is reverse-engineered silicon
with no datasheet, and the reset and channel-set pipeline the design's network
section calls owed, the ar5212 and RF2425 mode initval tables, the EEPROM
power and antenna derivation, the PCU and RF-bank programming, and the AGC and
noise-floor calibration, is exactly the reverse-engineered data that is too
error-prone to reconstruct from prose. The values come from here: `make
athtables` reads the reference's own initialiser file and writes
`src/user/netd/ar5212/tables.zig`, so no number in the tables is typed by
hand, and the sequences that apply them are written in `src/user/netd` as Zig,
so the driver stays enums, packed structs and masks with no C shapes on any
path, and this tree is never linked.

The whole ar5212 family is kept at one revision rather than the AR2425's files
alone, because the 701 is the first of its family this machine drives and not
necessarily the last: a sibling part, an AR2417 or an AR2413, is transcribed
the same way from the same pinned reference when a machine needs it, without a
re-fetch that might land on a different revision.

Chosen over compiling the HAL as C, which is how uACPI and lwIP are vendored,
because those are large correct interpreters of a standard and this is a driver
whose every hot path the house rules keep in idiomatic Zig. What is irreplaceable
about the HAL is its numbers, not its C; so the numbers are what is kept, and the
code that uses them is ours.

## irc-parser-tests

Daniel Oaks' cross-implementation IRC parser test cases, CC0 1.0. See
`irc-parser-tests/LICENSE`. Pinned at
`6b417e666de20ba677b14e0189213b3706009df6`; `irc-parser-tests/COMMIT` records
where they came from.

**Reference only. None of it is compiled.** These are data transcribed into
Zig, like `spleen`'s `.bdf` files, not code that is built. `make irctests`
reads them and writes `apps/echat/irc/vectors.zig`, so no case in the table is
typed by hand and re-pinning means re-running the generator.

Three of the five files are transcribed: splitting a line into its atoms,
rendering atoms back into a line, and splitting a source into nick, user and
host. The other two cover mask matching and hostname validation, which
`apps/echat` does not do.

Chosen over writing cases from the grammar because the grammar is not what
implementations disagree about. The disagreements are in the corners: two
spaces where the standard allows one, an empty parameter, a trailing backslash
in a tag value, a colon inside a message. These cases were collected from four
other projects' suites and reflect what real networks send, so a client that
matches them matches other clients.

## cacert (certificate authorities)

The Mozilla root certificate store, extracted by the curl project, MPL 2.0.
Pinned at the extraction dated 2026-12-03, which the file's own header records.

**Reference only. None of it is compiled.** `make castore` decodes the
hundred and thirteen certificates in it once and writes
`/share/ca.store`, so nothing on the machine decodes base64 at connection
time and the file it reads is a hundred and twenty kilobytes rather than a
hundred and eighty-nine.

Chosen over a curated handful of authorities because which roots a network
signs with is not something this system can predict, and a store missing one
fails in the way that teaches people to turn verification off. Chosen over
trusting on first use because a first use is exactly when somebody is on a
network they do not control.

Updating is a re-fetch from https://curl.se/ca/cacert.pem and a re-run of the
generator; the store is built, not committed.

## publicsuffix (public suffix list)

The Public Suffix List, MPL 2.0. See `publicsuffix/LICENSE`. Pinned at commit
`e371ced15b1b762f8665f8c7e966cf57f8eb9819` (2026-12-05), which the file's own
`VERSION` and `COMMIT` lines record. Fetched from publicsuffix.org, the one
address the list asks to be fetched from.

Read by the build only: `apps/web/gen_suffixes.zig` writes each rule's name
as a host carries it, Unicode labels in punycode, and keeps the hash of each,
so the browser carries about forty kilobytes of table rather than the list.
The browser's cookie jar refuses a Domain that the list names as a public
suffix (RFC 6265 5.3 step 5). Both sections are kept, the ICANN and the
private: the private one is where hosting suffixes such as `github.io` are.

## lexbor

An HTML5 parser and DOM, Apache 2.0. See `lexbor/LICENSE`. Pinned at
`3.1.0`, commit `7f9812fcc76f8ee5808ce452cfbed46521b70fc9` (2026-12-03).
`lexbor/COMMIT` records the commit and the version.

Nothing under `lexbor/` is edited. Vendored: `source/lexbor/core`, `dom`,
`html`, `ns` and `tag`, which is what the HTML and DOM modules reference,
plus `ports/posix` for the memory and clock hooks, and `css`, `selectors` and
`style`, the cascade: they read a page's stylesheets and answer, for each
element, whether it shows and what colours it asks for, which is what the
reader draws from them. `encoding` and `unicode` are absent
because between them they are seventeen megabytes of table, ten of which is
the multi-byte character sets; a page in one of those is a page this cannot
read yet, and that is the honest state rather than a megabyte spent against
it. The platform's file reading is left out too: opening a file is this
system's own business, and upstream's wants a `stat` field this system does
not define.

The mirror and the boundary are `apps/web/lexbor.zig`, and
`apps/web/lexborport/layout_check.c` pins the one struct shape the mirror
reaches into, so a header change and a mirror change each fail the build on
their own. Which files are compiled is walked from the vendored tree rather
than listed, so a file added upstream arrives with the next re-fetch.

It is compiled into `web` and only `web`. Chosen over litehtml, which is C++
and STL against a tree with no C++ in it, and over Modest, whose upstream
says to use this instead. NetSurf's hubbub is a fifth of the size and was the
other real candidate; neither ships layout, which is written here either way.

`include/memory.h` exists for this: the System V name for what `string.h`
declares, which lexbor includes and this system did not have.

## quickjs

Fabrice Bellard's and Charlie Gordon's ECMAScript engine, MIT. See
`quickjs/LICENSE`. Pinned at the `2026-06-04` release; `quickjs/VERSION`
records which.

Vendored: `quickjs.c`, `libregexp.c`, `libunicode.c` (with
`libunicode-table.h`), `dtoa.c` and `cutils.c`, which is what upstream's own
library is built from. Not `quickjs-libc.c`, the helpers it gives a script:
what they give is a POSIX this system does not have, shared objects to open,
processes to wait for, a poll to block on, and a stub for each would be a
promise the machine cannot keep. What a script gets instead is written here:
`src/user/js/js.zig` starts the engine with bounds on its memory, its stack
and how long a script runs before it is stopped, and gives a script `print`
and `console`; the reader's `apps/web/dom.zig` gives a page's script its
document. Nor `qjs.c`, which is upstream's shell and whose job `apps/qjs`
does for itself; nor the standalone compiler, the test runner, or
`unicode_gen.c`, which is how the tables are made rather than read.

The boundary is `src/user/js/quickjs.zig`, a mirror of the part of
`quickjs.h` that is used, with `port/inlines.c` standing in for the header's
inline functions and `port/pin.c` checking at compile time that the value
struct and the function list entries are the shape the mirror says. A
`JSValue` is a struct sixteen bytes wide whose shape depends on how upstream
was built; the mirror declares it as upstream builds it here, and the pin
fails the build where an upstream change moves it.

Two things it asks for that this system does not otherwise have are answered
rather than stubbed in silence: `pthread.h`, whose locks and waits are nothing
at all to a program built single-threaded (`src/user/libc/pthread.zig`), and
`dlfcn.h`, whose `dlopen` opens nothing and says so
(`src/user/libc/dlfcn.zig`). `setjmp.h` and `fenv.h` are declared and nothing
more: the vendored files that include them use nothing in them, and a future
one that did would not link, which is the answer wanted.

Chosen over quickjs-ng, the maintained fork, because pinning a dated release
of the original is the smaller promise; over Duktape because it is ES5 with
extensions and this is meant to run what a page sends today; and over
JavaScriptCore or V8, which are not a program one vendor into a system this
size.

## tzdb (time zones)

The IANA Time Zone Database, public domain. See `tzdb/LICENSE`. Pinned at
release `2026f`, which `tzdb/version` records. Fetched from data.iana.org as
`tzdata2026f.tar.gz` and `tzcode2026f.tar.gz`, both checked against their
signatures by Paul Eggert's key `ED97E90E62AA7E34`.

Vendored: the region files, `etcetera`, `backward`, `zone1970.tab` and
`iso3166.tab` from the data, and `zic.c`, `private.h` and `tzfile.h` from the
code. Read by the build only: `make tzones` compiles the data with `zic`,
reads each zone's TZif footer (RFC 8536 3.3), which is the zone's current
rule as a POSIX TZ string, and writes `src/lib/tz/zones.zig`. No history is
kept: a time before a zone's current rule shows in today's rule.
