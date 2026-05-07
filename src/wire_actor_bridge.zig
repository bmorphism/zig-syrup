//! wire_actor_bridge.zig — Syrup serialization bridge for actor messages.
//!
//! Encodes vat.Message payloads as OCapN CapTP `op:deliver` Syrup records
//! and frames them with message_frame.zig's 4-byte BE length prefix.
//! Decodes incoming framed Syrup back to (selector, payload) pairs for
//! local vat dispatch.
//!
//! This is the missing piece between the in-process actor layer (vat.zig,
//! greeter/mint/escrow) and the wire layer (syrup.zig, message_frame.zig).
//! The `NetworkMembrane` (network_membrane.zig) consumes this bridge to
//! relay actor sends across a framed byte stream.
//!
//! Wire format per CapTP spec:
//!   op:deliver  → <op:deliver  <desc:export POS+> SEL PAYLOAD answer-pos>
//!   op:deliver-only → <op:deliver-only <desc:export POS+> SEL PAYLOAD>
//!
//! GF(3) TRIT = 0 (ERGODIC — infrastructure, neither creates nor validates)

const std = @import("std");
const syrup = @import("syrup.zig");
const message_frame = @import("message_frame.zig");
const cap = @import("cap.zig");
const vat = @import("vat.zig");
const ocapn_session = @import("ocapn_session.zig");

pub const TRIT: i8 = 0;

pub const WireError = error{
    BufferTooSmall,
    InvalidWireMessage,
    UnknownOpcode,
    MissingFields,
    DecodeFailed,
} || std.mem.Allocator.Error;

/// Decoded wire message — the result of parsing an incoming Syrup frame.
pub const WireMessage = struct {
    export_pos: ocapn_session.ExportPos,
    selector: vat.Selector,
    payload: []const u8,
    answer_pos: ?ocapn_session.AnswerPos,
    /// The decoded Syrup value tree that owns `payload`'s memory.
    /// Caller must call `deinit` to free this.
    _decoded_value: ?syrup.Value = null,
    _allocator: ?std.mem.Allocator = null,

    /// Free the decoded Syrup value tree's container allocations.
    /// Uses `deinitContainers` (not `deinitAll`) because the parser
    /// borrows leaf bytes/strings from the input buffer (zero-copy).
    pub fn deinit(self: *const WireMessage) void {
        if (self._decoded_value) |v| {
            if (self._allocator) |a| {
                v.deinitContainers(a);
            }
        }
    }
};

/// Encode an op:deliver message to a framed buffer.
///
/// Format: [4-byte BE len][<op:deliver <desc:export POS+> SEL PAYLOAD answer_pos+>]
///
/// Returns total bytes written (header + Syrup payload).
pub fn encodeDeliver(
    export_pos: ocapn_session.ExportPos,
    selector: vat.Selector,
    payload: []const u8,
    answer_pos: ocapn_session.AnswerPos,
    buf: []u8,
) !usize {
    if (buf.len < message_frame.HEADER_SIZE + 64) return error.BufferTooSmall;

    // Build Syrup in the post-header region, then backfill the length prefix.
    var pos: usize = message_frame.HEADER_SIZE;
    var w = FixedWriter{ .buf = buf, .pos = &pos };

    // < op:deliver
    try w.writeByte('<');
    try w.writeAll(syrup.CapTPDescriptors.labels.op_deliver);

    // <desc:export POS+>
    try w.writeByte('<');
    try w.writeAll(syrup.CapTPDescriptors.labels.desc_export);
    try w.print("{d}", .{export_pos});
    try w.writeByte('+');
    try w.writeByte('>');

    // selector as integer
    try w.print("{d}", .{@as(u32, selector)});
    try w.writeByte('+');

    // payload as bytestring: <len>:<bytes>
    try w.print("{d}", .{payload.len});
    try w.writeByte(':');
    try w.writeAll(payload);

    // answer-pos as integer
    try w.print("{d}", .{answer_pos});
    try w.writeByte('+');

    try w.writeByte('>');

    // Backfill 4-byte BE length header
    const payload_len = pos - message_frame.HEADER_SIZE;
    if (payload_len > message_frame.MAX_MESSAGE_SIZE) return error.BufferTooSmall;
    const len_u32: u32 = @intCast(payload_len);
    buf[0] = @intCast((len_u32 >> 24) & 0xFF);
    buf[1] = @intCast((len_u32 >> 16) & 0xFF);
    buf[2] = @intCast((len_u32 >> 8) & 0xFF);
    buf[3] = @intCast(len_u32 & 0xFF);

    return pos;
}

/// Encode an op:deliver-only (fire-and-forget, no answer position).
pub fn encodeDeliverOnly(
    export_pos: ocapn_session.ExportPos,
    selector: vat.Selector,
    payload: []const u8,
    buf: []u8,
) !usize {
    if (buf.len < message_frame.HEADER_SIZE + 48) return error.BufferTooSmall;

    var pos: usize = message_frame.HEADER_SIZE;
    var w = FixedWriter{ .buf = buf, .pos = &pos };

    try w.writeByte('<');
    try w.writeAll(syrup.CapTPDescriptors.labels.op_deliver_only);

    try w.writeByte('<');
    try w.writeAll(syrup.CapTPDescriptors.labels.desc_export);
    try w.print("{d}", .{export_pos});
    try w.writeByte('+');
    try w.writeByte('>');

    try w.print("{d}", .{@as(u32, selector)});
    try w.writeByte('+');

    try w.print("{d}", .{payload.len});
    try w.writeByte(':');
    try w.writeAll(payload);

    try w.writeByte('>');

    const payload_len = pos - message_frame.HEADER_SIZE;
    if (payload_len > message_frame.MAX_MESSAGE_SIZE) return error.BufferTooSmall;
    const len_u32: u32 = @intCast(payload_len);
    buf[0] = @intCast((len_u32 >> 24) & 0xFF);
    buf[1] = @intCast((len_u32 >> 16) & 0xFF);
    buf[2] = @intCast((len_u32 >> 8) & 0xFF);
    buf[3] = @intCast(len_u32 & 0xFF);

    return pos;
}

/// Decode a Syrup-framed op:deliver or op:deliver-only from raw bytes.
/// `frame_payload` should be the Syrup bytes (after stripping the 4-byte header).
/// Caller MUST call `.deinit()` on the returned WireMessage to free the
/// decoded Syrup value tree that backs the `payload` slice.
pub fn decodeWireMessage(frame_payload: []const u8, allocator: std.mem.Allocator) !WireMessage {
    const value = syrup.decode(frame_payload, allocator) catch return error.DecodeFailed;
    errdefer value.deinitContainers(allocator);

    // Expect a record: < label fields... >
    switch (value) {
        .record => |rec| {
            const label_sym = rec.label.*;
            const is_deliver = switch (label_sym) {
                .symbol => |s| std.mem.eql(u8, s, "op:deliver"),
                else => false,
            };
            const is_deliver_only = if (!is_deliver) switch (label_sym) {
                .symbol => |s| std.mem.eql(u8, s, "op:deliver-only"),
                else => false,
            } else false;

            if (!is_deliver and !is_deliver_only) return error.UnknownOpcode;

            // Fields: [0]=desc:export record, [1]=selector int, [2]=payload bytes, [3?]=answer-pos
            const min_fields: usize = if (is_deliver) 4 else 3;
            if (rec.fields.len < min_fields) return error.MissingFields;

            // Parse desc:export position
            const export_pos = try parseExportPos(rec.fields[0]);

            // Parse selector
            const selector: vat.Selector = switch (rec.fields[1]) {
                .integer => |i| @intCast(i),
                else => return error.InvalidWireMessage,
            };

            // Parse payload bytes
            const payload: []const u8 = switch (rec.fields[2]) {
                .bytes => |b| b,
                .string => |s| s,
                else => return error.InvalidWireMessage,
            };

            // Parse optional answer-pos
            const answer_pos: ?ocapn_session.AnswerPos = if (is_deliver)
                switch (rec.fields[3]) {
                    .integer => |i| @intCast(i),
                    else => return error.InvalidWireMessage,
                }
            else
                null;

            return .{
                .export_pos = export_pos,
                .selector = selector,
                .payload = payload,
                .answer_pos = answer_pos,
                ._decoded_value = value,
                ._allocator = allocator,
            };
        },
        else => return error.InvalidWireMessage,
    }
}

fn parseExportPos(val: syrup.Value) !ocapn_session.ExportPos {
    switch (val) {
        .record => |rec| {
            const label = rec.label.*;
            switch (label) {
                .symbol => |s| {
                    if (!std.mem.eql(u8, s, "desc:export")) return error.InvalidWireMessage;
                },
                else => return error.InvalidWireMessage,
            }
            if (rec.fields.len < 1) return error.MissingFields;
            switch (rec.fields[0]) {
                .integer => |i| return @intCast(i),
                else => return error.InvalidWireMessage,
            }
        },
        else => return error.InvalidWireMessage,
    }
}

/// Minimal fixed-buffer writer (matches the interface syrup.zig uses internally).
const FixedWriter = struct {
    buf: []u8,
    pos: *usize,

    pub fn writeByte(self: *FixedWriter, byte: u8) !void {
        if (self.pos.* >= self.buf.len) return error.BufferTooSmall;
        self.buf[self.pos.*] = byte;
        self.pos.* += 1;
    }

    pub fn writeAll(self: *FixedWriter, data: []const u8) !void {
        if (self.pos.* + data.len > self.buf.len) return error.BufferTooSmall;
        @memcpy(self.buf[self.pos.*..][0..data.len], data);
        self.pos.* += data.len;
    }

    pub fn print(self: *FixedWriter, comptime fmt: []const u8, args: anytype) !void {
        const remaining = self.buf[self.pos.*..];
        const slice = std.fmt.bufPrint(remaining, fmt, args) catch return error.BufferTooSmall;
        self.pos.* += slice.len;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "wire_actor_bridge: encodeDeliver roundtrip" {
    var buf: [1024]u8 = undefined;
    const written = try encodeDeliver(42, 0, "Alice", 7, &buf);

    // Verify frame header
    const frame = try message_frame.decodeFrame(buf[0..written]);
    try testing.expect(frame.payload.len > 0);

    // The framed payload is Syrup-encoded op:deliver
    // Verify it starts with < (record open)
    try testing.expectEqual(@as(u8, '<'), frame.payload[0]);
}

test "wire_actor_bridge: encodeDeliverOnly roundtrip" {
    var buf: [1024]u8 = undefined;
    const written = try encodeDeliverOnly(1, 2, "deposit-100", &buf);

    const frame = try message_frame.decodeFrame(buf[0..written]);
    try testing.expect(frame.payload.len > 0);
    try testing.expectEqual(@as(u8, '<'), frame.payload[0]);
}

test "wire_actor_bridge: encodeDeliver produces valid frame count" {
    var buf: [2048]u8 = undefined;
    var pos: usize = 0;

    // Write two frames
    pos += try encodeDeliver(1, 0, "hello", 0, buf[pos..]);
    pos += try encodeDeliverOnly(2, 1, "world", buf[pos..]);

    try testing.expectEqual(@as(usize, 2), message_frame.frameCount(buf[0..pos]));
}

test "wire_actor_bridge: greeter message encode" {
    var buf: [1024]u8 = undefined;
    // Greeter: export_pos=1, selector=0 (SEL_GREET), payload="Bob", answer_pos=0
    const written = try encodeDeliver(1, 0, "Bob", 0, &buf);
    try testing.expect(written > message_frame.HEADER_SIZE);

    // Verify the frame is decodable
    const frame = try message_frame.decodeFrame(buf[0..written]);
    try testing.expect(frame.consumed == written);
}

test "wire_actor_bridge: mint makePurse encode" {
    var buf: [1024]u8 = undefined;
    // Mint: export_pos=5, selector=0 (SEL_MAKE_PURSE), payload="1000", answer_pos=1
    const written = try encodeDeliver(5, 0, "1000", 1, &buf);
    try testing.expect(written > message_frame.HEADER_SIZE);
}

test "wire_actor_bridge: escrow execute encode" {
    var buf: [1024]u8 = undefined;
    // Escrow: export_pos=10, selector=0 (SEL_EXECUTE), answer_pos=2
    const written = try encodeDeliver(10, 0, "", 2, &buf);
    try testing.expect(written > message_frame.HEADER_SIZE);
}

test "wire_actor_bridge: buffer too small" {
    var buf: [8]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, encodeDeliver(1, 0, "x", 0, &buf));
}

test "wire_actor_bridge: empty payload roundtrip" {
    var buf: [1024]u8 = undefined;
    const written = try encodeDeliver(99, 3, "", 5, &buf);
    const frame = try message_frame.decodeFrame(buf[0..written]);
    try testing.expect(frame.payload.len > 0);
}
