//! FAT12/16/32: volumes, directories and files.
//!
//! The only on-disk filesystem vibeee uses (design/00-vibeee.md §7). The
//! decisive property is not performance: it is that any other machine can read
//! the card. On hardware this old, being able to pull the SD out and fix it
//! elsewhere is worth more than anything a private format would buy.
//!
//! All three widths are handled because they differ only in how a FAT entry is
//! fetched. The directory and cluster-chain logic above that is identical, so
//! supporting FAT16 costs a branch rather than a second driver, and the part
//! that differs is confined to `fat/alloc.zig`.
//!
//! Creating a file writes a short 8.3 name. Long names are read but not
//! written: producing them means generating VFAT records and a unique `~1`
//! alias, and a wrong alias makes other systems disagree about what a file is
//! called.

const std = @import("std");
const block = @import("block.zig");
const civil = @import("lib").civil;
const str = @import("lib").str;
const table = @import("fat/alloc.zig");
const layout = @import("fat/layout.zig");

/// The boot sector's own fields, and the geometry they describe. See
/// `fat/layout.zig`.
pub const Bpb = layout.Bpb;
pub const Geometry = layout.Geometry;

/// Whether a volume was put down properly. See `fat/clean.zig`.
pub const clean = @import("fat/clean.zig");
/// Checking a volume against itself, and repairing it. See `fat/check.zig`.
pub const check = @import("fat/check.zig");
/// Making a new filesystem. See `fat/format.zig`.
pub const format = @import("fat/format.zig");
/// Extending one over the rest of its medium. See `fat/grow.zig`.
pub const grow = @import("fat/grow.zig");

pub const Error = error{
    NotFound,
    IsDirectory,
    NotDirectory,
    Exists,
    NotEmpty,
    NameTooLong,
    /// The name is not text this filesystem can write: not UTF-8, or a
    /// character outside the basic plane, which the long-name records here
    /// do not carry.
    BadName,
} || table.Error || layout.Error;

pub const Kind = table.Kind;

/// The largest file a directory record can describe: its size field is 32
/// bits, and this filesystem does not pretend otherwise.
pub const MAX_FILE_BYTES: u64 = 0xFFFF_FFFF;

/// The attribute byte, as the format lays it out.
const Attributes = packed struct(u8) {
    read_only: bool = false,
    hidden: bool = false,
    system: bool = false,
    volume_id: bool = false,
    directory: bool = false,
    archive: bool = false,
    _reserved: u2 = 0,

    /// All four low bits at once, which no real file has: the marker VFAT
    /// chose for a long-name entry precisely because it cannot collide.
    const LONG_NAME = Attributes{ .read_only = true, .hidden = true, .system = true, .volume_id = true };

    fn isLongName(self: Attributes) bool {
        return self.read_only and self.hidden and self.system and self.volume_id;
    }
};

/// What the first byte of a record can hold instead of a name.
///
/// Non-exhaustive because most values are part of a name. These are the only
/// ones that mean something else, and naming them keeps each byte written
/// down once rather than at all six places that test for it.
const NameMark = enum(u8) {
    /// No record here, and none after it: the directory ends.
    free = 0x00,
    /// A record that was deleted. Its bytes remain and its place can be
    /// reused.
    deleted = 0xE5,
    /// A name that genuinely begins with the deleted marker is stored with
    /// this byte instead, which is what every implementation of this
    /// filesystem does.
    escaped_deleted = 0x05,
    _,

    fn of(record: *align(1) const DirEntry) NameMark {
        return @fromBackingInt(@intCast(record.name[0]));
    }

    /// Whether a record starting with this holds no entry, either because
    /// it never did or because what it held was deleted.
    fn vacant(self: NameMark) bool {
        return self == .free or self == .deleted;
    }
};

const DirEntry = extern struct {
    name: [11]u8,
    attr: Attributes,
    nt_reserved: u8,
    create_tenths: u8,
    create_time: FatTime align(1),
    create_date: FatDate align(1),
    access_date: FatDate align(1),
    cluster_high: u16 align(1),
    write_time: FatTime align(1),
    write_date: FatDate align(1),
    cluster_low: u16 align(1),
    size: u32 align(1),

    fn firstCluster(self: *const DirEntry) u32 {
        return @bitCast(Halves{ .low = self.cluster_low, .high = self.cluster_high });
    }

    /// Point the record at `cluster`, both halves of it.
    fn setCluster(self: *align(1) DirEntry, cluster: u32) void {
        const halves: Halves = @bitCast(cluster);
        self.cluster_low = halves.low;
        self.cluster_high = halves.high;
    }
};

/// A cluster number as a directory record stores it.
///
/// The format keeps the two halves six bytes apart, with a timestamp between
/// them, because FAT32 grew the number into space that was free. Joining and
/// splitting them belongs to the record, and a packed struct does both
/// without arithmetic.
const Halves = packed struct(u32) {
    low: u16,
    high: u16,
};

/// FAT packs a timestamp into two 16-bit words: the date as year-since-1980,
/// month and day; the time as hour, minute and *half* seconds. The odd
/// resolution is the format's, not ours.
///
/// The format records no timezone. Every implementation writes whatever its
/// local clock says and every reader takes it at face value, so a stamp is a
/// wall-clock reading whose zone is unknowable. We read and write ours as UTC,
/// which is self-consistent and makes files we create agree with our own clock;
/// a volume written elsewhere will be off by that machine's offset, and no
/// amount of care here can recover it.
const FatStamp = struct { date: FatDate, time: FatTime };

/// The two packed words the format keeps a moment in. Seconds count in twos,
/// which is why the field is halved and the resolution is what it is.
const FatDate = packed struct(u16) {
    day: u5 = 0,
    month: u4 = 0,
    years_since_1980: u7 = 0,
};

const FatTime = packed struct(u16) {
    half_seconds: u5 = 0,
    minute: u6 = 0,
    hour: u5 = 0,
};

fn epochFromFat(date: FatDate, time: FatTime) i64 {
    // An all-zero date is what a formatter writes when it has no clock. There
    // is no such day as 1980-00-00, so it cannot be confused with a real one.
    if (@as(u16, @bitCast(date)) == 0) return 0;

    return civil.toEpoch(.{
        .year = 1980 + @as(u16, date.years_since_1980),
        .month = date.month,
        .day = date.day,
        .hour = time.hour,
        .minute = time.minute,
        .second = @as(u8, time.half_seconds) * 2,
    });
}

/// The inverse, for stamping entries the write path creates.
///
/// Dates before 1980 cannot be represented, so they clamp to the format's
/// epoch rather than wrapping into a plausible-looking wrong year.
fn fatFromEpoch(seconds: i64) FatStamp {
    const c = civil.fromEpoch(seconds);
    if (c.year < 1980 or c.year > 2107) return .{ .date = .{}, .time = .{} };

    return .{
        .date = .{
            .years_since_1980 = @intCast(c.year - 1980),
            .month = @intCast(c.month),
            .day = @intCast(c.day),
        },
        .time = .{
            .hour = @intCast(c.hour),
            .minute = @intCast(c.minute),
            .half_seconds = @intCast(c.second / 2),
        },
    };
}

/// Long names are capped rather than allowed the full 255 UTF-16 characters
/// the format permits: an Entry is passed by value, and 255 characters of
/// UTF-8 would make every directory step copy half a kilobyte.
pub const MAX_NAME = 128;

/// A record's position in its directory, with enough of the walk kept to
/// carry on forward from it: the sector alone cannot say which sector comes
/// next in a cluster chain.
pub const Place = struct {
    cluster: u32 = 0,
    sector_in_cluster: u32 = 0,
    sector: u32 = 0,
    sectors_left: u32 = 0,
    index: u32 = 0,
};

pub const Entry = struct {
    name: [MAX_NAME]u8,
    name_len: usize,
    is_dir: bool,
    size: u32,
    cluster: u32,
    /// The first record of this entry's run and how many records the run
    /// holds: the long-name fragments in front of the short record, and the
    /// short record itself. What freeing the entry has to free. Zero records
    /// for an entry no directory record stands behind.
    run: Place = .{},
    records: u32 = 0,
    /// Seconds since the Unix epoch, or 0 when the entry carries no date.
    /// Normalised here so nothing above this layer has to know FAT packs a
    /// timestamp into two 16-bit words with a 1980 epoch and 2-second
    /// resolution.
    mtime: i64 = 0,

    /// Where this entry's 32-byte record lives on disk: the sector, and which
    /// record within it. Recorded at lookup so that changing a file's size or
    /// timestamp is one sector read and write, rather than a second walk of
    /// the directory to find the record again. Zero for the synthetic entry
    /// that stands for a volume's root.
    dir_sector: u32 = 0,
    dir_index: u32 = 0,

    /// Where the last walk of this entry's chain stopped: `walked_cluster`
    /// is the cluster at index `walked`. A chain is a linked list, so
    /// counting from its front on every call costs a sequential reader or
    /// writer the square of the file's length; a walk that resumes pays for
    /// each cluster once.
    ///
    /// A cluster of zero means nothing is remembered, which is what cutting
    /// the chain short or pointing the entry at another one leaves behind.
    walked: u32 = 0,
    walked_cluster: u32 = 0,

    pub fn nameSlice(self: *const Entry) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Forget where a walk stopped. For anything that shortens this entry's
    /// chain or points the entry at a different one.
    pub fn forgetWalk(self: *Entry) void {
        self.walked = 0;
        self.walked_cluster = 0;
    }
};

pub const Volume = struct {
    dev: *const block.Device,
    kind: Kind,
    bytes_per_sector: u32,
    sectors_per_cluster: u32,
    first_fat_sector: u32,
    sectors_per_fat: u32,
    fat_count: u32,
    /// FAT12/16 only: the fixed-size root directory.
    root_dir_sector: u32,
    root_dir_sectors: u32,
    /// FAT32 only.
    root_cluster: u32,
    first_data_sector: u32,
    cluster_count: u32,

    /// The FAT table itself, and everything that knows how the three widths
    /// differ. See `fat/alloc.zig`.
    fat: table.Table = undefined,

    pub fn clusterSize(self: *const Volume) u32 {
        return self.bytes_per_sector * self.sectors_per_cluster;
    }

    /// What the volume holds when it is empty: the data area, which is what
    /// free space is measured against. The reserved sectors and the tables
    /// are not space anybody can write a file into.
    pub fn totalBytes(self: *const Volume) u64 {
        return @as(u64, self.cluster_count) * self.clusterSize();
    }

    /// Whether a cluster number names a cluster this volume has.
    ///
    /// Every cluster number read off the medium is checked against this
    /// before it is turned into a sector: a directory record's first cluster
    /// is whatever the card says it is, and following one that lies outside
    /// the volume reads or writes sectors belonging to the tables, the root
    /// directory, or another file entirely.
    fn clusterValid(self: *const Volume, cluster: u32) bool {
        return cluster >= 2 and cluster - 2 < self.cluster_count;
    }

    pub fn firstSectorOfCluster(self: *const Volume, cluster: u32) u32 {
        // Wide, then narrowed: `(cluster - 2) * sectors_per_cluster` is done
        // in 32 bits by every implementation of this filesystem, and a number
        // big enough to wrap is precisely the one that must not be followed.
        const offset = @as(u64, cluster - 2) * self.sectors_per_cluster;
        return self.first_data_sector + @as(u32, @truncate(offset));
    }

    /// Follow the allocation chain one link.
    fn nextCluster(self: *Volume, cluster: u32) Error!?u32 {
        return table.next(&self.fat, cluster);
    }
};

/// Recognise and describe the filesystem on `dev`.
pub fn mount(dev: *const block.Device) Error!Volume {
    var volume: Volume = undefined;
    try mountAt(&volume, dev);
    return volume;
}

/// `mount`, describing the filesystem into `volume` where it will be kept.
/// A volume carries the table's buffers, kilobytes of them, and a kernel
/// stack is no place for a copy in passing.
pub fn mountAt(volume: *Volume, dev: *const block.Device) Error!void {
    var sector: [block.SECTOR_SIZE]u8 = undefined;
    dev.read(0, &sector) catch return error.Io;

    if (std.mem.readInt(u16, sector[layout.SIGNATURE_AT..][0..2], .little) != layout.BOOT_SIGNATURE) {
        return error.NotFat;
    }

    const bpb: *align(1) const Bpb = @ptrCast(&sector);
    const geometry = try layout.Geometry.read(bpb, dev.sectors);
    describe(volume, dev, geometry);
}

/// A volume over a device, given its geometry. What `mount` returns once the
/// boot sector has been believed, and what a freshly written filesystem is
/// opened as without reading one back.
pub fn fromGeometry(dev: *const block.Device, geometry: Geometry) Volume {
    var volume: Volume = undefined;
    describe(&volume, dev, geometry);
    return volume;
}

fn describe(volume: *Volume, dev: *const block.Device, geometry: Geometry) void {
    volume.* = .{
        .dev = dev,
        .kind = geometry.kind,
        .bytes_per_sector = geometry.bytes_per_sector,
        .sectors_per_cluster = geometry.sectors_per_cluster,
        .first_fat_sector = geometry.first_fat_sector,
        .sectors_per_fat = geometry.sectors_per_fat,
        .fat_count = geometry.fat_count,
        .root_dir_sector = geometry.root_dir_sector,
        .root_dir_sectors = geometry.root_dir_sectors,
        .root_cluster = geometry.root_cluster,
        .first_data_sector = geometry.first_data_sector,
        .cluster_count = geometry.cluster_count,
        .fat = .{
            .dev = dev,
            .kind = geometry.kind,
            .bytes_per_sector = geometry.bytes_per_sector,
            .first_fat_sector = geometry.first_fat_sector,
            .sectors_per_fat = geometry.sectors_per_fat,
            .fat_count = geometry.fat_count,
            .cluster_count = geometry.cluster_count,
            .fs_info = geometry.fs_info,
        },
    };
}

/// A VFAT long-name entry. Occupies the same 32 bytes as a directory entry,
/// distinguished by its attribute byte.
const LfnEntry = extern struct {
    order: Order,
    name_1: [10]u8,
    attr: Attributes,
    type: u8,
    /// Checksum of the 8.3 name this belongs to. Without checking it, orphaned
    /// long-name entries left by another operating system would be attached to
    /// whatever short entry happened to follow.
    checksum: u8,
    name_2: [12]u8,
    cluster_low: u16 align(1),
    name_3: [4]u8,
};

/// Where a fragment sits in the run, as the format packs it into one byte.
///
/// A packed struct rather than a byte and two constants to mask it with: the
/// bit positions are then the declaration, and asking whether a fragment is
/// the one that starts a name reads as asking rather than as arithmetic.
const Order = packed struct(u8) {
    /// Which fragment this is, counting from one towards the short entry that
    /// follows. Zero is not a fragment.
    index: u5 = 0,
    _reserved: u1 = 0,
    /// The fragment furthest from the short entry. It is met first, because
    /// the run is written backwards, and it says how many there are.
    last: bool = false,
    _unused: u1 = 0,
};

/// Each long-name entry carries 13 UTF-16 code units.
const LFN_CHARS = 13;
const LFN_MAX_ENTRIES = 20;

/// The checksum the 8.3 name must produce for a long name to belong to it.
fn shortNameChecksum(name: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (name) |c| {
        sum = (sum >> 1) +% (sum << 7) +% c;
    }
    return sum;
}

/// Pull the 13 UTF-16 code units out of one long-name entry, in order.
fn lfnChars(e: *align(1) const LfnEntry, out: *[LFN_CHARS]u16) void {
    var n: usize = 0;
    for (0..5) |i| {
        out[n] = std.mem.readInt(u16, e.name_1[i * 2 ..][0..2], .little);
        n += 1;
    }
    for (0..6) |i| {
        out[n] = std.mem.readInt(u16, e.name_2[i * 2 ..][0..2], .little);
        n += 1;
    }
    for (0..2) |i| {
        out[n] = std.mem.readInt(u16, e.name_3[i * 2 ..][0..2], .little);
        n += 1;
    }
}

/// Accumulates long-name fragments while scanning a directory.
///
/// Entries appear in reverse order and immediately before their 8.3 entry, so
/// fragments are written into their final position by sequence number rather
/// than appended.
const LfnBuilder = struct {
    units: [LFN_MAX_ENTRIES * LFN_CHARS]u16 = undefined,
    /// Which fragments have actually arrived.
    ///
    /// Fragments are written into place by sequence number rather than
    /// appended, so a run that skips one leaves a hole, and `units` is never
    /// cleared between names. Without this the hole reads as whatever the last
    /// name in this directory left there, or as whatever was on the stack, and
    /// that becomes a filename handed to whoever listed the directory. The
    /// checksum cannot be what catches it: a medium that skips a fragment on
    /// purpose carries its own checksum to match.
    seen: Fragments = .empty,
    count: usize = 0,
    checksum: u8 = 0,
    valid: bool = false,

    const Fragments = std.bit_set.Integer(LFN_MAX_ENTRIES);

    fn reset(self: *LfnBuilder) void {
        self.count = 0;
        self.valid = false;
        self.seen = .empty;
    }

    fn add(self: *LfnBuilder, e: *align(1) const LfnEntry) void {
        const seq: usize = e.order.index;
        if (seq == 0 or seq > LFN_MAX_ENTRIES) {
            self.reset();
            return;
        }

        if (e.order.last) {
            // First entry encountered is the *last* fragment, and it tells us
            // how many there are in total. It also begins a name, so whatever
            // a broken run before it left behind is forgotten here rather than
            // counted towards this one.
            self.reset();
            self.count = seq * LFN_CHARS;
            self.checksum = e.checksum;
            self.valid = true;
        } else if (!self.valid or e.checksum != self.checksum) {
            // A fragment from a different name, or one with no terminator seen:
            // the sequence is broken, so discard it rather than assemble a name
            // out of unrelated pieces.
            self.reset();
            return;
        }

        var chars: [LFN_CHARS]u16 = undefined;
        lfnChars(e, &chars);
        const base = (seq - 1) * LFN_CHARS;
        if (base + LFN_CHARS > self.units.len) {
            self.reset();
            return;
        }
        @memcpy(self.units[base..][0..LFN_CHARS], &chars);
        self.seen.set(seq - 1);
    }

    /// Write the assembled name as UTF-8. Returns null if it does not belong to
    /// this short entry, or does not fit.
    fn finish(self: *LfnBuilder, short: *const [11]u8, out: *[MAX_NAME]u8) ?usize {
        if (!self.valid or self.count == 0) return null;
        if (self.checksum != shortNameChecksum(short)) return null;

        // Every fragment the run said it had must have arrived. One that is
        // missing is a hole holding bytes this name never wrote.
        var wanted: Fragments = .empty;
        wanted.setRangeValue(.{ .start = 0, .end = self.count / LFN_CHARS }, true);
        if (!self.seen.supersetOf(wanted)) return null;

        var n: usize = 0;
        for (self.units[0..self.count]) |unit| {
            // 0x0000 terminates, 0xFFFF is padding.
            if (unit == 0 or unit == 0xFFFF) break;

            // Surrogate pairs are not reassembled: they encode characters
            // outside the Basic Multilingual Plane, which no filename this
            // system creates will contain, and mis-decoding one would produce
            // an invalid UTF-8 name rather than a wrong one.
            if (unit >= 0xD800 and unit <= 0xDFFF) return null;

            var buf: [3]u8 = undefined;
            const len = std.unicode.utf8Encode(unit, &buf) catch return null;
            if (n + len > out.len) return null;
            @memcpy(out[n..][0..len], buf[0..len]);
            n += len;
        }
        return if (n > 0) n else null;
    }
};

/// Decode the 8.3 name in a directory entry into "NAME.EXT".
fn decodeName(raw: *const [11]u8, out: *[MAX_NAME]u8) usize {
    var n: usize = 0;
    for (raw[0..8]) |c| {
        if (c == ' ') break;
        out[n] = c;
        n += 1;
    }
    var ext_len: usize = 0;
    for (raw[8..11]) |c| {
        if (c == ' ') break;
        ext_len += 1;
    }
    if (ext_len > 0) {
        out[n] = '.';
        n += 1;
        for (raw[8 .. 8 + ext_len]) |c| {
            out[n] = c;
            n += 1;
        }
    }

    // 8.3 stores names upper-cased because the format has nowhere to record
    // case. That is a fact about the medium and not about the file, so it is
    // undone here, where the rest of the medium's encoding is undone, and
    // nothing above the driver has to know FAT was ever involved.
    //
    // It is also what makes lowercase the cheap spelling: a name that reads
    // back as it was written needs no long-name records, so `readme.txt`
    // occupies one directory entry while `README.TXT`, which differs from how
    // a short name reads, gets the records that preserve it.
    str.lowerName(out[0..n]);
    return n;
}

/// Case-insensitive comparison against an 8.3 name.
fn nameMatches(entry: []const u8, wanted: []const u8) bool {
    if (entry.len != wanted.len) return false;
    for (entry, wanted) |a, b| {
        if (std.ascii.toUpper(a) != std.ascii.toUpper(b)) return false;
    }
    return true;
}

pub const Iterator = struct {
    vol: *Volume,
    /// Zero while walking a FAT12/16 fixed root directory.
    cluster: u32,
    sector_in_cluster: u32,
    /// Absolute sector, used for the fixed root directory.
    sector: u32,
    sectors_left: u32,
    index_in_sector: u32,
    buffer: [block.SECTOR_SIZE]u8 = undefined,
    loaded: bool = false,
    done: bool = false,
    lfn: LfnBuilder = .{},
    /// Where the long-name run being gathered began.
    run_start: Place = .{},
    /// How many clusters of this chain have been walked.
    ///
    /// A directory is walked until a record says there are no more, and a
    /// corrupt card can make that never happen: a chain that points back at
    /// a cluster it already came through is perfectly legal to follow and
    /// never ends. `freeChain` has the same problem and bounds it the same
    /// way; a listing that stops early is a corrupt volume reported, where
    /// one that never stops is a machine that has hung with the volume's lock
    /// held.
    chain_steps: u32 = 0,

    /// An iterator standing at `place`, for walking forward from a record
    /// whose position was kept.
    pub fn at(vol: *Volume, place: Place) Iterator {
        return .{
            .vol = vol,
            .cluster = place.cluster,
            .sector_in_cluster = place.sector_in_cluster,
            .sector = place.sector,
            .sectors_left = place.sectors_left,
            .index_in_sector = place.index,
        };
    }

    /// The place of the record the cursor has just passed.
    fn here(self: *const Iterator) Place {
        return .{
            .cluster = self.cluster,
            .sector_in_cluster = self.sector_in_cluster,
            .sector = self.sector,
            .sectors_left = self.sectors_left,
            .index = self.index_in_sector - 1,
        };
    }

    pub fn next(self: *Iterator) Error!?Entry {
        while (!self.done) {
            if (!self.loaded) {
                self.vol.dev.read(self.sector, &self.buffer) catch return error.Io;
                self.loaded = true;
                self.index_in_sector = 0;
            }

            const per_sector = block.SECTOR_SIZE / @sizeOf(DirEntry);
            while (self.index_in_sector < per_sector) {
                const off = self.index_in_sector * @sizeOf(DirEntry);
                const raw: *align(1) const DirEntry = @ptrCast(&self.buffer[off]);
                self.index_in_sector += 1;

                if (NameMark.of(raw) == .free) {
                    self.done = true;
                    return null;
                }
                // Any long name accumulated so far belonged to what was
                // deleted here.
                if (NameMark.of(raw) == .deleted) {
                    self.lfn.reset();
                    continue;
                }

                // Long-name fragments precede the entry they describe. The
                // one that begins a run is where the entry's records start.
                if (raw.attr.isLongName()) {
                    if (!self.lfn.valid) self.run_start = self.here();
                    self.lfn.add(@ptrCast(raw));
                    continue;
                }

                if (raw.attr.volume_id) {
                    self.lfn.reset();
                    continue;
                }

                var entry = Entry{
                    .name = undefined,
                    .name_len = 0,
                    .dir_sector = self.sector,
                    // Already advanced past this record, so the index is one
                    // behind the cursor.
                    .dir_index = self.index_in_sector - 1,
                    .is_dir = raw.attr.directory,
                    .size = raw.size,
                    .cluster = raw.firstCluster(),
                    .mtime = epochFromFat(raw.write_date, raw.write_time),
                };

                // Prefer the long name; fall back to 8.3 when there is none, or
                // when the fragments do not check out against this entry. The
                // records that are the entry's own are the fragments that
                // spelled its name and the short record; fragments that did
                // not check out belong to nobody and are left alone.
                if (self.lfn.finish(&raw.name, &entry.name)) |len| {
                    entry.name_len = len;
                    entry.run = self.run_start;
                    entry.records = @intCast(self.lfn.count / LFN_CHARS + 1);
                } else {
                    entry.name_len = decodeName(&raw.name, &entry.name);
                    entry.run = self.here();
                    entry.records = 1;
                }
                self.lfn.reset();

                return entry;
            }

            try self.advanceSector();
        }
        return null;
    }

    fn advanceSector(self: *Iterator) Error!void {
        self.loaded = false;

        if (self.cluster == 0) {
            // Fixed-size root directory: a plain run of sectors.
            self.sectors_left -= 1;
            if (self.sectors_left == 0) {
                self.done = true;
                return;
            }
            self.sector += 1;
            return;
        }

        self.sector_in_cluster += 1;
        if (self.sector_in_cluster < self.vol.sectors_per_cluster) {
            self.sector += 1;
            return;
        }

        const next_cluster = try self.vol.nextCluster(self.cluster) orelse {
            self.done = true;
            return;
        };
        // No chain is longer than the volume has clusters. Walking more than
        // that means the chain comes back on itself, which is a card whose
        // directories cannot be trusted rather than a directory to keep
        // reading.
        self.chain_steps += 1;
        if (self.chain_steps > self.vol.cluster_count) {
            self.done = true;
            return;
        }
        self.cluster = next_cluster;
        self.sector_in_cluster = 0;
        self.sector = self.vol.firstSectorOfCluster(next_cluster);
    }
};

/// Iterate a subdirectory, given its first cluster.
pub fn directoryIterator(vol: *Volume, cluster: u32) Iterator {
    return .{
        .vol = vol,
        .cluster = cluster,
        .sector_in_cluster = 0,
        .sector = vol.firstSectorOfCluster(cluster),
        .sectors_left = 0,
        .index_in_sector = 0,
    };
}

/// An iterator over whatever directory `entry` names.
///
/// A subdirectory's ".." entry records cluster 0 when it refers to the root,
/// because the root has no cluster number on FAT12/16, so that case is mapped
/// back to the root iterator rather than followed literally.
///
/// A record whose first cluster is not a cluster this volume has is answered
/// with a directory that holds nothing: it is a card that disagrees with
/// itself, and following the number anyway would read and write sectors that
/// belong to the tables or to another file.
pub fn iterate(vol: *Volume, entry: Entry) Iterator {
    if (entry.cluster < 2) return rootIterator(vol);
    if (!vol.clusterValid(entry.cluster)) return emptyIterator(vol);
    return directoryIterator(vol, entry.cluster);
}

/// A directory walk that ends at once.
///
/// What a corrupt directory is answered with. Everything that reads a
/// directory already handles one that is empty, and "this holds nothing" is a
/// truer answer than any sector a lying cluster number points at.
pub fn emptyIterator(vol: *Volume) Iterator {
    return .{
        .vol = vol,
        .cluster = 0,
        .sector_in_cluster = 0,
        .sector = 0,
        .sectors_left = 0,
        .index_in_sector = 0,
        .done = true,
    };
}

/// The entry that stands for a volume's root, which has no record of its
/// own: a directory, and nothing else a record would say.
pub fn rootEntry(vol: *const Volume) Entry {
    return .{
        .name = undefined,
        .name_len = 0,
        .is_dir = true,
        .size = 0,
        .cluster = if (vol.kind == .fat32) vol.root_cluster else 0,
    };
}

pub fn rootIterator(vol: *Volume) Iterator {
    if (vol.kind == .fat32) {
        return .{
            .vol = vol,
            .cluster = vol.root_cluster,
            .sector_in_cluster = 0,
            .sector = vol.firstSectorOfCluster(vol.root_cluster),
            .sectors_left = 0,
            .index_in_sector = 0,
        };
    }
    return .{
        .vol = vol,
        .cluster = 0,
        .sector_in_cluster = 0,
        .sector = vol.root_dir_sector,
        .sectors_left = vol.root_dir_sectors,
        .index_in_sector = 0,
    };
}

/// Look up a single name in one directory.
///
/// Takes the iterator by value: the caller keeps its own position, which is
/// what lets a path walk descend without losing where it was.
pub fn lookupIn(dir: Iterator, name: []const u8) Error!Entry {
    var it = dir;
    while (try it.next()) |entry| {
        if (nameMatches(entry.nameSlice(), name)) return entry;
    }
    return error.NotFound;
}

/// Look up a path from the root. Kept as the short name most callers use.
pub const lookup = lookupPath;

/// Walk a slash-separated path from the root.
///
/// Empty components are skipped, so a doubled or trailing slash is harmless
/// rather than an error, the alternative is rejecting paths that every other
/// system accepts. "." and ".." are honoured because FAT stores them as real
/// directory entries.
pub fn lookupPath(vol: *Volume, path: []const u8) Error!Entry {
    var it = rootIterator(vol);
    var found: ?Entry = null;

    var rest = path;
    while (rest.len > 0) {
        while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        if (rest.len == 0) break;

        var end: usize = 0;
        while (end < rest.len and rest[end] != '/') end += 1;
        const component = rest[0..end];
        rest = rest[end..];

        // A component after a plain file is a path through something that is
        // not a directory, which is an error rather than a miss.
        if (found) |f| {
            if (!f.is_dir) return error.NotDirectory;
        }

        const entry = try lookupIn(it, component);
        found = entry;
        if (entry.is_dir) it = iterate(vol, entry);
    }

    return found orelse error.NotFound;
}

/// Read from `offset` in a file. Returns the number of bytes read.
///
/// Walks the cluster chain from the start each time. That is O(n) in the
/// offset, which is acceptable while reads are sequential and files are small;
/// a handle that remembered its last cluster would make it O(1) for the
/// sequential case, and is the obvious change when it matters.
pub fn readAt(vol: *Volume, entry: *Entry, offset: u64, buf: []u8) Error!usize {
    if (entry.is_dir) return error.IsDirectory;
    if (offset >= entry.size) return 0;

    const cluster_size = vol.clusterSize();
    var cluster = try walkTo(vol, entry, offset, .refuse);

    var within: u32 = @intCast(offset % cluster_size);
    var remaining: usize = @intCast(@min(entry.size - offset, buf.len));
    var written: usize = 0;

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;
    var run: SectorRun = .{};

    while (remaining > 0) {
        const first = vol.firstSectorOfCluster(cluster);

        var s: u32 = @intCast(within / block.SECTOR_SIZE);
        var in_sector: u32 = @intCast(within % block.SECTOR_SIZE);

        while (s < vol.sectors_per_cluster and remaining > 0) {
            // Whole sectors go into the pending run, which reaches across
            // clusters wherever the chain put them next to each other. A
            // sector at a time is one request each, and the buffer they
            // would pass through is a copy of every byte for nothing.
            const whole = wholeSectors(vol, s, in_sector, remaining);
            if (whole > 0) {
                if (!run.extend(first + s, written, whole)) {
                    vol.dev.read(run.sector, buf[run.at..][0..run.span()]) catch return error.Io;
                    _ = run.extend(first + s, written, whole);
                }
                written += whole * block.SECTOR_SIZE;
                remaining -= whole * block.SECTOR_SIZE;
                s += whole;
                continue;
            }

            // A part of a sector goes on its own, and what is already
            // gathered goes first: the bytes in the run come before these.
            if (run.sectors != 0) {
                vol.dev.read(run.sector, buf[run.at..][0..run.span()]) catch return error.Io;
                run = .{};
            }
            vol.dev.read(first + s, &sector_buf) catch return error.Io;
            const take = @min(remaining, block.SECTOR_SIZE - in_sector);
            @memcpy(buf[written..][0..take], sector_buf[in_sector..][0..take]);
            written += take;
            remaining -= take;
            in_sector = 0;
            s += 1;
        }

        if (remaining == 0) break;
        within = 0;
        cluster = try vol.nextCluster(cluster) orelse return error.CorruptChain;
    }

    if (run.sectors != 0) {
        vol.dev.read(run.sector, buf[run.at..][0..run.span()]) catch return error.Io;
    }
    return written;
}

/// Read a whole file into `buf`. Returns the number of bytes read.
pub fn readFile(vol: *Volume, entry: Entry, buf: []u8) Error!usize {
    if (entry.is_dir) return error.IsDirectory;
    if (entry.size > buf.len) return error.NoSpace;
    if (entry.size == 0) return 0;

    var remaining = entry.size;
    var written: usize = 0;
    var cluster = entry.cluster;
    // A record's first cluster is the card's word, not ours: one that names a
    // cluster this volume does not have would read and write sectors that
    // belong to the tables or to another file.
    if (!vol.clusterValid(cluster)) return error.CorruptChain;

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;

    while (remaining > 0) {
        const first = vol.firstSectorOfCluster(cluster);

        var s: u32 = 0;
        while (s < vol.sectors_per_cluster and remaining > 0) : (s += 1) {
            vol.dev.read(first + s, &sector_buf) catch return error.Io;
            const take = @min(remaining, block.SECTOR_SIZE);
            @memcpy(buf[written..][0..take], sector_buf[0..take]);
            written += take;
            remaining -= take;
        }

        if (remaining == 0) break;
        cluster = try vol.nextCluster(cluster) orelse return error.CorruptChain;
    }

    return written;
}

// ---------------------------------------------------------------------------
// Writing
//
// Sizes and timestamps reach the disk through `commit`, which the caller
// invokes once when it is done rather than after every write: a directory
// sector rewritten per call would cost more than the data itself.
// ---------------------------------------------------------------------------

/// Write `data` at `offset`, growing the file if needed.
///
/// Returns the new size, which the caller must store back into the directory
/// entry with `commit`. Split that way because a handle writing sequentially
/// should update its entry once when it closes, not once per write: a
/// directory sector rewritten on every call would dominate the cost of writing
/// a file and wear the SSD for nothing.
pub fn writeAt(vol: *Volume, entry: *Entry, offset: u64, data: []const u8) Error!usize {
    errdefer table.flush(&vol.fat) catch {};
    const done = try writeAtUnflushed(vol, entry, offset, data);
    try table.flush(&vol.fat);
    return done;
}

fn writeAtUnflushed(vol: *Volume, entry: *Entry, offset: u64, data: []const u8) Error!usize {
    if (entry.is_dir) return error.IsDirectory;
    if (data.len == 0) return 0;

    // A FAT directory record carries its size in 32 bits, so a write past
    // that is not a file this filesystem can describe. Refused here rather
    // than truncated on the way into the record, which would quietly write a
    // file whose own size says it is nearly empty.
    if (offset + data.len > MAX_FILE_BYTES) return error.NoSpace;

    const cluster_size = vol.clusterSize();

    // A write past the end leaves a gap, and the gap is zeroed before the
    // write rather than left holding whatever the clusters held before.
    if (offset > entry.size) try zeroRange(vol, entry, entry.size, offset);

    var cluster = try clusterAt(vol, entry, offset);
    var within: u32 = @intCast(offset % cluster_size);
    var remaining = data.len;
    var done: usize = 0;

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;
    var run: SectorRun = .{};

    while (remaining > 0) {
        const first = vol.firstSectorOfCluster(cluster);

        var s: u32 = @intCast(within / block.SECTOR_SIZE);
        var in_sector: u32 = @intCast(within % block.SECTOR_SIZE);

        while (s < vol.sectors_per_cluster and remaining > 0) {
            // As with reading: one request for the run. It also decides how
            // often a write-through device is told to flush, which on a drive
            // that caches is the larger half of what a request costs.
            const whole = wholeSectors(vol, s, in_sector, remaining);
            if (whole > 0) {
                if (!run.extend(first + s, done, whole)) {
                    vol.dev.write(run.sector, data[run.at..][0..run.span()]) catch return error.Io;
                    _ = run.extend(first + s, done, whole);
                }
                done += whole * block.SECTOR_SIZE;
                remaining -= whole * block.SECTOR_SIZE;
                s += whole;
                continue;
            }

            // What is gathered goes first, so the medium sees this file's
            // bytes in the order the caller wrote them.
            if (run.sectors != 0) {
                vol.dev.write(run.sector, data[run.at..][0..run.span()]) catch return error.Io;
                run = .{};
            }

            // A partial sector must be read before it is written, or the bytes
            // either side of the update are replaced with whatever the buffer
            // happened to hold.
            vol.dev.read(first + s, &sector_buf) catch return error.Io;
            const take = @min(remaining, block.SECTOR_SIZE - in_sector);
            @memcpy(sector_buf[in_sector..][0..take], data[done..][0..take]);
            vol.dev.write(first + s, &sector_buf) catch return error.Io;

            done += take;
            remaining -= take;
            in_sector = 0;
            s += 1;
        }

        if (remaining == 0) break;
        within = 0;
        cluster = try vol.nextCluster(cluster) orelse try table.append(&vol.fat, cluster);
    }

    if (run.sectors != 0) {
        vol.dev.write(run.sector, data[run.at..][0..run.span()]) catch return error.Io;
    }

    const end = offset + done;
    if (end > entry.size) entry.size = @intCast(end);
    return done;
}

/// Write an entry's size, first cluster and modification time back to disk.
pub fn commit(vol: *Volume, entry: Entry, mtime: i64) Error!void {
    if (entry.dir_sector == 0) return error.NotFound;

    var sector: [block.SECTOR_SIZE]u8 = undefined;
    vol.dev.read(entry.dir_sector, &sector) catch return error.Io;

    const off = entry.dir_index * @sizeOf(DirEntry);
    const raw: *align(1) DirEntry = @ptrCast(&sector[off]);

    raw.size = entry.size;
    raw.setCluster(entry.cluster);

    const stamp = fatFromEpoch(mtime);
    raw.write_date = stamp.date;
    raw.write_time = stamp.time;
    raw.access_date = stamp.date;

    vol.dev.write(entry.dir_sector, &sector) catch return error.Io;
}

/// Make a file exactly `size` bytes, record and all.
///
/// Shrinking gives the clusters past the new end back, rather than leaving a
/// chain longer than the size it belongs to: that is legal for a reader, which
/// stops at the size, but it is what a checker reports as a mismatch and it is
/// space nothing will ever reclaim. The record is written before the
/// clusters go, so a failure between the two leaves a chain longer than its
/// file, which a checker reclaims, and never a file naming clusters that
/// have been given away.
///
/// Growing fills the new bytes with zeros, allocating as far as they reach,
/// before the record says they exist: a file made longer must not show what
/// was on the medium before.
pub fn resize(vol: *Volume, entry: *Entry, size: u32, mtime: i64) Error!void {
    errdefer table.flush(&vol.fat) catch {};
    try resizeUnflushed(vol, entry, size, mtime);
    try table.flush(&vol.fat);
}

fn resizeUnflushed(vol: *Volume, entry: *Entry, size: u32, mtime: i64) Error!void {
    if (entry.is_dir) return error.IsDirectory;

    if (size > entry.size) {
        try zeroRange(vol, entry, entry.size, size);
        entry.size = size;
        return commit(vol, entry.*, mtime);
    }

    const first = entry.cluster;
    entry.size = size;
    if (size == 0) {
        entry.cluster = 0;
        entry.forgetWalk();
    }
    try commit(vol, entry.*, mtime);

    if (size == 0) {
        if (first >= 2) try table.freeChain(&vol.fat, first);
    } else {
        try dropTail(vol, entry, size);
    }
}

/// The cluster holding byte `offset`, the chain grown to reach it: where a
/// write past the end and a range to zero both start. A file with no
/// clusters yet gets its first one here, which is also what makes an empty
/// file cost nothing until something is written to it.
fn clusterAt(vol: *Volume, entry: *Entry, offset: u64) Error!u32 {
    if (entry.cluster < 2) entry.cluster = try table.alloc(&vol.fat);
    return walkTo(vol, entry, offset, .grow);
}

/// What a walk does with a chain that ends before the offset asked for: a
/// write reaches past the end and takes another cluster, a read has found a
/// chain shorter than the size its record claims.
const ShortChain = enum { grow, refuse };

/// The cluster holding byte `offset`, resuming this entry's last walk.
///
/// Where the walk stopped is kept on the entry, so the next call carries on
/// rather than counting from the front again. Only forwards: an offset
/// behind the mark starts over, which is what random access costs and what
/// keeps the mark from ever naming a cluster past the one asked for.
fn walkTo(vol: *Volume, entry: *Entry, offset: u64, short: ShortChain) Error!u32 {
    // A chain walked from a cluster number that is not this volume's reads
    // and writes whatever sector it happens to name.
    if (!vol.clusterValid(entry.cluster)) return error.CorruptChain;

    const want: u32 = @intCast(offset / vol.clusterSize());
    var index: u32 = 0;
    var cluster = entry.cluster;
    if (entry.walked_cluster != 0 and entry.walked <= want) {
        if (!vol.clusterValid(entry.walked_cluster)) return error.CorruptChain;
        index = entry.walked;
        cluster = entry.walked_cluster;
    }

    while (index < want) : (index += 1) {
        cluster = try vol.nextCluster(cluster) orelse switch (short) {
            .grow => try table.append(&vol.fat, cluster),
            .refuse => return error.CorruptChain,
        };
    }

    entry.walked = want;
    entry.walked_cluster = cluster;
    return cluster;
}

/// How many whole sectors starting at `s` a transfer may carry in one go:
/// what is left of the cluster, bounded by what the caller still has, and
/// none at all where the run would not start on a sector boundary.
fn wholeSectors(vol: *Volume, s: u32, in_sector: u32, remaining: usize) u32 {
    if (in_sector != 0 or remaining < block.SECTOR_SIZE) return 0;
    const wanted = remaining / block.SECTOR_SIZE;
    return @intCast(@min(wanted, vol.sectors_per_cluster - s));
}

/// Sectors that lie next to each other on the medium and next to each other
/// in the caller's buffer.
///
/// A chain is usually laid down in order, so the sectors of one request are
/// usually one run whatever the cluster size, and a volume of one-sector
/// clusters is otherwise a request per sector. What a medium charges per
/// request it charges once for the run.
const SectorRun = struct {
    /// Where it starts on the medium, and where in the caller's buffer the
    /// bytes belong.
    sector: u32 = 0,
    at: usize = 0,
    sectors: u32 = 0,

    /// Take `count` sectors at `sector` if they carry on from what is here,
    /// and say whether they did.
    fn extend(self: *SectorRun, sector: u32, at: usize, count: u32) bool {
        if (self.sectors == 0) {
            self.* = .{ .sector = sector, .at = at, .sectors = count };
            return true;
        }
        if (self.sector + self.sectors != sector) return false;
        if (self.at + self.span() != at) return false;
        self.sectors += count;
        return true;
    }

    fn span(self: SectorRun) usize {
        return @as(usize, self.sectors) * block.SECTOR_SIZE;
    }
};

/// Fill the bytes from `from` to `to` with zeros, growing the chain to
/// reach them. What a file made longer, or written past its end, gets in
/// the gap: nothing of what the medium held before.
fn zeroRange(vol: *Volume, entry: *Entry, from: u64, to: u64) Error!void {
    if (to <= from) return;

    const cluster_size = vol.clusterSize();
    var cluster = try clusterAt(vol, entry, from);

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;
    var at = from;
    while (at < to) {
        const within: u32 = @intCast(at % cluster_size);
        const sector = vol.firstSectorOfCluster(cluster) + within / block.SECTOR_SIZE;
        const in_sector = within % block.SECTOR_SIZE;
        const take: u32 = @intCast(@min(block.SECTOR_SIZE - in_sector, to - at));

        // A sector only partly zeroed keeps its other bytes, which are the
        // file's own; a whole one needs no reading first.
        if (take == block.SECTOR_SIZE) {
            @memset(&sector_buf, 0);
        } else {
            vol.dev.read(sector, &sector_buf) catch return error.Io;
            @memset(sector_buf[in_sector..][0..take], 0);
        }
        vol.dev.write(sector, &sector_buf) catch return error.Io;

        at += take;
        if (at < to and at % cluster_size == 0) {
            cluster = try vol.nextCluster(cluster) orelse try table.append(&vol.fat, cluster);
        }
    }
}

/// Free whatever lies past the cluster holding byte `size - 1`, and end the
/// chain there.
fn dropTail(vol: *Volume, entry: *Entry, size: u32) Error!void {
    // The clusters this is about to give away are exactly the ones a mark
    // past the new end would name.
    entry.forgetWalk();
    if (!vol.clusterValid(entry.cluster)) return;

    const per_cluster = vol.clusterSize();
    // `size + per_cluster - 1` wraps for a file within one cluster of 4 GiB,
    // which would leave `keep` naming fewer clusters than the file has and
    // free the ones that hold its end.
    const keep = size / per_cluster + @intFromBool(size % per_cluster != 0);

    var cluster = entry.cluster;
    var held: u32 = 1;
    while (held < keep) : (held += 1) {
        cluster = try table.next(&vol.fat, cluster) orelse return;
    }

    const tail = try table.next(&vol.fat, cluster) orelse return;
    try table.set(&vol.fat, cluster, table.sentinels(vol.fat.kind).terminator);
    try table.freeChain(&vol.fat, tail);
}

// ---------------------------------------------------------------------------
// Creating entries
// ---------------------------------------------------------------------------

/// Where a new directory record will go.
const Slot = struct { sector: u32, index: u32 };

/// Pack a name into the 8.3 form, upper-cased.
///
/// Fails on anything that will not fit, which is what tells the caller a long
/// name is needed. Never truncates: a name silently shortened is a different
/// file, and the volume would disagree with every other system about what it
/// is called.
fn encodeShortName(name: []const u8, out: *[11]u8) Error!void {
    @memset(out, ' ');

    var stem_len: usize = 0;
    var ext_len: usize = 0;
    var in_ext = false;

    for (name) |c| {
        if (c == '.') {
            // Only the last dot separates the extension, and a leading dot is
            // not a name we can represent at all.
            if (in_ext or stem_len == 0) return error.NameTooLong;
            in_ext = true;
            continue;
        }
        if (!isShortNameChar(c)) return error.NameTooLong;

        const upper = if (c >= 'a' and c <= 'z') c - 32 else c;
        if (in_ext) {
            if (ext_len >= 3) return error.NameTooLong;
            out[8 + ext_len] = upper;
            ext_len += 1;
        } else {
            if (stem_len >= 8) return error.NameTooLong;
            out[stem_len] = upper;
            stem_len += 1;
        }
    }

    if (stem_len == 0) return error.NameTooLong;
    if (@as(NameMark, @fromBackingInt(@intCast(out[0]))) == .deleted) {
        out[0] = @backingInt(NameMark.escaped_deleted);
    }
}

fn isShortNameChar(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9' => true,
        '$', '%', '\'', '-', '_', '@', '~', '`', '!', '(', ')', '{', '}', '^', '#', '&' => true,
        else => false,
    };
}

const RECORDS_PER_SECTOR = block.SECTOR_SIZE / @sizeOf(DirEntry);

/// A run of consecutive free records, and where to carry on writing.
///
/// A long name needs its records adjacent and in order, so the search is for a
/// run rather than for a slot. The walker is kept because the run may cross a
/// sector, and continuing the walk is the only way to know which sector comes
/// next in a cluster chain.
const Run = struct {
    walk: Iterator,
    index: u32,
};

/// Find `needed` consecutive free records in `dir`, extending it if it is full.
///
/// Free means never used (0x00) or deleted (0xE5). A FAT12/16 root directory
/// is a fixed run of sectors and cannot grow, which is the one case where a
/// volume with free space still cannot take another file.
fn findFreeRun(vol: *Volume, dir: Iterator, needed: usize) Error!Run {
    var walk = dir;
    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;

    var start: ?Run = null;
    var found: usize = 0;

    while (!walk.done) {
        vol.dev.read(walk.sector, &sector_buf) catch return error.Io;

        var i: u32 = 0;
        while (i < RECORDS_PER_SECTOR) : (i += 1) {
            const first: NameMark = @fromBackingInt(@intCast(sector_buf[i * @sizeOf(DirEntry)]));
            if (first.vacant()) {
                if (start == null) start = .{ .walk = walk, .index = i };
                found += 1;
                if (found == needed) return start.?;
            } else {
                start = null;
                found = 0;
            }
        }

        const last_cluster = walk.cluster;
        walk.advanceSector() catch return error.Io;

        if (walk.done and last_cluster != 0) {
            // A cluster-chained directory can grow. The fresh cluster is
            // zeroed first: uninitialised records would be read as entries.
            const fresh = try table.append(&vol.fat, last_cluster);
            try zeroCluster(vol, fresh);

            var extended = walk;
            extended.done = false;
            extended.cluster = fresh;
            extended.sector = vol.firstSectorOfCluster(fresh);
            extended.sector_in_cluster = 0;
            extended.sectors_left = vol.sectors_per_cluster;
            extended.loaded = false;

            // A fresh cluster is entirely free, so a run that started earlier
            // continues into it and one that did not starts here.
            if (start == null) start = .{ .walk = extended, .index = 0 };
            walk = extended;
        }
    }
    return error.NoSpace;
}

/// Write consecutive records starting at `run`.
///
/// One sector at a time, so a run crossing a boundary costs two writes rather
/// than one per record.
fn writeRun(vol: *Volume, run: Run, records: []const [32]u8) Error!Slot {
    var walk = run.walk;
    var index = run.index;
    var written: usize = 0;
    var last = Slot{ .sector = walk.sector, .index = index };

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;

    while (written < records.len) {
        vol.dev.read(walk.sector, &sector_buf) catch return error.Io;

        while (index < RECORDS_PER_SECTOR and written < records.len) : (index += 1) {
            @memcpy(sector_buf[index * @sizeOf(DirEntry) ..][0..@sizeOf(DirEntry)], &records[written]);
            last = .{ .sector = walk.sector, .index = index };
            written += 1;
        }

        vol.dev.write(walk.sector, &sector_buf) catch return error.Io;

        if (written < records.len) {
            walk.advanceSector() catch return error.Io;
            if (walk.done) return error.NoSpace;
            index = 0;
        }
    }

    // Where the short record landed, which is what the caller needs to find
    // the file again.
    return last;
}

fn zeroCluster(vol: *Volume, cluster: u32) Error!void {
    var blank: [block.SECTOR_SIZE]u8 = @splat(0);
    const first = vol.firstSectorOfCluster(cluster);

    var s: u32 = 0;
    while (s < vol.sectors_per_cluster) : (s += 1) {
        vol.dev.write(first + s, &blank) catch return error.Io;
    }
}

/// Whether a name can be stored as it is written.
///
/// Case is the usual reason it cannot: 8.3 has nowhere to record it, so a name
/// with any lowercase in it needs long-name records to survive a round trip
/// even when it is short enough to fit.
fn fitsShortName(name: []const u8) bool {
    var probe: [11]u8 = undefined;
    encodeShortName(name, &probe) catch return false;

    var back: [MAX_NAME]u8 = undefined;
    const n = decodeName(&probe, &back);
    return std.mem.eql(u8, back[0..n], name);
}

/// The short records of a directory, raw: every record that names a file or
/// a directory, as the eleven bytes it holds. Long-name fragments, free
/// records and the volume label are passed over.
///
/// A lookup by name never sees a short name that a long name stands in front
/// of, so anything that has to know which short names are taken reads them
/// from here.
const ShortRecords = struct {
    walk: Iterator,
    buffer: [block.SECTOR_SIZE]u8 = undefined,
    loaded: bool = false,
    index: u32 = 0,

    fn over(dir: Iterator) ShortRecords {
        return .{ .walk = dir };
    }

    fn next(self: *ShortRecords) Error!?*const [11]u8 {
        while (!self.walk.done) {
            if (!self.loaded) {
                self.walk.vol.dev.read(self.walk.sector, &self.buffer) catch return error.Io;
                self.loaded = true;
                self.index = 0;
            }
            while (self.index < RECORDS_PER_SECTOR) {
                const raw: *align(1) const DirEntry = @ptrCast(&self.buffer[self.index * @sizeOf(DirEntry)]);
                self.index += 1;
                if (NameMark.of(raw) == .free) {
                    self.walk.done = true;
                    return null;
                }
                if (NameMark.of(raw) == .deleted or raw.attr.isLongName() or raw.attr.volume_id) continue;
                return self.buffer[(self.index - 1) * @sizeOf(DirEntry) ..][0..11];
            }
            self.loaded = false;
            try self.walk.advanceSector();
        }
        return null;
    }
};

/// Whether `dir` already holds a record with exactly this short name.
fn shortNameTaken(dir: Iterator, short: *const [11]u8) Error!bool {
    var records = ShortRecords.over(dir);
    while (try records.next()) |held| {
        if (std.mem.eql(u8, held, short)) return true;
    }
    return false;
}

/// The number an alias record carries for `stem`, or null when `base` is not
/// an alias of it: the stem's leading characters, then `~` and a number from
/// one to ninety-nine, padded to eight with spaces. The stem is cut to make
/// room for the number, so the tilde sits wherever that leaves it.
fn aliasNumber(base: *const [8]u8, stem: []const u8) ?u32 {
    const tilde = std.mem.findScalar(u8, base, '~') orelse return null;
    var n: u32 = 0;
    var digits: usize = 0;
    for (base[tilde + 1 ..]) |c| {
        if (c == ' ') break;
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
        digits += 1;
    }
    if (digits == 0 or n == 0 or n > ALIAS_MAX) return null;
    for (base[tilde + 1 + digits ..]) |c| if (c != ' ') return null;
    // The prefix is the stem cut to the room the number leaves, so a tilde
    // anywhere else is a different name that happens to hold one.
    const keep = @min(stem.len, 8 - (1 + digits));
    if (tilde != keep) return null;
    return if (std.mem.eql(u8, base[0..keep], stem[0..keep])) n else null;
}

/// `~1` through `~99`, which is as far as anything sensible goes. A directory
/// holding a hundred names that all shorten alike is one where refusing is
/// better than searching.
const ALIAS_MAX = 99;

/// Which alias numbers of `stem` and `ext` a directory already uses, read
/// from the short records in one walk.
fn aliasesTaken(dir: Iterator, stem: []const u8, ext: *const [3]u8) Error!std.bit_set.Integer(ALIAS_MAX + 1) {
    var taken: std.bit_set.Integer(ALIAS_MAX + 1) = .empty;
    var records = ShortRecords.over(dir);
    while (try records.next()) |held| {
        if (!std.mem.eql(u8, held[8..11], ext)) continue;
        if (aliasNumber(held[0..8], stem)) |n| taken.set(n);
    }
    return taken;
}

/// Invent a unique 8.3 alias for a long name: `LONGNA~1.TXT`.
///
/// Every long name needs one, because that is what a system reading only 8.3
/// will see, and two files in a directory cannot share it. Which are taken is
/// read from the short records themselves: a lookup by name would answer with
/// the long name standing in front of each and never see the alias.
fn shortAlias(dir: Iterator, name: []const u8, out: *[11]u8) Error!void {
    @memset(out, ' ');

    // The stem takes what it can of the leading characters; the extension is
    // whatever follows the last dot.
    var stem: usize = 0;
    var dot: ?usize = null;
    for (name, 0..) |c, i| {
        if (c == '.') dot = i;
    }

    for (name[0 .. dot orelse name.len]) |c| {
        if (stem == 6) break;
        if (!isShortNameChar(c)) continue;
        out[stem] = if (c >= 'a' and c <= 'z') c - 32 else c;
        stem += 1;
    }
    if (stem == 0) {
        out[0] = 'F';
        stem = 1;
    }

    if (dot) |at| {
        var ext: usize = 0;
        for (name[at + 1 ..]) |c| {
            if (ext == 3) break;
            if (!isShortNameChar(c)) continue;
            out[8 + ext] = if (c >= 'a' and c <= 'z') c - 32 else c;
            ext += 1;
        }
    }

    const taken = try aliasesTaken(dir, out[0..stem], out[8..11]);
    var n: u32 = 1;
    while (n <= ALIAS_MAX) : (n += 1) {
        if (taken.isSet(n)) continue;
        var suffix: [3]u8 = undefined;
        var len: usize = 0;
        suffix[len] = '~';
        len += 1;
        if (n >= 10) {
            suffix[len] = '0' + @as(u8, @intCast(n / 10));
            len += 1;
        }
        suffix[len] = '0' + @as(u8, @intCast(n % 10));
        len += 1;

        const at = @min(stem, 8 - len);
        @memcpy(out[at..][0..len], suffix[0..len]);
        return;
    }
    return error.NoSpace;
}

/// A name as the long-name records carry it: UTF-16 units, one per
/// character. Refused when the bytes are not UTF-8, or when a character lies
/// outside the basic plane, since the records here carry no surrogate pairs
/// and a reader would refuse the name they spelled.
fn nameUnits(name: []const u8, out: *[MAX_NAME]u16) Error![]const u16 {
    const n = std.unicode.utf8ToUtf16Le(out, name) catch return error.BadName;
    for (out[0..n]) |unit| {
        if (unit >= 0xD800 and unit <= 0xDFFF) return error.BadName;
    }
    return out[0..n];
}

/// How many long-name records a name of this many units needs.
fn longNameRecords(spelled: []const u16) usize {
    return @divCeil(spelled.len, LFN_CHARS);
}

/// Build one long-name record: 13 units of the name.
///
/// Unused positions after the terminator are 0xFFFF, which is what every
/// implementation writes and what some of them check for.
fn buildLongRecord(spelled: []const u16, index: usize, last: bool, checksum: u8) LfnEntry {
    var chars: [LFN_CHARS]u16 = @splat(0xFFFF);
    const start = index * LFN_CHARS;

    for (0..LFN_CHARS) |i| {
        const at = start + i;
        if (at < spelled.len) {
            chars[i] = spelled[at];
        } else if (at == spelled.len) {
            chars[i] = 0;
        }
    }

    var e = LfnEntry{
        .order = .{ .index = @intCast(index + 1), .last = last },
        .name_1 = undefined,
        .attr = Attributes.LONG_NAME,
        .type = 0,
        .checksum = checksum,
        .name_2 = undefined,
        .cluster_low = 0,
        .name_3 = undefined,
    };

    for (0..5) |i| std.mem.writeInt(u16, e.name_1[i * 2 ..][0..2], chars[i], .little);
    for (0..6) |i| std.mem.writeInt(u16, e.name_2[i * 2 ..][0..2], chars[5 + i], .little);
    for (0..2) |i| std.mem.writeInt(u16, e.name_3[i * 2 ..][0..2], chars[11 + i], .little);

    return e;
}

/// Create an empty file called `name` in `dir`.
///
/// The entry starts with no clusters at all: an empty file should cost a
/// directory record and nothing else, and `writeAt` allocates the first
/// cluster when there is finally something to put in it.
pub fn createFile(vol: *Volume, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    errdefer table.flush(&vol.fat) catch {};
    const made = try createFileUnflushed(vol, dir, name, mtime);
    try table.flush(&vol.fat);
    return made;
}

fn createFileUnflushed(vol: *Volume, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    return create(vol, dir, name, mtime, false);
}

/// Create an empty directory called `name` in `dir`.
///
/// Unlike a file it costs a cluster immediately, because a directory that
/// exists must already hold its own `.` and `..`: a system reading one with no
/// cluster would see a directory it cannot enter.
pub fn createDirectory(vol: *Volume, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    errdefer table.flush(&vol.fat) catch {};
    const made = try createDirectoryUnflushed(vol, dir, name, mtime);
    try table.flush(&vol.fat);
    return made;
}

fn createDirectoryUnflushed(vol: *Volume, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    return create(vol, dir, name, mtime, true);
}

/// Content a new record should point at, for a rename moving something that
/// already exists rather than making something that does not.
const Adopted = struct {
    cluster: u32,
    size: u32,
};

fn create(vol: *Volume, dir: Iterator, name: []const u8, mtime: i64, is_dir: bool) Error!Entry {
    return build(vol, dir, name, mtime, is_dir, null);
}

fn build(
    vol: *Volume,
    dir: Iterator,
    name: []const u8,
    mtime: i64,
    is_dir: bool,
    adopt: ?Adopted,
) Error!Entry {
    if (name.len == 0 or name.len > MAX_NAME) return error.NameTooLong;
    if (lookupIn(dir, name)) |_| return error.Exists else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }

    // A name that survives the 8.3 round trip is stored as itself. Anything
    // else, and that includes anything with lowercase in it, needs long-name
    // records and an alias for systems that read only the short form. Either
    // way the short name has to be one the directory does not hold: a lookup
    // by name compares long names and would not see a clash of short ones.
    var short: [11]u8 = undefined;
    var units_buf: [MAX_NAME]u16 = undefined;
    const long = !fitsShortName(name);
    var spelled: []const u16 = &.{};
    if (long) {
        spelled = try nameUnits(name, &units_buf);
        try shortAlias(dir, name, &short);
    } else {
        try encodeShortName(name, &short);
        if (try shortNameTaken(dir, &short)) return error.Exists;
    }

    const long_records = if (long) longNameRecords(spelled) else 0;
    if (long_records > LFN_MAX_ENTRIES) return error.NameTooLong;

    // A directory's cluster is allocated before its record, so a failure part
    // way leaves a lost cluster rather than a directory nothing can enter.
    // Adopted content is already there and is not this record's to free.
    var cluster: u32 = 0;
    var size: u32 = 0;
    if (adopt) |existing| {
        cluster = existing.cluster;
        size = existing.size;
    } else if (is_dir) {
        cluster = try table.alloc(&vol.fat);
        try zeroCluster(vol, cluster);
        try writeDotEntries(vol, cluster, parentCluster(vol, dir), mtime);
    }
    errdefer if (is_dir and adopt == null) table.freeChain(&vol.fat, cluster) catch {};

    var records: [LFN_MAX_ENTRIES + 1][32]u8 = undefined;
    const checksum = shortNameChecksum(&short);

    // The records run last fragment first, so reading forward reaches the
    // pieces in reverse and the short entry comes last.
    for (0..long_records) |i| {
        const index = long_records - 1 - i;
        const record = buildLongRecord(spelled, index, index == long_records - 1, checksum);
        @memcpy(&records[i], std.mem.asBytes(&record));
    }

    const stamp = fatFromEpoch(mtime);
    const entry_record = DirEntry{
        .name = short,
        .attr = .{ .directory = is_dir },
        .nt_reserved = 0,
        .create_tenths = 0,
        .create_time = stamp.time,
        .create_date = stamp.date,
        .access_date = stamp.date,
        .cluster_high = @as(Halves, @bitCast(cluster)).high,
        .write_time = stamp.time,
        .write_date = stamp.date,
        .cluster_low = @as(Halves, @bitCast(cluster)).low,
        .size = size,
    };
    @memcpy(&records[long_records], std.mem.asBytes(&entry_record));

    const total = long_records + 1;
    const run = try findFreeRun(vol, dir, total);
    const slot = try writeRun(vol, run, records[0..total]);

    var entry = Entry{
        .name = undefined,
        .name_len = 0,
        .is_dir = is_dir,
        .size = size,
        .cluster = cluster,
        .mtime = mtime,
        .dir_sector = slot.sector,
        .dir_index = slot.index,
        .run = .{
            .cluster = run.walk.cluster,
            .sector_in_cluster = run.walk.sector_in_cluster,
            .sector = run.walk.sector,
            .sectors_left = run.walk.sectors_left,
            .index = run.index,
        },
        .records = @intCast(total),
    };

    if (long) {
        entry.name_len = @min(name.len, MAX_NAME);
        @memcpy(entry.name[0..entry.name_len], name[0..entry.name_len]);
    } else {
        entry.name_len = decodeName(&short, &entry.name);
    }
    return entry;
}

/// What a new directory's `..` should point at.
///
/// Zero when the parent is the root, whichever way this volume stores its
/// root: that is the convention, and a `..` naming the root's own cluster is
/// something other systems read as a loop.
fn parentCluster(vol: *Volume, dir: Iterator) u32 {
    if (dir.cluster == 0) return 0;
    if (vol.kind == .fat32 and dir.cluster == vol.root_cluster) return 0;
    return dir.cluster;
}

/// Write the `.` and `..` a directory must begin with.
fn writeDotEntries(vol: *Volume, cluster: u32, parent: u32, mtime: i64) Error!void {
    var sector_buf: [block.SECTOR_SIZE]u8 = @splat(0);
    const stamp = fatFromEpoch(mtime);

    const pair = [_]struct { name: *const [11]u8, cluster: u32 }{
        .{ .name = ".          ", .cluster = cluster },
        .{ .name = "..         ", .cluster = parent },
    };

    for (pair, 0..) |it, i| {
        const record = DirEntry{
            .name = it.name.*,
            .attr = .{ .directory = true },
            .nt_reserved = 0,
            .create_tenths = 0,
            .create_time = stamp.time,
            .create_date = stamp.date,
            .access_date = stamp.date,
            .cluster_high = @as(Halves, @bitCast(it.cluster)).high,
            .write_time = stamp.time,
            .write_date = stamp.date,
            .cluster_low = @as(Halves, @bitCast(it.cluster)).low,
            .size = 0,
        };
        @memcpy(sector_buf[i * @sizeOf(DirEntry) ..][0..@sizeOf(DirEntry)], std.mem.asBytes(&record));
    }

    vol.dev.write(vol.firstSectorOfCluster(cluster), &sector_buf) catch return error.Io;
}

/// Remove a file: mark its record deleted, then free its clusters. In that
/// order, so a failure between the two leaves clusters nobody names, which
/// a checker reclaims, and never a record naming clusters given away.
pub fn unlink(vol: *Volume, entry: Entry) Error!void {
    errdefer table.flush(&vol.fat) catch {};
    try unlinkUnflushed(vol, entry);
    try table.flush(&vol.fat);
}

fn unlinkUnflushed(vol: *Volume, entry: Entry) Error!void {
    if (entry.is_dir) return error.IsDirectory;
    if (entry.dir_sector == 0) return error.NotFound;

    try forget(vol, entry);
    if (entry.cluster >= 2) try table.freeChain(&vol.fat, entry.cluster);
}

/// Remove an empty directory: one whose only records are `.` and `..`,
/// which is what an empty directory holds (Microsoft FAT specification,
/// fatgen103, section 6). Refused with `NotEmpty` otherwise; then removed as
/// a file is, record first and clusters after. Linux's msdos_rmdir does the
/// same, fat_dir_empty and then fat_remove_entries (fs/fat/dir.c, namei_msdos.c).
pub fn removeDir(vol: *Volume, entry: Entry) Error!void {
    if (!entry.is_dir) return error.NotDirectory;
    if (entry.dir_sector == 0) return error.NotFound;
    if (!try emptyDir(vol, entry)) return error.NotEmpty;
    errdefer table.flush(&vol.fat) catch {};
    try forget(vol, entry);
    if (entry.cluster >= 2) try table.freeChain(&vol.fat, entry.cluster);
    try table.flush(&vol.fat);
}

/// Whether a directory names nothing but itself and its parent.
fn emptyDir(vol: *Volume, entry: Entry) Error!bool {
    var it = iterate(vol, entry);
    while (try it.next()) |inside| {
        const name = inside.nameSlice();
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        return false;
    }
    return true;
}

/// Mark a record free without touching what it points at.
///
/// Separate from `unlink` because a rename wants exactly this half: the
/// clusters the old name held are the ones the new name now holds, and freeing
/// them would empty the file it just moved.
pub fn forget(vol: *Volume, entry: Entry) Error!void {
    // Every record of the entry's run is marked deleted: the long-name fragments in front of the short
    // record are its own, and left standing they would be records nothing
    // reads and nothing reuses, filling the directory with a name's worth of
    // dead space each time it went.
    var walk = Iterator.at(vol, entry.run);
    var left = entry.records;
    while (left > 0) {
        vol.dev.read(walk.sector, &walk.buffer) catch return error.Io;
        while (left > 0 and walk.index_in_sector < RECORDS_PER_SECTOR) : (walk.index_in_sector += 1) {
            walk.buffer[walk.index_in_sector * @sizeOf(DirEntry)] = @backingInt(NameMark.deleted);
            left -= 1;
        }
        vol.dev.write(walk.sector, &walk.buffer) catch return error.Io;
        if (left > 0) {
            try walk.advanceSector();
            walk.index_in_sector = 0;
            if (walk.done) return error.NotFound;
        }
    }
}

/// Move `source` to `name` in `dir`, replacing whatever is already called that.
///
/// The content never moves. What moves is which record names it, which is why
/// this is a directory operation and costs nothing proportional to the size of
/// the file.
pub fn rename(vol: *Volume, source: Entry, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    errdefer table.flush(&vol.fat) catch {};
    const made = try renameUnflushed(vol, source, dir, name, mtime);
    try table.flush(&vol.fat);
    return made;
}

fn renameUnflushed(vol: *Volume, source: Entry, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    if (source.dir_sector == 0) return error.NotFound;
    if (name.len == 0 or name.len > MAX_NAME) return error.NameTooLong;

    const moved = try relink(vol, source, dir, name, mtime);

    // Renaming something onto itself has already done everything there is to
    // do, and going on would delete the record just written.
    if (moved.dir_sector == source.dir_sector and moved.dir_index == source.dir_index) {
        return moved;
    }

    try forget(vol, source);

    // A directory holds a pointer back to where it was.
    if (source.is_dir) try setParent(vol, moved.cluster, parentCluster(vol, dir));
    return moved;
}

/// Put `name` on `source`'s content, however that has to be done.
fn relink(vol: *Volume, source: Entry, dir: Iterator, name: []const u8, mtime: i64) Error!Entry {
    const adopted = Adopted{ .cluster = source.cluster, .size = source.size };

    const target = lookupIn(dir, name) catch |err| switch (err) {
        error.NotFound => return build(vol, dir, name, mtime, source.is_dir, adopted),
        else => return err,
    };

    // Replacing. A directory is not replaceable in either direction: whatever
    // is inside one would become unreachable, and there is nothing sensible to
    // put in its place.
    if (target.is_dir or source.is_dir) return error.Exists;

    // The record that is already there is repointed rather than deleted and
    // rebuilt. One sector write moves the name onto the new content, so a power
    // cut leaves the name meaning either the old thing or the new one and never
    // nothing, which is the whole reason write-then-rename is worth doing on a
    // filesystem with no atomic anything.
    const stale = target.cluster;
    var moved = target;
    moved.cluster = source.cluster;
    moved.size = source.size;
    moved.forgetWalk();
    try commit(vol, moved, mtime);

    // Only now is the old content unreachable, and only now safe to lose.
    if (stale >= 2 and stale != source.cluster) try table.freeChain(&vol.fat, stale);
    return moved;
}

/// Point a directory's `..` at where it now lives.
fn setParent(vol: *Volume, cluster: u32, parent: u32) Error!void {
    if (cluster < 2) return;

    var sector_buf: [block.SECTOR_SIZE]u8 = undefined;
    const first = vol.firstSectorOfCluster(cluster);
    vol.dev.read(first, &sector_buf) catch return error.Io;

    // `..` is the second record of a directory's first cluster, always.
    const raw: *align(1) DirEntry = @ptrCast(&sector_buf[@sizeOf(DirEntry)]);
    raw.setCluster(parent);

    vol.dev.write(first, &sector_buf) catch return error.Io;
}

/// Store whatever the table holds that the medium does not. Every call that
/// changes the table ends with this; unmounting and syncing ask for it as
/// well, before the device is told to flush its own cache.
pub fn flush(vol: *Volume) Error!void {
    try table.flush(&vol.fat);
}

/// Free clusters on the volume, for `df`.
pub fn freeClusters(vol: *Volume) Error!u32 {
    return table.freeCount(&vol.fat);
}

// ---------------------------------------------------------------------------
// Tests
//
// The long-name assembler, which is the most exposed parser this system has:
// it runs over bytes from whatever medium somebody puts in the machine, and
// those bytes were not necessarily written by anything that meant well. The
// runs worth testing are the ones no formatter would produce.
// ---------------------------------------------------------------------------

const testing = std.testing;

test {
    // The table's own tests, which this module is the only way to reach.
    _ = table;
}

/// One long-name fragment, built the way a medium carries it.
fn fragment(order: Order, checksum: u8, text: []const u16) LfnEntry {
    var e = LfnEntry{
        .order = order,
        .name_1 = @splat(0),
        .attr = Attributes.LONG_NAME,
        .type = 0,
        .checksum = checksum,
        .name_2 = @splat(0),
        .cluster_low = 0,
        .name_3 = @splat(0),
    };

    var chars: [LFN_CHARS]u16 = @splat(0xFFFF);
    for (text, 0..) |unit, i| chars[i] = unit;

    for (0..5) |i| std.mem.writeInt(u16, e.name_1[i * 2 ..][0..2], chars[i], .little);
    for (0..6) |i| std.mem.writeInt(u16, e.name_2[i * 2 ..][0..2], chars[5 + i], .little);
    for (0..2) |i| std.mem.writeInt(u16, e.name_3[i * 2 ..][0..2], chars[11 + i], .little);
    return e;
}

/// The thirteen units of one fragment, as a name would spell them.
fn units(comptime text: []const u8) [text.len]u16 {
    var out: [text.len]u16 = undefined;
    for (text, 0..) |c, i| out[i] = c;
    return out;
}

const SHORT: [11]u8 = "HELLO   TXT".*;

test "a volume's root stands as a directory entry that walks as the root does" {
    var vol = Volume{
        .dev = undefined,
        .kind = .fat32,
        .bytes_per_sector = 512,
        .sectors_per_cluster = 1,
        .first_fat_sector = 1,
        .sectors_per_fat = 1,
        .fat_count = 1,
        .root_dir_sector = 0,
        .root_dir_sectors = 0,
        .root_cluster = 2,
        .first_data_sector = 3,
        .cluster_count = 8,
    };
    const root = rootEntry(&vol);
    try std.testing.expect(root.is_dir);
    try std.testing.expectEqual(@as(usize, 0), root.nameSlice().len);
    try std.testing.expectEqual(rootIterator(&vol).sector, iterate(&vol, root).sector);

    // The older layouts keep the root in a fixed run of sectors, which no
    // cluster number names.
    vol.kind = .fat16;
    vol.root_dir_sector = 3;
    vol.root_dir_sectors = 32;
    vol.first_data_sector = 35;
    const fixed = rootEntry(&vol);
    try std.testing.expectEqual(@as(u32, 0), fixed.cluster);
    try std.testing.expectEqual(rootIterator(&vol).sector, iterate(&vol, fixed).sector);
    try std.testing.expectEqual(rootIterator(&vol).sectors_left, iterate(&vol, fixed).sectors_left);
}

test "a run in the order a medium writes it becomes the name it spells" {
    const sum = shortNameChecksum(&SHORT);
    var builder = LfnBuilder{};

    // Backwards, which is how they are written: the fragment furthest from
    // the short entry comes first and says how many there are.
    const two = units("world.txt");
    const one = units("a-long-hello-");
    builder.add(&fragment(.{ .index = 2, .last = true }, sum, &two));
    builder.add(&fragment(.{ .index = 1 }, sum, &one));

    var name: [MAX_NAME]u8 = undefined;
    const n = builder.finish(&SHORT, &name) orelse return error.NameNotAssembled;
    try testing.expectEqualStrings("a-long-hello-world.txt", name[0..n]);
}

test "a run that skips a fragment assembles nothing" {
    // The one that matters. Fragments are written into place by number, and
    // the buffer is not cleared between names, so a hole holds whatever the
    // last name left there. A medium can skip one on purpose, and it carries
    // its own checksum, so the checksum cannot be what catches it.
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;

    // First assemble a name, so there is something in the buffer to leak.
    var builder = LfnBuilder{};
    const b = units("bbbbbbbbbbbbb");
    builder.add(&fragment(.{ .index = 3, .last = true }, sum, &units("ccc")));
    builder.add(&fragment(.{ .index = 2 }, sum, &b));
    builder.add(&fragment(.{ .index = 1 }, sum, &units("aaaaaaaaaaaaa")));
    _ = builder.finish(&SHORT, &name);

    // Then a run of three that only sends two of them.
    builder.reset();
    builder.add(&fragment(.{ .index = 3, .last = true }, sum, &units("zzz")));
    builder.add(&fragment(.{ .index = 1 }, sum, &units("xxxxxxxxxxxxx")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));

    // Including when the missing one is the first.
    builder.reset();
    builder.add(&fragment(.{ .index = 2, .last = true }, sum, &units("zzz")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));
}

test "fragments out of order still assemble, because their place is their number" {
    const sum = shortNameChecksum(&SHORT);
    var builder = LfnBuilder{};

    const two = units("world.txt");
    const one = units("a-long-hello-");
    builder.add(&fragment(.{ .index = 2, .last = true }, sum, &two));
    // A second run of the same name, sent in the wrong order: the number says
    // where a fragment goes, so nothing depends on when it arrives.
    builder.add(&fragment(.{ .index = 1 }, sum, &one));

    var name: [MAX_NAME]u8 = undefined;
    const n = builder.finish(&SHORT, &name) orelse return error.NameNotAssembled;
    try testing.expectEqualStrings("a-long-hello-world.txt", name[0..n]);
}

test "a fragment numbered outside the run is refused" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    // Zero is not a fragment.
    builder.add(&fragment(.{ .index = 1, .last = true }, sum, &units("hello")));
    builder.add(&fragment(.{ .index = 0 }, sum, &units("x")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));

    // Nor is one past the longest name the format allows.
    builder.reset();
    builder.add(&fragment(.{ .index = 21, .last = true }, sum, &units("hello")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));

    // The longest run whose name still fits. Nine fragments is a hundred and
    // seventeen characters, which is what a name may be here: the format
    // allows twenty fragments and this system's names stop before that.
    const fits = 9;
    builder.reset();
    builder.add(&fragment(.{ .index = fits, .last = true }, sum, &units("zzzzzzzzzzzzz")));
    for (1..fits) |i| {
        builder.add(&fragment(.{ .index = @intCast(i) }, sum, &units("aaaaaaaaaaaaa")));
    }
    const n = builder.finish(&SHORT, &name) orelse return error.NameNotAssembled;
    try testing.expectEqual(@as(usize, fits * LFN_CHARS), n);
}

test "a run belonging to another name is refused" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    // Fragments left behind by another system, attached to whatever short
    // entry happened to follow.
    builder.add(&fragment(.{ .index = 1, .last = true }, sum +% 1, &units("hello")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));

    // And a run whose fragments disagree among themselves.
    builder.reset();
    builder.add(&fragment(.{ .index = 2, .last = true }, sum, &units("world")));
    builder.add(&fragment(.{ .index = 1 }, sum +% 7, &units("aaaaaaaaaaaaa")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));
}

test "a fragment with nothing to begin it is refused" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    // A directory that starts mid-run, because the entries before it were
    // deleted or because it was written that way.
    builder.add(&fragment(.{ .index = 1 }, sum, &units("hello")));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));
}

test "a second beginning starts a new name rather than joining the last" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    // Three fragments announced, one sent, then a run of one announced. The
    // second beginning must not inherit what the first left in place.
    builder.add(&fragment(.{ .index = 3, .last = true }, sum, &units("zzz")));
    builder.add(&fragment(.{ .index = 2 }, sum, &units("yyyyyyyyyyyyy")));
    builder.add(&fragment(.{ .index = 1, .last = true }, sum, &units("only")));

    const n = builder.finish(&SHORT, &name) orelse return error.NameNotAssembled;
    try testing.expectEqualStrings("only", name[0..n]);
}

test "a name that does not fit is left to its short entry" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    // Every unit three bytes of UTF-8: twenty fragments of that is far past
    // what a name may be, and the answer is no name rather than a cut one.
    var wide: [LFN_CHARS]u16 = @splat(0x4E00);
    builder.add(&fragment(.{ .index = LFN_MAX_ENTRIES, .last = true }, sum, &wide));
    for (1..LFN_MAX_ENTRIES) |i| {
        builder.add(&fragment(.{ .index = @intCast(i) }, sum, &wide));
    }
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));
}

test "half a character outside the basic plane is refused rather than mangled" {
    const sum = shortNameChecksum(&SHORT);
    var name: [MAX_NAME]u8 = undefined;
    var builder = LfnBuilder{};

    builder.add(&fragment(.{ .index = 1, .last = true }, sum, &[_]u16{ 'a', 0xD83D, 'b' }));
    try testing.expectEqual(@as(?usize, null), builder.finish(&SHORT, &name));
}

test "the order byte is the byte the format writes" {
    // The bit positions are the format's, so a wrong one reads a name at the
    // wrong place in its run.
    try testing.expectEqual(@as(u8, 1), @as(u8, @bitCast(Order{ .index = 1 })));
    try testing.expectEqual(@as(u8, 0x40), @as(u8, @bitCast(Order{ .last = true })));
    try testing.expectEqual(@as(u8, 0x43), @as(u8, @bitCast(Order{ .index = 3, .last = true })));
    try testing.expectEqual(@as(u8, 0x14), @as(u8, @bitCast(Order{ .index = 20 })));
    try testing.expectEqual(@as(usize, 32), @sizeOf(LfnEntry));
}

test "the checksum is the one the format specifies" {
    // Against answers worked out from the published rotate rather than from
    // this implementation: a rewrite that quietly agreed with itself and with
    // nothing else would make every long name on a shared medium disappear.
    try testing.expectEqual(@as(u8, 0xF1), shortNameChecksum("HELLO   TXT"));
    try testing.expectEqual(@as(u8, 0xD4), shortNameChecksum("LONGFI~1TXT"));
    try testing.expectEqual(@as(u8, 0xF3), shortNameChecksum("README  MD "));
}

test "a long name is carried as the characters it spells, not the bytes" {
    // Two bytes in UTF-8, one unit on the medium, and read back as written.
    var units_buf: [MAX_NAME]u16 = undefined;
    const spelled = try nameUnits("caf\u{e9}.txt", &units_buf);
    try std.testing.expectEqual(@as(usize, 8), spelled.len);
    try std.testing.expectEqual(@as(u16, 0xE9), spelled[3]);

    const short: [11]u8 = "CAFE~1  TXT".*;
    const sum = shortNameChecksum(&short);
    var builder = LfnBuilder{};
    const record = buildLongRecord(spelled, 0, true, sum);
    builder.add(&record);
    var name: [MAX_NAME]u8 = undefined;
    const n = builder.finish(&short, &name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("caf\u{e9}.txt", name[0..n]);
}

test "a name that is not text, or reaches outside the basic plane, is refused" {
    var units_buf: [MAX_NAME]u16 = undefined;
    try std.testing.expectError(error.BadName, nameUnits("\xff\xfe", &units_buf));
    try std.testing.expectError(error.BadName, nameUnits("note \u{1F600}", &units_buf));
}

test "a name of exactly the longest length reads back whole" {
    const longest = &str.repeat("n", MAX_NAME);
    var units_buf: [MAX_NAME]u16 = undefined;
    const spelled = try nameUnits(longest, &units_buf);
    const short: [11]u8 = "NNNNNN~1   ".*;
    const sum = shortNameChecksum(&short);
    const count = longNameRecords(spelled);
    var builder = LfnBuilder{};
    // Fragments arrive last first, as a medium writes them.
    var i: usize = count;
    while (i > 0) {
        i -= 1;
        const record = buildLongRecord(spelled, i, i == count - 1, sum);
        builder.add(&record);
    }
    var name: [MAX_NAME]u8 = undefined;
    const n = builder.finish(&short, &name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(longest, name[0..n]);
}

test "an alias record is known by the stem it cuts and the number after the tilde" {
    try std.testing.expectEqual(@as(?u32, 1), aliasNumber("DOCUME~1", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, 12), aliasNumber("DOCUM~12", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, 3), aliasNumber("AB~3    ", "AB"));
    // Another stem, a plain name, a number out of range, and a tilde in the
    // wrong place are not this stem's aliases.
    try std.testing.expectEqual(@as(?u32, null), aliasNumber("DOCUMX~1", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, null), aliasNumber("DOCUMENT", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, null), aliasNumber("DOCUME~0", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, null), aliasNumber("DOCU~100", "DOCUME"));
    try std.testing.expectEqual(@as(?u32, null), aliasNumber("DOC~1   ", "DOCUME"));
    // A longer stem is cut to make room, so the same record is its alias too.
    try std.testing.expectEqual(@as(?u32, 1), aliasNumber("DOCUME~1", "DOCUMENT"));
}

test "a directory is removed once it is empty, and refused while it holds anything" {
    const sectors = 20_000;
    const bytes = try std.testing.allocator.alloc(u8, sectors * layout.SECTOR);
    defer std.testing.allocator.free(bytes);
    var medium = block.Memory{ .bytes = bytes };
    const dev = medium.device("card");
    try format.write(&dev, try layout.plan(sectors, .{}));
    var vol = try mount(&dev);

    const folder = try createDirectory(&vol, rootIterator(&vol), "folder", 0);
    const inside = try createFile(&vol, iterate(&vol, folder), "note.txt", 0);
    try std.testing.expectError(error.NotEmpty, removeDir(&vol, folder));
    try std.testing.expectError(error.NotDirectory, removeDir(&vol, inside));

    try unlink(&vol, inside);
    try removeDir(&vol, try lookupPath(&vol, "folder"));
    try std.testing.expectError(error.NotFound, lookupPath(&vol, "folder"));

    const found = try check.run(&vol, std.testing.allocator, .{});
    try std.testing.expect(found.quiet());
}
