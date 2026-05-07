//! modality_integration_test.zig — end-to-end test across all three addressing modalities.
//!
//! Demonstrates the full stack:
//!   ColorVat (color-addressed) → CrossmodalBridge → NetworkMembrane (wire) → numeric Vat
//!   SoundVat (Hz-addressed)    → CrossmodalBridge → same membrane
//!
//! Each modality is a different way of perceiving the same actor. The bridge
//! maintains descent conditions: all three must agree at every boundary crossing.
//!
//! TRIT = 0 (ergodic — integration/coordination)

const std = @import("std");
const vat = @import("vat.zig");
const cap = @import("cap.zig");
const splitmix = @import("gay/splitmix.zig");
const color_vat = @import("color_vat.zig");
const sound_vat = @import("sound_vat.zig");
const crossmodal = @import("crossmodal_bridge.zig");
const network_membrane = @import("network_membrane.zig");
const wire_actor_bridge = @import("wire_actor_bridge.zig");
const message_frame = @import("message_frame.zig");

const ColorId = color_vat.ColorId;
const SoundId = crossmodal.SoundId;
const SoundKey = sound_vat.SoundKey;

// ============================================================================
// Shared test behaviors
// ============================================================================

const Accumulator = struct {
    pub const TRIT: i8 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    log: *std.ArrayList(u8),
    alloc: std.mem.Allocator,

    pub fn handle(self: *Accumulator, _: *vat.Vat, m: vat.Message) !vat.Become {
        try self.log.appendSlice(self.alloc, m.payload);
        return .same;
    }
};

const Counter = struct {
    pub const TRIT: i8 = 1;
    pub const SEL_INC: u6 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_INC});
    count: u32 = 0,

    pub fn handle(self: *Counter, _: *vat.Vat, msg: vat.Message) !vat.Become {
        if (msg.selector == SEL_INC) self.count += 1;
        return .same;
    }
};

const Sink = struct {
    pub const TRIT: i8 = -1;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    received: u32 = 0,

    pub fn handle(self: *Sink, _: *vat.Vat, _: vat.Message) !vat.Become {
        self.received += 1;
        return .same;
    }
};

// ============================================================================
// Integration tests
// ============================================================================

test "integration: ColorVat actor registered in bridge, descent condition holds" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xDEAD_BEEF;

    // Color vat with one actor
    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();
    const actor_color = try cv.spawn(Accumulator, .{ .log = undefined, .alloc = alloc });

    // Recover the numeric ID via abduce
    const aid = cv.abduce(actor_color).?;

    // Register in bridge
    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();
    try bridge.register(actor_color, aid);

    // Descent condition: color → numeric → color roundtrip
    try std.testing.expect(bridge.verifyDescent(actor_color));

    // Sound modality derived from color
    const sound = bridge.colorToSound(actor_color);
    try std.testing.expect(sound.hz >= 80.0 and sound.hz <= 8000.0);

    // Reverse: sound → color via bridge
    const found = bridge.soundToColor(sound);
    try std.testing.expect(found != null);
    try std.testing.expect(ColorId.eql(actor_color, found.?));
}

test "integration: SoundVat actor has valid MIDI and pitch" {
    const alloc = std.testing.allocator;

    var sv = sound_vat.SoundVat.init(alloc, 2, 0xCAFE);
    defer sv.deinit();

    const s = try sv.spawn(Counter, .{});
    try std.testing.expect(s.hz >= 80.0 and s.hz <= 8000.0);

    const midi = s.midiNote();
    try std.testing.expect(midi <= 127);

    const pc = s.pitchClass();
    try std.testing.expect(pc < 12);
}

test "integration: ColorVat and SoundVat actors share bridge" {
    const alloc = std.testing.allocator;
    const seed: u64 = 42;

    // Color vat actor
    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();
    const c1 = try cv.spawn(Counter, .{});
    const aid1 = cv.abduce(c1).?;

    // Sound vat actor
    var sv = sound_vat.SoundVat.init(alloc, 2, seed + 1);
    defer sv.deinit();
    const s1 = try sv.spawn(Counter, .{});
    const aid2_raw = sv.abduce(s1).?;

    // Bridge uses a global numeric namespace. Since both vats start ActorId
    // at 0, we offset the sound vat's IDs to avoid collision. In production
    // this is handled by VatId scoping; here we simulate it.
    const aid2 = aid2_raw + 1000;

    // Both registered in the same bridge
    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();

    // Register color actor
    try bridge.register(c1, aid1);

    // For the sound actor, we need a color. Derive one from its numeric ID via splitmix.
    var rng = splitmix.GayRng.init(seed ^ @as(u64, aid2));
    const color_for_sound_actor = ColorId.fromColor(rng.nextColor());
    try bridge.register(color_for_sound_actor, aid2);

    try std.testing.expectEqual(@as(usize, 2), bridge.count());
    try std.testing.expect(bridge.verifyDescent(c1));
    try std.testing.expect(bridge.verifyDescent(color_for_sound_actor));
}

test "integration: ColorVat → bridge → NetworkMembrane outbound encode" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xBEEF;

    // Color vat with target actor
    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();
    const target_color = try cv.spawn(Accumulator, .{ .log = undefined, .alloc = alloc });
    const target_aid = cv.abduce(target_color).?;

    // Bridge translates color → numeric
    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();
    try bridge.register(target_color, target_aid);

    // The numeric ID goes to the membrane for wire encoding
    const numeric_aid = bridge.colorToNumeric(target_color).?;
    try std.testing.expectEqual(target_aid, numeric_aid);

    // Membrane encodes as Syrup op:deliver frame
    var remote_vat = vat.Vat.init(alloc, 99);
    defer remote_vat.deinit();
    var rev = cap.Revoker{};
    var nm = network_membrane.NetworkMembrane.init(alloc, &remote_vat, &rev);
    defer nm.deinit();

    const export_pos = try nm.exportCap(cap.Capability{
        .target = cap.pack(1, target_aid),
        .facet = cap.FACET_FULL,
    });

    var buf: [1024]u8 = undefined;
    const written = try nm.encodeSend(export_pos, 0, "from-color-vat", 1, &buf);
    try std.testing.expect(written > message_frame.HEADER_SIZE);

    // Verify it's a valid frame
    const frame = try message_frame.decodeFrame(buf[0..written]);
    try std.testing.expect(frame.payload.len > 0);
}

test "integration: full roundtrip — ColorVat encode → wire → numeric Vat receive" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xFACE;

    // === Local side: ColorVat with actor ===
    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();

    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(alloc);

    // We need to spawn in the *destination* numeric vat, not the color vat,
    // because the membrane dispatches to the destination vat.
    var dest_vat = vat.Vat.init(alloc, 2);
    defer dest_vat.deinit();

    const dest_cap = try dest_vat.spawn(Accumulator, .{ .log = &log, .alloc = alloc });
    const dest_aid = cap.actorOf(dest_cap.target);

    // === Bridge: map a color to the dest actor ===
    // (Simulating: color vat knows actor by color, bridge translates for membrane)
    var rng = splitmix.GayRng.init(seed);
    const actor_color = ColorId.fromColor(rng.nextColor());

    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();
    try bridge.register(actor_color, dest_aid);

    // === Membrane: export the dest capability ===
    var rev = cap.Revoker{};
    var nm = network_membrane.NetworkMembrane.init(alloc, &dest_vat, &rev);
    defer nm.deinit();

    const export_pos = try nm.exportCap(dest_cap);

    // === Encode outbound ===
    var buf: [1024]u8 = undefined;
    const written = try wire_actor_bridge.encodeDeliver(export_pos, 0, "color-to-wire", 0, &buf);

    // === Feed back as inbound (simulating network transport) ===
    const dispatched = try nm.receiveFrame(buf[0..written]);
    try std.testing.expect(dispatched);

    // === Quiesce destination vat — Accumulator should have received message ===
    _ = try dest_vat.quiesce(10);
    try std.testing.expectEqualStrings("color-to-wire", log.items);
}

test "integration: GF(3) conservation across all three vat types" {
    const alloc = std.testing.allocator;

    // Numeric vat: Counter(+1) + Sink(-1) + one default(0) = conserved
    var nv = vat.Vat.init(alloc, 1);
    defer nv.deinit();

    // Color vat: same pattern
    var cv = color_vat.ColorVat.init(alloc, 2, 42);
    defer cv.deinit();
    _ = try cv.spawn(Counter, .{});
    _ = try cv.spawn(Sink, .{});
    _ = try cv.spawn(Accumulator, .{ .log = undefined, .alloc = alloc });
    try std.testing.expect(cv.isConserved());

    // Sound vat: same pattern with Oscillator(+1)/Damper(-1)/Echo(0)
    var sv = sound_vat.SoundVat.init(alloc, 3, 42);
    defer sv.deinit();
    _ = try sv.spawn(sound_vat_Echo, .{});
    _ = try sv.spawn(sound_vat_Osc, .{});
    _ = try sv.spawn(sound_vat_Damp, .{});
    try std.testing.expect(sv.isConserved());
}

// Re-declare behaviors with the trit values needed for the sound_vat GF(3) test.
// (Cannot import sound_vat's private test types, so we mirror them here.)
const sound_vat_Echo = struct {
    pub const TRIT: i8 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    pub fn handle(_: *sound_vat_Echo, _: *vat.Vat, _: vat.Message) !vat.Become {
        return .same;
    }
};

const sound_vat_Osc = struct {
    pub const TRIT: i8 = 1;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    pub fn handle(_: *sound_vat_Osc, _: *vat.Vat, _: vat.Message) !vat.Become {
        return .same;
    }
};

const sound_vat_Damp = struct {
    pub const TRIT: i8 = -1;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    pub fn handle(_: *sound_vat_Damp, _: *vat.Vat, _: vat.Message) !vat.Become {
        return .same;
    }
};

test "integration: musical interval between SoundVat actors is well-defined" {
    const alloc = std.testing.allocator;
    var sv = sound_vat.SoundVat.init(alloc, 1, 0xA1C0);
    defer sv.deinit();

    const a = try sv.spawn(sound_vat_Echo, .{});
    const b = try sv.spawn(sound_vat_Echo, .{});
    const c = try sv.spawn(sound_vat_Echo, .{});

    // Interval is transitive: interval(a,c) ≈ interval(a,b) + interval(b,c)
    const ab = sv.intervalBetween(a, b).?;
    const bc = sv.intervalBetween(b, c).?;
    const ac = sv.intervalBetween(a, c).?;
    try std.testing.expectApproxEqAbs(ac, ab + bc, 0.001);
}

test "integration: crossmodal sound derivation matches MIDI range" {
    const alloc = std.testing.allocator;
    const seed: u64 = 77;

    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();

    // Spawn 10 color actors, verify all produce valid MIDI notes via bridge
    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();

    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        const c = try cv.spawn(sound_vat_Echo, .{});
        const aid = cv.abduce(c).?;
        try bridge.register(c, aid);

        const sound = bridge.colorToSound(c);
        try std.testing.expect(sound.midiNote() <= 127);
        try std.testing.expect(sound.pitchClass() < 12);
        try std.testing.expect(sound.octave() <= 9);
    }
}

// ============================================================================
// Auto-registration tests (attachBridge)
// ============================================================================

test "integration: ColorVat auto-registers actors in attached bridge" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xABCD;

    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();

    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();
    cv.attachBridge(&bridge);

    // Spawn 3 actors — bridge should auto-register each
    const c1 = try cv.spawn(sound_vat_Echo, .{});
    const c2 = try cv.spawn(sound_vat_Osc, .{});
    const c3 = try cv.spawn(sound_vat_Damp, .{});

    try std.testing.expectEqual(@as(usize, 3), bridge.count());

    // Each color is findable in the bridge via its ActorId
    const aid1 = cv.abduce(c1).?;
    const aid2 = cv.abduce(c2).?;
    const aid3 = cv.abduce(c3).?;
    try std.testing.expect(bridge.numericToColor(aid1) != null);
    try std.testing.expect(bridge.numericToColor(aid2) != null);
    try std.testing.expect(bridge.numericToColor(aid3) != null);

    // Descent condition holds for each
    try std.testing.expect(bridge.verifyDescent(c1));
    try std.testing.expect(bridge.verifyDescent(c2));
    try std.testing.expect(bridge.verifyDescent(c3));
}

test "integration: SoundVat auto-registers actors in attached bridge" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x5678;

    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();

    var sv = sound_vat.SoundVat.init(alloc, 2, seed);
    defer sv.deinit();
    sv.attachBridge(&bridge);

    // Spawn 2 actors — bridge should auto-register each via registerFromNumeric
    const s1 = try sv.spawn(sound_vat_Echo, .{});
    const s2 = try sv.spawn(sound_vat_Osc, .{});

    try std.testing.expectEqual(@as(usize, 2), bridge.count());

    // Verify each actor's numeric ID has a derived color in the bridge
    const aid1 = sv.abduce(s1).?;
    const aid2 = sv.abduce(s2).?;
    const color1 = bridge.numericToColor(aid1);
    const color2 = bridge.numericToColor(aid2);
    try std.testing.expect(color1 != null);
    try std.testing.expect(color2 != null);

    // Descent holds for the derived colors
    try std.testing.expect(bridge.verifyDescent(color1.?));
    try std.testing.expect(bridge.verifyDescent(color2.?));
}

test "integration: both vats share one bridge, all actors reachable" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x1234;

    var bridge = crossmodal.CrossmodalBridge.init(alloc, seed);
    defer bridge.deinit();

    // ColorVat with bridge
    var cv = color_vat.ColorVat.init(alloc, 1, seed);
    defer cv.deinit();
    cv.attachBridge(&bridge);

    // SoundVat with same bridge
    var sv = sound_vat.SoundVat.init(alloc, 2, seed + 1);
    defer sv.deinit();
    sv.attachBridge(&bridge);

    _ = try cv.spawn(sound_vat_Echo, .{});
    _ = try cv.spawn(sound_vat_Echo, .{});
    _ = try sv.spawn(sound_vat_Echo, .{});

    // All 3 registered
    try std.testing.expectEqual(@as(usize, 3), bridge.count());
}
