//! Ethernet frames and, for now, the one kind that matters: ARP.
//!
//! Pure, so the frame arithmetic is host-tested and shared by the service
//! and its tools. Until the IP stack lands, an ARP request is the whole of
//! outbound traffic: a hand-built frame the wire understands without any
//! software above it, and the reply is the proof that rings, buffers and
//! interrupts all carry the real thing.
//!
//! The frame is described as one enum of positions rather than as a struct:
//! a struct the compiler pads would silently disagree with the wire, and a
//! table of offsets is what a frame actually is. The golden byte test below
//! then pins the whole layout at compile time.

const std = @import("std");
const mac_mod = @import("mac.zig");

/// An EtherType, the two bytes that say what a frame carries.
pub const EtherType = enum(u16) {
    arp = 0x0806,
    ipv4 = 0x0800,
    ipv6 = 0x86DD,
    /// Authentication traffic, which belongs to the supplicant and never
    /// reaches the stack.
    eapol = 0x888E,
    _,
};

/// An ARP operation: one asks, two answers.
pub const Op = enum(u16) {
    request = 1,
    reply = 2,
    _,
};

/// Every position that matters, inside a whole frame. The names are the
/// bytes; an ARP request for "who has a.b.c.d" writes these slots and the
/// wire understands it.
pub const At = enum(u8) {
    mac_dst = 0,
    mac_src = 6,
    ether_type = 12,
    htype = 14,
    ptype = 16,
    hlen = 18,
    plen = 19,
    op = 20,
    sender_mac = 22,
    sender_ip = 28,
    target_mac = 32,
    target_ip = 38,
    end = 42,
};

/// A whole frame's worth: 14 bytes of header, 28 of ARP.
pub const FRAME: usize = @backingInt(At.end);

/// The header every frame starts with: where it goes, where it is from,
/// and what it carries.
pub const HEADER: usize = @backingInt(At.htype);

/// IEEE 802.3 sizes. A frame here is counted without its check sequence,
/// as every driver hands one over.
pub const MTU: usize = 1500;
pub const FCS: usize = 4;
/// An 802.1Q tag, between the source address and the type.
pub const VLAN_TAG: usize = 4;
/// The shortest frame on the wire: 64 bytes with the check sequence.
pub const MIN_FRAME: usize = 60;
/// The longest untagged frame, and the longest tagged one.
pub const MAX_FRAME: usize = HEADER + MTU;
pub const MAX_TAGGED_FRAME: usize = MAX_FRAME + VLAN_TAG;

comptime {
    if (MAX_FRAME != 1514 or MAX_TAGGED_FRAME != 1518) @compileError("802.3 frame sizes");
}

/// Write a whole frame carrying `payload` under `ether_type`, returning
/// its length, or null when it does not fit.
pub fn write(into: []u8, dst: mac_mod.Address, src: mac_mod.Address, carries: EtherType, payload: []const u8) ?usize {
    const len = HEADER + payload.len;
    if (into.len < len) return null;
    writeHeader(into, dst, src, carries);
    @memcpy(into[HEADER..][0..payload.len], payload);
    return len;
}

/// The header alone, for a caller that already has the payload where it
/// wants it. Refuses a buffer too short to hold one.
pub fn writeHeader(into: []u8, dst: mac_mod.Address, src: mac_mod.Address, carries: EtherType) void {
    @memcpy(into[@backingInt(At.mac_dst)..][0..6], &dst);
    @memcpy(into[@backingInt(At.mac_src)..][0..6], &src);
    std.mem.writeInt(u16, into[@backingInt(At.ether_type)..][0..2], @backingInt(carries), .big);
}

/// Where a frame is going, where it came from, and what it carries.
pub fn destinationOf(frame: []const u8) mac_mod.Address {
    return frame[@backingInt(At.mac_dst)..][0..6].*;
}

pub fn sourceOf(frame: []const u8) mac_mod.Address {
    return frame[@backingInt(At.mac_src)..][0..6].*;
}

pub fn carriedBy(frame: []const u8) EtherType {
    return @fromBackingInt(@intCast(std.mem.readInt(u16, frame[@backingInt(At.ether_type)..][0..2], .big)));
}

test "a frame written here reads back field by field" {
    var into: [32]u8 = undefined;
    const len = write(&into, .{ 1, 2, 3, 4, 5, 6 }, .{ 7, 8, 9, 10, 11, 12 }, .eapol, "key").?;
    try std.testing.expectEqual(@as(usize, 17), len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, into[0..6]);
    try std.testing.expectEqualSlices(u8, &.{ 7, 8, 9, 10, 11, 12 }, into[6..12]);
    try std.testing.expectEqual(EtherType.eapol, carriedBy(&into));
    try std.testing.expectEqualStrings("key", into[14..17]);
    try std.testing.expectEqual(@as(?usize, null), write(into[0..10], @splat(0), @splat(0), .arp, "key"));
}

comptime {
    if (@backingInt(At.end) != 42) @compileError("an ARP frame is 42 bytes");
}

/// One ARP request that already says who is asking and for whom:
/// "who has `target`, tell `source`". The destination is everybody.
pub fn arpRequest(
    out: *[FRAME]u8,
    source_mac: mac_mod.Address,
    source_addr: u32,
    target_addr: u32,
) void {
    // To everybody: an ARP request is a question the whole segment hears.
    writeHeader(out, mac_mod.broadcast, source_mac, .arp);

    write16(out, .htype, 1); // ethernet
    write16(out, .ptype, 0x0800); // ipv4
    out[@backingInt(At.hlen)] = 6;
    out[@backingInt(At.plen)] = 4;
    write16(out, .op, @backingInt(Op.request));
    @memcpy(
        out[@backingInt(At.sender_mac)..@backingInt(At.sender_ip)],
        &source_mac,
    );
    write32(out, .sender_ip, source_addr);
    @memset(out[@backingInt(At.target_mac)..@backingInt(At.target_ip)], 0x00);
    write32(out, .target_ip, target_addr);
}

/// What any ARP frame says, whichever way it points: the operation, and
/// whoever sent it. Null for anything that is not ARP.
pub fn arpParts(frame: []const u8) ?struct { op: Op, peer_mac: [6]u8, peer_addr: u32 } {
    if (frame.len < FRAME) return null;
    if (std.mem.readInt(u16, frame[@backingInt(At.ether_type)..][0..2], .big) !=
        @backingInt(EtherType.arp)) return null;

    var mac: [6]u8 = undefined;
    @memcpy(&mac, frame[@backingInt(At.sender_mac)..@backingInt(At.sender_ip)]);
    return .{
        .op = @fromBackingInt(@intCast(std.mem.readInt(u16, frame[@backingInt(At.op)..][0..2], .big))),
        .peer_mac = mac,
        .peer_addr = std.mem.readInt(u32, frame[@backingInt(At.sender_ip)..][0..4], .big),
    };
}

/// What an ARP reply says: the peer that answered, by hardware and by
/// protocol address. Null for anything else, including a frame that is not
/// ARP or is a request: a pointer into the frame, alive as long as it is.
pub fn arpPeer(frame: []const u8) ?struct { mac: [6]u8, addr: u32 } {
    if (frame.len < FRAME) return null;
    if (std.mem.readInt(u16, frame[@backingInt(At.ether_type)..][0..2], .big) !=
        @backingInt(EtherType.arp)) return null;
    if (std.mem.readInt(u16, frame[@backingInt(At.op)..][0..2], .big) !=
        @backingInt(Op.reply)) return null;

    var mac: [6]u8 = undefined;
    @memcpy(&mac, frame[@backingInt(At.sender_mac)..@backingInt(At.sender_ip)]);
    return .{
        .mac = mac,
        .addr = std.mem.readInt(u32, frame[@backingInt(At.sender_ip)..][0..4], .big),
    };
}

fn write16(frame: []u8, at: At, value: u16) void {
    std.mem.writeInt(u16, frame[@backingInt(at)..][0..2], value, .big);
}

fn write32(frame: []u8, at: At, value: u32) void {
    std.mem.writeInt(u32, frame[@backingInt(at)..][0..4], value, .big);
}

test "a built request is the frame a wire expects" {
    const mac = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
    var frame: [FRAME]u8 = undefined;
    arpRequest(&frame, mac, 0x0A00020F, 0x0A000202);

    const want = [_]u8{
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0x52, 0x54, 0x00, 0x12, 0x34, 0x56,
        0x08, 0x06, // ARP
        0x00, 0x01, // ethernet
        0x08, 0x00, // ipv4
        0x06, 0x04, // 6-byte hardware, 4-byte protocol
        0x00, 0x01, // request
        0x52, 0x54,
        0x00, 0x12,
        0x34, 0x56,
        0x0A, 0x00, 0x02, 0x0F, // 10.0.2.15
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00,
        0x0A, 0x00, 0x02, 0x02, // 10.0.2.2
    };
    try std.testing.expectEqualSlices(u8, &want, &frame);
}

test "a reply names its peer, a request names nobody" {
    var frame: [FRAME]u8 = undefined;
    arpRequest(&frame, .{ 1, 2, 3, 4, 5, 6 }, 0x0A00020F, 0x0A000202);
    try std.testing.expectEqual(null, arpPeer(&frame));

    // Turn the request into a reply: operation 2, addresses swapped, and
    // the target mac now known.
    write16(&frame, .op, 2);
    const peer_mac = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    @memcpy(frame[@backingInt(At.sender_mac)..@backingInt(At.sender_ip)], &peer_mac);
    write32(&frame, .sender_ip, 0x0A000202);
    @memcpy(frame[@backingInt(At.target_mac)..@backingInt(At.target_ip)], frame[@backingInt(At.mac_src)..@backingInt(At.ether_type)]);
    write32(&frame, .target_ip, 0x0A00020F);

    const peer = arpPeer(&frame).?;
    try std.testing.expectEqualSlices(u8, &peer_mac, &peer.mac);
    try std.testing.expectEqual(@as(u32, 0x0A000202), peer.addr);
}

test "a frame that is not ARP names nobody" {
    var frame: [FRAME]u8 = @splat(0);
    write16(&frame, .ether_type, @backingInt(EtherType.ipv4));
    try std.testing.expectEqual(null, arpPeer(&frame));
}
