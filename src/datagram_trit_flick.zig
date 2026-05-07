//! Datagram trit/flick envelope.
//!
//! This module connects the low-latency side of the stack:
//! QUIC/WebTransport-style datagrams carry lossy world-state pressure,
//! `trit_tick.zig` supplies the exact clock, `gay/protocol.zig` supplies
//! path-colored probe identity, and `syrup.zig` supplies canonical bytes.
//!
//! Authority-bearing OCapN traffic must still use reliable CapTP framing.

const std = @import("std");
const syrup = @import("syrup");
const trit_tick = @import("trit_tick.zig");
const protocol = @import("gay/protocol.zig");
const splitmix = @import("gay/splitmix.zig");

pub const MAX_DATAGRAM_SIZE: usize = 1200;

pub const Trit = enum(i2) {
    minus = -1,
    zero = 0,
    plus = 1,

    pub fn toInt(self: Trit) i2 {
        return @intFromEnum(self);
    }
};

pub const PayloadKind = enum {
    pressure,
    color,
    heartbeat,
    terminal_cell,
    media_frame,
    authority,

    pub fn datagramSafe(self: PayloadKind) bool {
        return self != .authority;
    }
};

pub const DatagramTick = struct {
    pub const syrup_label = "datagram:trit-flick";

    connection_id: u64,
    path_id: u32,
    nonce: u64,
    tick: i64,
    flick: i64,
    trit: Trit,
    kind: PayloadKind,
    cost: u32,
    color: [7]u8,
    payload_hash: u64,

    pub fn init(
        connection_id: u64,
        path_id: u32,
        nonce: u64,
        tick: i64,
        kind: PayloadKind,
        cost: u32,
        payload: []const u8,
    ) !DatagramTick {
        if (!kind.datagramSafe()) return error.AuthorityRequiresReliableChannel;

        const instant = trit_tick.Instant{ .ticks = tick };
        const rgb = protocol.probeColor(nonce, connection_id, path_id, splitmix.GAY_SEED);

        return .{
            .connection_id = connection_id,
            .path_id = path_id,
            .nonce = nonce,
            .tick = tick,
            .flick = instant.toFlicks(),
            .trit = tritForTick(tick),
            .kind = kind,
            .cost = cost,
            .color = rgbToHex(rgb),
            .payload_hash = fnv1a64(payload),
        };
    }

    pub fn toSyrup(self: DatagramTick, allocator: std.mem.Allocator) !syrup.Value {
        return syrup.serialize(DatagramTick, self, allocator);
    }

    pub fn encodeDatagram(self: DatagramTick, allocator: std.mem.Allocator, out: []u8) ![]const u8 {
        const value = try self.toSyrup(allocator);
        const encoded = try value.encodeBuf(out);
        if (encoded.len > MAX_DATAGRAM_SIZE) return error.DatagramTooLarge;
        return encoded;
    }
};

pub fn tritForTick(tick: i64) Trit {
    const second = @divFloor(tick, @as(i64, @intCast(trit_tick.TICKS_PER_SECOND)));
    return switch (@mod(second, 3)) {
        0 => .zero,
        1 => .plus,
        2 => .minus,
        else => unreachable,
    };
}

pub fn conserved(trits: []const Trit) bool {
    var sum: i32 = 0;
    for (trits) |t| {
        sum += @as(i32, @intFromEnum(t));
    }
    return @mod(sum, 3) == 0;
}

pub fn datagramSafe(kind: PayloadKind) bool {
    return kind.datagramSafe();
}

fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |byte| {
        h ^= byte;
        h *%= 0x100000001b3;
    }
    return h;
}

fn rgbToHex(rgb: protocol.RGB) [7]u8 {
    const hex_chars = "0123456789ABCDEF";
    const r = channelByte(rgb.r);
    const g = channelByte(rgb.g);
    const b = channelByte(rgb.b);

    return .{
        '#',
        hex_chars[r >> 4],
        hex_chars[r & 0x0f],
        hex_chars[g >> 4],
        hex_chars[g & 0x0f],
        hex_chars[b >> 4],
        hex_chars[b & 0x0f],
    };
}

fn channelByte(v: f64) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

test "tick maps exactly to flick and GF(3) trit" {
    const tick0: i64 = 0;
    const tick1: i64 = @intCast(trit_tick.TICKS_PER_SECOND);
    const tick2: i64 = @intCast(trit_tick.TICKS_PER_SECOND * 2);

    try std.testing.expectEqual(@as(i64, 0), (trit_tick.Instant{ .ticks = tick0 }).toFlicks());
    try std.testing.expectEqual(@as(i64, 5), (trit_tick.Instant{ .ticks = 1 }).toFlicks());
    try std.testing.expectEqual(Trit.zero, tritForTick(tick0));
    try std.testing.expectEqual(Trit.plus, tritForTick(tick1));
    try std.testing.expectEqual(Trit.minus, tritForTick(tick2));
}

test "datagram envelope encodes as syrup under MTU" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const env = try DatagramTick.init(
        0x6969,
        4,
        0x71d0995e41c188e0,
        @intCast(trit_tick.TICKS_PER_SECOND),
        .pressure,
        3500,
        "orphan-pressure",
    );

    var buf: [MAX_DATAGRAM_SIZE]u8 = undefined;
    const encoded = try env.encodeDatagram(arena.allocator(), &buf);

    try std.testing.expect(encoded.len < MAX_DATAGRAM_SIZE);
    try std.testing.expect(std.mem.startsWith(u8, encoded, "<19\"datagram:trit-flick"));
    try std.testing.expectEqual(@as(i64, @intCast(trit_tick.TICKS_PER_SECOND * 5)), env.flick);
    try std.testing.expectEqual(Trit.plus, env.trit);
}

test "path probe identity determines color" {
    const a = try DatagramTick.init(0xabc, 1, 0x1234, 0, .color, 0, "same");
    const b = try DatagramTick.init(0xabc, 1, 0x1234, 0, .color, 0, "same");
    const c = try DatagramTick.init(0xabc, 1, 0x1235, 0, .color, 0, "same");

    try std.testing.expectEqualSlices(u8, &a.color, &b.color);
    try std.testing.expect(!std.mem.eql(u8, &a.color, &c.color));
}

test "authority payloads stay off lossy datagrams" {
    const result = DatagramTick.init(0xabc, 1, 0x1234, 0, .authority, 0, "capability");
    try std.testing.expectError(error.AuthorityRequiresReliableChannel, result);
}

test "GF(3) conservation over the operation triad" {
    const triad = [_]Trit{ .minus, .zero, .plus };
    try std.testing.expect(conserved(&triad));
}
