//! Files read and written whole.
//!
//! What a program does with a file it is going to decode, show or parse:
//! open it, read as much as fits, close it. Written once so the loop that
//! keeps reading until the file or the room runs out lives in one place,
//! and the mistake it guards against, a short read taken for the end, can
//! be made only here. `readWhole` takes as much as fits, for a head or a
//! caller that sizes its room from the file; `readEntire` refuses a file
//! that does not fit, for a document that is read back and written again.
//! `copy` and `put` are the whole-file moves the other way round: the same
//! loop, writing.

const std = @import("std");
const dir = @import("dir.zig");
const paths = @import("lib").paths;
const walk = @import("walk.zig");
const sys = @import("sys");

/// Read the file at `path` into `into`, as much of it as fits, and say how
/// much. Null for a file that cannot be opened; a file that is there but
/// empty reads as nothing at all.
pub fn readWhole(path: []const u8, into: []u8) ?usize {
    const handle = sys.open(path, .{}) catch return null;
    defer sys.close(handle);
    return fill(handle, into) catch null;
}

/// Read `into.len` bytes of the file at `path` starting `from` bytes in, and
/// say how much came back. Null for a file that cannot be opened or seeked.
///
/// What a caller with a head in hand and an offset out of it wants: a raw
/// photograph keeps the picture it carries megabytes past its own tables, and
/// reading that stretch is the difference between a preview and reading a
/// twelve megabyte file to take one megabyte out of the middle.
pub fn readAt(path: []const u8, from: usize, into: []u8) ?usize {
    const handle = sys.open(path, .{}) catch return null;
    defer sys.close(handle);

    const offset = std.math.cast(isize, from) orelse return null;
    _ = sys.seek(handle, offset, sys.SEEK_SET) catch return null;
    return fill(handle, into) catch null;
}

/// What a file is, without reading any of it.
pub const Facts = struct { size: usize, mtime: i64 };

/// How large a file is and when it was written, or nothing for one that
/// cannot be asked about.
///
/// What a program does before deciding whether to read a file at all: a
/// picture too large to hold is refused for the room it would have taken
/// rather than after taking it. The record the kernel answers with is decoded
/// here, because the buffer it lands in is a frame nobody should be handing
/// back a pointer into.
pub fn factsOf(path: []const u8) ?Facts {
    var record: [512]u8 = undefined;
    const told = sys.stat(path, &record) catch return null;
    const entry = sys.Dirent.decode(&record, told) orelse return null;
    return .{ .size = entry.size, .mtime = entry.mtime };
}

pub const AllocError = EntireError || error{OutOfMemory};

/// The whole of the file at `path`, in memory from `gpa` that the caller
/// gives back. How large it is is asked first, so a file larger than `limit`
/// is refused for the room it would take before any is taken, and one that
/// changed size while it was read is not the file that was asked about.
pub fn readAlloc(gpa: std.mem.Allocator, path: []const u8, limit: usize) AllocError![]u8 {
    const facts = factsOf(path) orelse return error.NoFile;
    if (facts.size > limit) return error.TooBig;
    const bytes = try gpa.alloc(u8, facts.size);
    errdefer gpa.free(bytes);
    if (try readEntire(path, bytes) != bytes.len) return error.Unreadable;
    return bytes;
}

pub const EntireError = error{ NoFile, TooBig, Unreadable };

/// Read the file at `path` into `into` entire, and say how long it is. A
/// file with more in it than the room is refused rather than cut short, so
/// what comes back is the file or nothing, and a document read this way is
/// never written back shorter than it was.
pub fn readEntire(path: []const u8, into: []u8) EntireError!usize {
    const handle = sys.open(path, .{}) catch return error.NoFile;
    defer sys.close(handle);
    const read = try fill(handle, into);
    if (read < into.len) return read;
    // The room is full. One byte more tells a file that fits exactly from
    // one that goes on.
    var more: [1]u8 = undefined;
    if ((sys.read(handle, &more) catch 0) > 0) return error.TooBig;
    return read;
}

/// Read from `handle` until the file or the room runs out, and say how much.
/// A failed read is an error, not the end of the file: a file half read must
/// not come back as a short one.
fn fill(handle: u32, into: []u8) error{Unreadable}!usize {
    var read: usize = 0;
    while (read < into.len) {
        const n = sys.read(handle, into[read..]) catch return error.Unreadable;
        if (n == 0) break;
        read += n;
    }
    return read;
}

/// Write `bytes` as the whole of the file at `path`, creating it or
/// replacing what was there.
///
/// Written beside it first, as `path` with `.new` on the end, and moved over
/// it only once every byte is down: a rename on these volumes repoints the
/// name in one step, so a power cut or a full card leaves the old file or
/// the new one and never half of either. Synced before it returns, because a
/// save that says it is done is a promise the next power cut must keep.
pub fn put(path: []const u8, bytes: []const u8) PutError!void {
    var name: [paths.MAX]u8 = undefined;
    const staged = beside(path, &name) orelse return error.CannotCreate;

    {
        const handle = sys.open(staged, .{ .write = true, .create = true, .truncate = true }) catch
            return error.CannotCreate;
        defer sys.close(handle);
        writeAll(handle, bytes) catch {
            sys.unlink(staged) catch {};
            return error.NoSpace;
        };
    }

    try settle(staged, path);
}

/// Where a file is written before it replaces `path`: beside it, with
/// `.new` on the end. Null when the name does not fit.
fn beside(path: []const u8, into: *[paths.MAX]u8) ?[]const u8 {
    return std.mem.print(into, "{s}.new", .{path}) catch null;
}

/// Move a file written beside `path` over it, and sync. The staged copy is
/// removed when the rename is refused, leaving the old file as it was.
fn settle(staged: []const u8, path: []const u8) error{CannotReplace}!void {
    sys.rename(staged, path) catch {
        sys.unlink(staged) catch {};
        return error.CannotReplace;
    };
    _ = sys.sync();
}

pub const PutError = error{
    CannotCreate,
    NoSpace,
    /// Everything was written beside the file and the old one could not be
    /// replaced with it. The old one is as it was.
    CannotReplace,
};

/// Write the whole of `bytes`, going round again for a short write.
///
/// A short write is not a failed one, and taking the first for the second is
/// the writing half of the mistake this module exists to make only once: a
/// file written short comes back as a file that was always that length.
fn writeAll(handle: u32, bytes: []const u8) error{NoSpace}!void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = sys.write(handle, bytes[written..]) catch return error.NoSpace;
        if (n == 0) return error.NoSpace;
        written += n;
    }
}

pub const CopyError = error{
    /// The source and the destination name the same file, which would empty
    /// it before a byte had been read.
    Itself,
    /// Directories are walked and created, which is a different job.
    Directory,
    NoFile,
    CannotCreate,
    Unreadable,
    NoSpace,
    /// Everything was written beside the destination and it could not be
    /// replaced with it. The destination is as it was.
    CannotReplace,
};

/// How much is read or written at once: what one request to a USB volume
/// carries, so a copy is one mass-storage command per block rather than
/// sixteen. The filesystem passes a run this long down whole. Beside the
/// function rather than on its frame: the user stack is thirty-two
/// kilobytes for everything.
pub const BLOCK = 64 * 1024;
pub var block: [BLOCK]u8 = undefined;

/// Copy the whole of one file onto another, creating it or replacing what
/// was there.
///
/// Written here rather than in whichever command wanted it first: a file
/// manager, a copy command and a program filing its own work all want the
/// same loop, and a short write taken for a failure is the mistake it exists
/// to make only once. Written beside the destination and moved over it, as
/// `put` does, so a copy that fails part way leaves the old file whole.
pub fn copy(from: []const u8, to: []const u8) CopyError!void {
    if (std.mem.eql(u8, from, to)) return error.Itself;
    if (dir.isDirectory(from)) return error.Directory;

    const source = sys.open(from, .{}) catch return error.NoFile;
    defer sys.close(source);

    var name: [paths.MAX]u8 = undefined;
    const staged = beside(to, &name) orelse return error.CannotCreate;
    {
        const target = sys.open(staged, .{ .write = true, .create = true, .truncate = true }) catch
            return error.CannotCreate;
        defer sys.close(target);
        errdefer sys.unlink(staged) catch {};

        while (true) {
            const got = sys.read(source, &block) catch return error.Unreadable;
            if (got == 0) break;
            try writeAll(target, block[0..got]);
        }
    }
    try settle(staged, to);
}

pub const TreeError = error{
    /// `from` is not a folder.
    NotFolder,
    /// `to` is `from` or lies inside it: the copy would walk into itself.
    Inside,
    /// Something is at `to` already, or the folder could not be made there.
    CannotCreate,
    /// A name could not be copied, or a folder could not be reached whole.
    /// Nothing was left at `to`.
    Incomplete,
};

/// Copy the folder `from`, and everything in it, to a new folder `to`.
///
/// Whole or not at all: half a folder copied looks like the folder and is
/// not, so the copy is made beside `to` and renamed into place only once
/// every name in it arrived, and removed otherwise. Dotted names are copied
/// too. `walker` is the caller's, because a walk holds a listing per level
/// and is too large for the user stack.
pub fn copyTree(walker: *walk.Walk, from: []const u8, to: []const u8) TreeError!void {
    if (!dir.isDirectory(from)) return error.NotFolder;
    if (paths.within(to, from)) return error.Inside;
    if (exists(to)) return error.CannotCreate;

    var name: [paths.MAX]u8 = undefined;
    const staged = beside(to, &name) orelse return error.CannotCreate;
    // Left by a copy cut off before it could finish or clear up.
    if (exists(staged)) removeTree(walker, staged) catch return error.CannotCreate;
    sys.mkdir(staged) catch return error.CannotCreate;

    var job = Copying{ .from = from, .to = staged };
    walker.dotted = true;
    walker.post = false;
    const summary = walker.each(from, &job, Copying.visit);

    if (job.whole and !summary.cut) {
        sys.rename(staged, to) catch {};
        if (!exists(staged)) {
            _ = sys.sync();
            return;
        }
    }
    removeTree(walker, staged) catch {};
    return error.Incomplete;
}

const Copying = struct {
    from: []const u8,
    to: []const u8,
    whole: bool = true,

    fn visit(self: *Copying, depth: usize, found: walk.Found) void {
        _ = depth;
        if (!self.whole) return;
        const name = switch (found) {
            .unreadable, .more => {
                self.whole = false;
                return;
            },
            .name => |name| name,
        };
        var buf: [paths.MAX]u8 = undefined;
        const target = paths.rebased(name.path, self.from, self.to, &buf) orelse {
            self.whole = false;
            return;
        };
        if (name.is_dir) {
            sys.mkdir(target) catch {
                self.whole = false;
            };
        } else {
            copy(name.path, target) catch {
                self.whole = false;
            };
        }
    }
};

pub const RemoveError = error{
    /// Something in it could not be removed, or reached. What could be is
    /// gone.
    Incomplete,
};

/// Remove the folder `path` and everything in it.
pub fn removeTree(walker: *walk.Walk, path: []const u8) RemoveError!void {
    var job = Removing{};
    walker.dotted = true;
    walker.post = true;
    const summary = walker.each(path, &job, Removing.visit);
    sys.rmdir(path) catch return error.Incomplete;
    if (!job.whole or summary.cut) return error.Incomplete;
}

const Removing = struct {
    whole: bool = true,

    fn visit(self: *Removing, depth: usize, found: walk.Found) void {
        _ = depth;
        switch (found) {
            .unreadable, .more => self.whole = false,
            .name => |name| (if (name.is_dir) sys.rmdir(name.path) else sys.unlink(name.path)) catch {
                self.whole = false;
            },
        }
    }
};

/// Whether anything, file or directory, is at `path`.
pub fn exists(path: []const u8) bool {
    const handle = sys.open(path, .{}) catch return dir.isDirectory(path);
    sys.close(handle);
    return true;
}
