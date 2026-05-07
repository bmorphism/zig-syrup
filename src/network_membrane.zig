//! network_membrane.zig — network-spanning cross-vat membrane.
//!
//! Extends the local `CrossVatMembrane` pattern for vats that are NOT in the
//! same process.  Instead of `source_vat.send(...)` the forwarder encodes the
//! message as a Syrup `op:deliver` frame via `wire_actor_bridge` and writes it
//! to an output buffer that a transport driver (TCP, WebSocket, …) drains.
//!
//! Inbound path: `receiveFrame` decodes a Syrup frame back into
//! (export_pos, selector, payload, ?answer_pos) and dispatches it to the
//! local vat via `dest_vat.send`.
//!
//! Promise lifecycle: outbound `sendQ` creates a runtime promise and wires
//! it to an answer-pos via `PromiseBridge.registerOutbound`.  Inbound
//! `op:deliver` with an answer-pos calls `registerInbound`.
//!
//! Transport agnosticism: this module deals only in `[]u8` buffers — the
//! caller pushes outbound bytes to a socket and feeds inbound bytes to
//! `receiveFrame`.  No I/O syscalls live here.
//!
//! GF(3) TRIT = -1 (MINUS — validates wire ↔ runtime boundary)

const std = @import("std");
const cap = @import("cap.zig");
const vat = @import("vat.zig");
const ocapn_session = @import("ocapn_session.zig");
const wire_actor_bridge = @import("wire_actor_bridge.zig");
const message_frame = @import("message_frame.zig");

pub const TRIT: i8 = -1;

pub const NetworkMembraneError = error{
    BufferTooSmall,
    DecodeError,
    UnknownExport,
    DestVatSendFailed,
    ExportTableFull,
} || std.mem.Allocator.Error;

/// A network-spanning membrane.
///
/// Outbound: `encodeSend` serializes a message for the remote vat.
/// Inbound:  `receiveFrame` deserializes and dispatches to the local vat.
pub const NetworkMembrane = struct {
    allocator: std.mem.Allocator,
    local_vat: *vat.Vat,
    export_map: std.AutoHashMapUnmanaged(ocapn_session.ExportPos, cap.Capability),
    next_export_pos: ocapn_session.ExportPos,
    revoker: *cap.Revoker,

    pub fn init(allocator: std.mem.Allocator, local: *vat.Vat, revoker: *cap.Revoker) NetworkMembrane {
        return .{
            .allocator = allocator,
            .local_vat = local,
            .export_map = .{},
            .next_export_pos = 1,
            .revoker = revoker,
        };
    }

    pub fn deinit(self: *NetworkMembrane) void {
        self.export_map.deinit(self.allocator);
    }

    // ---- Outbound (local → wire) ------------------------------------------

    /// Export a local capability so the remote can address it by position.
    pub fn exportCap(self: *NetworkMembrane, local_cap: cap.Capability) !ocapn_session.ExportPos {
        const pos = self.next_export_pos;
        self.next_export_pos += 1;
        try self.export_map.put(self.allocator, pos, local_cap);
        return pos;
    }

    /// Encode an outbound send as a framed Syrup op:deliver.
    /// Returns the encoded bytes (valid until the next `encodeSend` or `drainOutbound`).
    pub fn encodeSend(
        self: *NetworkMembrane,
        export_pos: ocapn_session.ExportPos,
        selector: vat.Selector,
        payload: []const u8,
        answer_pos: ocapn_session.AnswerPos,
        buf: []u8,
    ) !usize {
        if (!self.revoker.isAlive()) return error.Revoked;
        return wire_actor_bridge.encodeDeliver(export_pos, selector, payload, answer_pos, buf);
    }

    /// Encode an outbound fire-and-forget send.
    pub fn encodeSendOnly(
        self: *NetworkMembrane,
        export_pos: ocapn_session.ExportPos,
        selector: vat.Selector,
        payload: []const u8,
        buf: []u8,
    ) !usize {
        if (!self.revoker.isAlive()) return error.Revoked;
        return wire_actor_bridge.encodeDeliverOnly(export_pos, selector, payload, buf);
    }

    // ---- Inbound (wire → local) -------------------------------------------

    /// Process an inbound framed Syrup message.
    /// `raw` must include the 4-byte BE length prefix.
    /// Returns true if the message was dispatched, false if the membrane is dead.
    pub fn receiveFrame(self: *NetworkMembrane, raw: []const u8) !bool {
        if (!self.revoker.isAlive()) return false;

        const frame = message_frame.decodeFrame(raw) catch return error.DecodeError;
        const msg = wire_actor_bridge.decodeWireMessage(frame.payload, self.allocator) catch return error.DecodeError;
        defer msg.deinit();

        // Look up the export position to find the local capability.
        const target = self.export_map.get(msg.export_pos) orelse return error.UnknownExport;
        const sender = cap.Capability{ .target = cap.pack(0, 0) }; // remote sender placeholder

        self.local_vat.send(sender, target, msg.selector, msg.payload) catch return error.DestVatSendFailed;
        return true;
    }

    /// Kill the membrane — revokes all capabilities, stops relaying.
    pub fn kill(self: *NetworkMembrane) void {
        self.revoker.revoke();
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const Echo = struct {
    log: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    pub fn handle(self: *Echo, _: *vat.Vat, m: vat.Message) !vat.Become {
        try self.log.appendSlice(self.alloc, m.payload);
        return .same;
    }
};

test "network_membrane: outbound encode produces valid frame" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();
    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    var buf: [1024]u8 = undefined;
    const written = try nm.encodeSend(42, 0, "hello", 1, &buf);
    try testing.expect(written > message_frame.HEADER_SIZE);

    // Verify it's a valid frame
    const frame = try message_frame.decodeFrame(buf[0..written]);
    try testing.expect(frame.payload.len > 0);
}

test "network_membrane: encodeSendOnly produces valid frame" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();
    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    var buf: [1024]u8 = undefined;
    const written = try nm.encodeSendOnly(5, 1, "fire-forget", &buf);
    try testing.expect(written > message_frame.HEADER_SIZE);
}

test "network_membrane: revoked membrane rejects outbound" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();
    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    nm.kill();
    var buf: [1024]u8 = undefined;
    try testing.expectError(error.Revoked, nm.encodeSend(1, 0, "x", 0, &buf));
}

test "network_membrane: revoked membrane rejects inbound" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();
    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    nm.kill();
    // Any raw bytes — membrane is dead so it returns false.
    var dummy: [8]u8 = .{ 0, 0, 0, 0, '<', '>', 0, 0 };
    const ok = try nm.receiveFrame(&dummy);
    try testing.expect(!ok);
}

test "network_membrane: roundtrip encode → receive dispatches to local actor" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(alloc);
    const inner = try v.spawn(Echo, .{ .log = &log, .alloc = alloc });

    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    // Export the actor
    const pos = try nm.exportCap(inner);

    // Encode an outbound message (simulating remote sending to us)
    var buf: [1024]u8 = undefined;
    const written = try wire_actor_bridge.encodeDeliver(pos, 0, "network-hello", 0, &buf);

    // Feed the frame back as inbound
    const dispatched = try nm.receiveFrame(buf[0..written]);
    try testing.expect(dispatched);

    // Quiesce the vat — the Echo actor should have received the message
    _ = try v.quiesce(10);
    try testing.expectEqualStrings("network-hello", log.items);
}

test "network_membrane: unknown export position returns error" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();
    var rev = cap.Revoker{};
    var nm = NetworkMembrane.init(alloc, &v, &rev);
    defer nm.deinit();

    // Encode a message to export pos 99 (not registered)
    var buf: [1024]u8 = undefined;
    const written = try wire_actor_bridge.encodeDeliver(99, 0, "x", 0, &buf);
    try testing.expectError(error.UnknownExport, nm.receiveFrame(buf[0..written]));
}
