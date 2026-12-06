//! Filesystem calls.

const std = @import("std");
const abi = @import("lib").syscalls;
const clock = @import("../clock.zig");
const ctx = @import("context.zig");
const fat = @import("../fat.zig");
const handles = @import("../handle.zig");
const path_mod = @import("../path.zig");
const seek = @import("seek.zig");
const block = @import("../block.zig");
const vfs = @import("../vfs.zig");

const Args = ctx.Args;
const Result = ctx.Result;
const Errno = ctx.Errno;
const userRead = ctx.userRead;
const userWrite = ctx.userWrite;
const userPath = ctx.userPath;
const currentHandles = ctx.currentHandles;

fn openFlags(raw: usize) abi.OpenFlags {
    return @bitCast(@as(u32, @truncate(raw)));
}

fn writeDirent(out: []u8, entry: fat.Entry) ?usize {
    const record = abi.Dirent{
        .size = entry.size,
        .mtime = entry.mtime,
        .is_dir = entry.is_dir,
        .name = entry.nameSlice(),
    };
    return record.encode(out);
}

pub fn sys_open(a: Args) Result {
    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();

    const flags = openFlags(a.a2);

    if (flags.directory) {
        const dir = vfs.openDir(path) catch |err| return errnoFor(err);
        const iterator = handles.newIterator(dir.iterator) orelse {
            vfs.close(dir.lease);
            return Errno.nomem.value();
        };
        const slot = ctx.installHandle(.{
            .rights = .{ .read = true },
            .data = .{ .directory = .{
                .lease = dir.lease,
                .iterator = iterator,
                .at_root = dir.at_root,
            } },
        }) orelse return Errno.nomem.value();
        return @intCast(slot);
    }

    const opened = vfs.open(path, .{
        .create = flags.create,
        .truncate = flags.truncate and flags.write,
    }, clock.realtimeSeconds()) catch |err| return errnoFor(err);

    const slot = ctx.installHandle(.{
        .rights = .{ .read = true, .write = flags.write, .seek = true },
        .data = .{ .file = .{
            .lease = opened.lease,
            .entry = opened.entry,
            .offset = if (flags.append) opened.entry.size else 0,
            .append = flags.append,
            .dirty = false,
        } },
    }) orelse return Errno.nomem.value();
    return @intCast(slot);
}

/// Map a filesystem error onto the number userspace sees.
///
/// One place, because the same handful of errors come back from open, create,
/// write and unlink, and each mapping them separately is how a caller ends up
/// being told ENOENT for a full disk.
pub fn errnoFor(err: anyerror) Result {
    return switch (err) {
        error.NotFound, error.NotMounted => Errno.noent.value(),
        error.Gone => Errno.nodev.value(),
        error.Exists, error.AlreadyMounted => Errno.exists.value(),
        error.Busy => Errno.busy.value(),
        error.NotEmpty => Errno.notempty.value(),
        error.TableFull => Errno.nomem.value(),
        error.NotFat, error.Unsupported => Errno.inval.value(),
        error.ReadOnly => Errno.perm.value(),
        error.NoSpace => Errno.nospace.value(),
        error.IsDirectory, error.NotDirectory, error.BadPath, error.NameTooLong, error.BadName, error.CrossDevice => Errno.inval.value(),
        else => Errno.io.value(),
    };
}

pub fn sys_mkdir(a: Args) Result {
    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();

    vfs.mkdir(path, clock.realtimeSeconds()) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_ftruncate(a: Args) Result {
    const table = currentHandles() orelse return Errno.badf.value();
    const h = table.get(@truncate(a.a0)) orelse return Errno.badf.value();
    // Resizing is writing: a handle that may not write may not resize.
    if (!h.rights.write) return Errno.perm.value();
    const open = switch (h.data) {
        .file => |*open| open,
        else => return Errno.inval.value(),
    };
    vfs.resize(open.lease, &open.entry, @truncate(a.a1), clock.realtimeSeconds()) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_mount(a: Args) Result {
    if (ctx.require(.{ .mount = true })) |denied| return denied;

    // A volume is named, not addressed: `userPath` would resolve it against the
    // working directory and turn `hd0p1` into a path nothing is called.
    const name = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();

    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a2, a.a3, &path_buf) orelse return Errno.fault.value();

    const device = block.find(name) orelse return Errno.noent.value();
    const flags: abi.MountFlags = @bitCast(@as(u32, @truncate(a.a4)));

    _ = vfs.mount(path, device, .{ .read_only = flags.read_only }) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_unmount(a: Args) Result {
    if (ctx.require(.{ .mount = true })) |denied| return denied;

    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();

    vfs.unmount(path) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_check_volume(a: Args) Result {
    if (ctx.require(.{ .mount = true })) |denied| return denied;

    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();
    const flags: abi.CheckFlags = @bitCast(@as(u32, @truncate(a.a3)));

    // The check runs before a byte of it reaches the caller: a report
    // written into a page the caller cannot write to must fail as a fault
    // rather than as a volume left half-checked.
    // Checked before the volume is touched: a report the caller cannot be
    // given is a fault, and a fault after the repair would leave the caller
    // with no account of what was done to its volume.
    const out = userWrite(a, a.a2, @sizeOf(abi.CheckReport)) orelse return Errno.fault.value();

    const found = vfs.checkVolume(path, flags.report_only) catch |err| return errnoFor(err);
    @memcpy(out, std.mem.asBytes(&found));
    return 0;
}

pub fn sys_format_volume(a: Args) Result {
    if (ctx.require(.{ .mount = true })) |denied| return denied;

    const name = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    const device = block.find(name) orelse return Errno.noent.value();
    const flags: abi.FormatFlags = @bitCast(@as(u32, @truncate(a.a2)));

    _ = vfs.formatDevice(device, .{ .kind = widthOf(flags.kind) }) catch |err| {
        return errnoFor(err);
    };
    return 0;
}

/// The width a caller named, or null to choose one from the volume's size.
fn widthOf(kind: abi.FatKind) ?fat.Kind {
    return switch (kind) {
        .any => null,
        .fat12 => .fat12,
        .fat16 => .fat16,
        .fat32 => .fat32,
    };
}

pub fn sys_grow_volume(a: Args) Result {
    if (ctx.require(.{ .mount = true })) |denied| return denied;

    const name = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    const device = block.find(name) orelse return Errno.noent.value();

    // Checked before the volume is touched, so a caller that cannot be given
    // the report is refused rather than left without an account of a move.
    const out = userWrite(a, a.a2, @sizeOf(abi.GrowReport)) orelse return Errno.fault.value();

    const done = vfs.growDevice(device) catch |err| return errnoFor(err);
    const report = abi.GrowReport{
        .was = done.from.cluster_count,
        .now = done.to.cluster_count,
        .shifted_sectors = done.shift,
        .moved = done.moving,
    };
    @memcpy(out, std.mem.asBytes(&report));
    return 0;
}

pub fn sys_rename(a: Args) Result {
    var from_buf: [path_mod.MAX]u8 = undefined;
    const from = userPath(a, a.a0, a.a1, &from_buf) orelse return Errno.fault.value();

    var to_buf: [path_mod.MAX]u8 = undefined;
    const to = userPath(a, a.a2, a.a3, &to_buf) orelse return Errno.fault.value();

    vfs.rename(from, to, clock.realtimeSeconds()) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_unlink(a: Args) Result {
    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();

    vfs.unlink(path) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_rmdir(a: Args) Result {
    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();

    vfs.rmdir(path) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_close(a: Args) Result {
    const table = currentHandles() orelse return Errno.badf.value();
    table.close(@truncate(a.a0)) catch |err| return switch (err) {
        error.BadHandle => Errno.badf.value(),
        else => errnoFor(err),
    };
    return 0;
}

pub fn sys_seek(a: Args) Result {
    const table = currentHandles() orelse return Errno.badf.value();
    const h = table.get(@truncate(a.a0)) orelse return Errno.badf.value();
    const f = switch (h.data) {
        .file => |*f| f,
        else => return Errno.badf.value(),
    };
    const displacement: isize = @bitCast(a.a1);
    const whence = std.enums.fromInt(abi.Whence, a.a2) orelse return Errno.inval.value();

    // Seeking past the end is allowed and simply reads nothing, which is what
    // callers computing an offset before checking the size expect.
    f.offset = seek.target(whence, f.offset, f.entry.size, displacement) orelse
        return Errno.inval.value();
    return @intCast(f.offset);
}

pub fn sys_readdir(a: Args) Result {
    const table = currentHandles() orelse return Errno.badf.value();
    const h = table.get(@truncate(a.a0)) orelse return Errno.badf.value();
    const d = switch (h.data) {
        .directory => |*d| d,
        else => return Errno.badf.value(),
    };

    const out = userWrite(a, a.a1, a.a2) orelse return Errno.fault.value();
    if (d.exhausted) return 0;

    // The parent comes first and is made up here rather than passed through.
    //
    // FAT records one in a subdirectory and not in a root, and a filesystem
    // without directory entries at all would record none. A caller that had to
    // know which is which could not be written once, so every directory that
    // has a parent reports one and no directory reports itself.
    if (!d.sent_parent) {
        d.sent_parent = true;
        if (!d.at_root) {
            const record = abi.Dirent{ .size = 0, .mtime = 0, .is_dir = true, .name = ".." };
            const n = record.encode(out) orelse return Errno.nomem.value();
            return @intCast(n);
        }
    }

    while (true) {
        // The iterator points into the volume the directory was opened on;
        // a medium pulled out since ends the listing rather than continuing
        // it into whatever the slot holds next.
        const entry = (vfs.readDir(d.lease, d.iterator) catch |err| return errnoFor(err)) orelse {
            d.exhausted = true;
            return 0;
        };

        // The filesystem's own dot entries are dropped: `..` was answered
        // above, and `.` tells a reader nothing it did not already know.
        const name = entry.nameSlice();
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

        const n = writeDirent(out, entry) orelse return Errno.nomem.value();
        return @intCast(n);
    }
}

/// Everything written so far, on its medium.
pub fn sys_sync(_: Args) Result {
    const committed = handles.commitAllOpen();
    block.flushAll() catch return Errno.io.value();
    return if (committed) 0 else Errno.io.value();
}

pub fn sys_fsync(a: Args) Result {
    const table = currentHandles() orelse return Errno.badf.value();
    const h = table.get(@truncate(a.a0)) orelse return Errno.badf.value();
    const f = switch (h.data) {
        .file => |*f| f,
        else => return Errno.badf.value(),
    };
    handles.commitFile(f) catch |err| return errnoFor(err);
    // A file with nothing new still asks the drive: what an earlier write
    // left in its cache is part of this file too.
    vfs.flush(f.lease) catch |err| return errnoFor(err);
    return 0;
}

pub fn sys_stat(a: Args) Result {
    var path_buf: [path_mod.MAX]u8 = undefined;
    const path = userPath(a, a.a0, a.a1, &path_buf) orelse return Errno.fault.value();
    const out = userWrite(a, a.a2, a.a3) orelse return Errno.fault.value();

    const entry = vfs.stat(path) catch |err| return errnoFor(err);
    const n = writeDirent(out, entry) orelse return Errno.nomem.value();
    return @intCast(n);
}
