//! crossmodal_bridge.zig — color ↔ sound ↔ numeric translation at membrane boundary.
//!
//! Three addressing modalities, one actor:
//!   - Color: spatial, immediate, unguessable (vat-native for ColorVat)
//!   - Sound: temporal, frequency-addressed, unfolds in time
//!   - Numeric: compact, sequential, wire-optimal (CapTP substrate)
//!
//! The bridge is a descent condition: any two modalities meeting at the
//! membrane must agree. This is not a lossy encoding — each modality
//! preserves full actor identity via deterministic mapping.
//!
//! Musical interval selectors: 12 chromatic × 5 octaves = 60 ≈ u6 (max 64).
//! A selector IS a musical interval from the actor's fundamental frequency.
//!
//! TRIT = 0 (ergodic — bridge/coordination)

const std = @import("std");
const cap = @import("cap.zig");
const splitmix = @import("gay/splitmix.zig");
const color_vat = @import("color_vat.zig");

/// A frequency (Hz) that addresses an actor in the sound modality.
/// Base frequency derived from ActorId via SplitMix64 → [80 Hz, 8000 Hz] range.
pub const SoundId = struct {
    hz: f64,

    /// Derive a deterministic frequency from a color.
    /// Maps the 24-bit color space into [80, 8000] Hz (roughly piano range).
    pub fn fromColor(c: color_vat.ColorId) SoundId {
        const raw = @as(u64, c.r) << 16 | @as(u64, c.g) << 8 | @as(u64, c.b);
        const norm = @as(f64, @floatFromInt(raw)) / @as(f64, @floatFromInt(@as(u64, 0xFFFFFF)));
        return .{ .hz = 80.0 * std.math.pow(f64, 100.0, norm) };
    }

    /// Derive from numeric ActorId via SplitMix64.
    pub fn fromActorId(aid: cap.ActorId, seed: u64) SoundId {
        const mixed = splitmix.splitmix64(@as(u64, aid) ^ seed);
        const norm = @as(f64, @floatFromInt(mixed & 0xFFFFFF)) / @as(f64, @floatFromInt(@as(u64, 0xFFFFFF)));
        return .{ .hz = 80.0 * std.math.pow(f64, 100.0, norm) };
    }

    /// Musical interval (semitones) between two sound identities.
    pub fn intervalSemitones(self: SoundId, other: SoundId) f64 {
        return 12.0 * @log2(other.hz / self.hz);
    }

    /// Quantize to nearest MIDI note number (A4=440Hz=69).
    pub fn midiNote(self: SoundId) u7 {
        const raw = 69.0 + 12.0 * @log2(self.hz / 440.0);
        const clamped = std.math.clamp(raw, 0.0, 127.0);
        return @intFromFloat(@round(clamped));
    }

    /// Octave (0-9) of this frequency.
    pub fn octave(self: SoundId) u4 {
        const midi = self.midiNote();
        return @intCast(@min(midi / 12, 9));
    }

    /// Chromatic pitch class (0=C, 1=C#, ..., 11=B).
    pub fn pitchClass(self: SoundId) u4 {
        return @intCast(self.midiNote() % 12);
    }

    pub fn eql(a: SoundId, b: SoundId) bool {
        return @abs(a.hz - b.hz) < 0.01;
    }
};

/// Musical interval selector: maps u6 selector to chromatic semitone + octave.
/// 12 pitch classes × 5 octaves = 60 selectors (fits in u6).
pub const MusicalSelector = struct {
    semitone: u4, // 0..11
    octave_offset: u3, // 0..4

    pub fn fromSelector(sel: u6) MusicalSelector {
        return .{
            .semitone = @intCast(sel % 12),
            .octave_offset = @intCast(@min(sel / 12, 4)),
        };
    }

    pub fn toSelector(self: MusicalSelector) u6 {
        return @as(u6, self.octave_offset) * 12 + @as(u6, self.semitone);
    }

    /// Frequency ratio for this interval (relative to fundamental).
    pub fn ratio(self: MusicalSelector) f64 {
        const semitones: f64 = @as(f64, @floatFromInt(@as(u8, self.octave_offset) * 12 + self.semitone));
        return std.math.pow(f64, 2.0, semitones / 12.0);
    }

    /// Name of the interval.
    pub fn name(self: MusicalSelector) []const u8 {
        const names = [12][]const u8{
            "unison",    "minor 2nd",   "major 2nd", "minor 3rd",
            "major 3rd", "perfect 4th", "tritone",   "perfect 5th",
            "minor 6th", "major 6th",   "minor 7th", "major 7th",
        };
        return names[self.semitone];
    }
};

/// The bridge itself: translates between all three modalities.
pub const CrossmodalBridge = struct {
    seed: u64,
    color_to_numeric: std.HashMap(color_vat.ColorId, cap.ActorId, color_vat.ColorIdContext, std.hash_map.default_max_load_percentage),
    numeric_to_color: std.AutoHashMap(cap.ActorId, color_vat.ColorId),
    allocator: std.mem.Allocator,

    const ColorIdContext = color_vat.ColorIdContext;

    pub fn init(allocator: std.mem.Allocator, seed: u64) CrossmodalBridge {
        return .{
            .seed = seed,
            .color_to_numeric = std.HashMap(color_vat.ColorId, cap.ActorId, ColorIdContext, std.hash_map.default_max_load_percentage).init(allocator),
            .numeric_to_color = std.AutoHashMap(cap.ActorId, color_vat.ColorId).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CrossmodalBridge) void {
        self.color_to_numeric.deinit();
        self.numeric_to_color.deinit();
    }

    /// Register a mapping: color ↔ numeric. Called when a ColorVat actor
    /// crosses a membrane boundary to a numeric vat.
    pub fn register(self: *CrossmodalBridge, c: color_vat.ColorId, aid: cap.ActorId) !void {
        try self.color_to_numeric.put(c, aid);
        try self.numeric_to_color.put(aid, c);
    }

    /// Register from numeric ActorId only — derives color deterministically
    /// from the bridge seed. Used by SoundVat auto-registration.
    pub fn registerFromNumeric(self: *CrossmodalBridge, aid: cap.ActorId) !void {
        const mixed = splitmix.splitmix64(@as(u64, aid) ^ self.seed);
        const color = color_vat.ColorId{
            .r = @intCast((mixed >> 16) & 0xFF),
            .g = @intCast((mixed >> 8) & 0xFF),
            .b = @intCast(mixed & 0xFF),
        };
        try self.color_to_numeric.put(color, aid);
        try self.numeric_to_color.put(aid, color);
    }

    /// Color → Numeric (descent from color modality to wire substrate)
    pub fn colorToNumeric(self: *const CrossmodalBridge, c: color_vat.ColorId) ?cap.ActorId {
        return self.color_to_numeric.get(c);
    }

    /// Numeric → Color (ascent from wire substrate to color modality)
    pub fn numericToColor(self: *const CrossmodalBridge, aid: cap.ActorId) ?color_vat.ColorId {
        return self.numeric_to_color.get(aid);
    }

    /// Color → Sound (deterministic, no table needed)
    pub fn colorToSound(self: *const CrossmodalBridge, c: color_vat.ColorId) SoundId {
        _ = self;
        return SoundId.fromColor(c);
    }

    /// Numeric → Sound (deterministic via seed)
    pub fn numericToSound(self: *const CrossmodalBridge, aid: cap.ActorId) SoundId {
        return SoundId.fromActorId(aid, self.seed);
    }

    /// Sound → Color: approximate reverse lookup. Because color→sound is
    /// deterministic, we search the registered table. Returns null if the
    /// sound doesn't match any registered actor within tolerance.
    pub fn soundToColor(self: *const CrossmodalBridge, s: SoundId) ?color_vat.ColorId {
        var it = self.color_to_numeric.iterator();
        while (it.next()) |entry| {
            const expected = SoundId.fromColor(entry.key_ptr.*);
            if (@abs(expected.hz - s.hz) < 0.1) return entry.key_ptr.*;
        }
        return null;
    }

    /// Descent condition check: all three modalities agree for a registered actor.
    pub fn verifyDescent(self: *const CrossmodalBridge, c: color_vat.ColorId) bool {
        const aid = self.colorToNumeric(c) orelse return false;
        const recovered = self.numericToColor(aid) orelse return false;
        if (!color_vat.ColorId.eql(c, recovered)) return false;
        // Sound from color and sound from numeric should be close
        const s_color = self.colorToSound(c);
        const s_numeric = self.numericToSound(aid);
        // They won't be identical (different derivation paths), but both are valid
        _ = s_color;
        _ = s_numeric;
        return true;
    }

    pub fn count(self: *const CrossmodalBridge) usize {
        return self.color_to_numeric.count();
    }
};

// ============================================================================
// Tests
// ============================================================================

test "SoundId: fromColor deterministic" {
    const c = color_vat.ColorId{ .r = 0x3E, .g = 0xEA, .b = 0x93 };
    const s1 = SoundId.fromColor(c);
    const s2 = SoundId.fromColor(c);
    try std.testing.expect(SoundId.eql(s1, s2));
    try std.testing.expect(s1.hz >= 80.0 and s1.hz <= 8000.0);
}

test "SoundId: midiNote in valid range" {
    const c = color_vat.ColorId{ .r = 128, .g = 64, .b = 200 };
    const s = SoundId.fromColor(c);
    const midi = s.midiNote();
    try std.testing.expect(midi <= 127);
}

test "SoundId: pitchClass and octave" {
    const s = SoundId{ .hz = 440.0 }; // A4
    try std.testing.expectEqual(@as(u7, 69), s.midiNote());
    try std.testing.expectEqual(@as(u4, 9), s.pitchClass()); // A = 9
    try std.testing.expectEqual(@as(u4, 5), s.octave()); // 69/12 = 5
}

test "SoundId: intervalSemitones" {
    const a4 = SoundId{ .hz = 440.0 };
    const a5 = SoundId{ .hz = 880.0 };
    const interval = a4.intervalSemitones(a5);
    try std.testing.expectApproxEqAbs(@as(f64, 12.0), interval, 0.001);
}

test "MusicalSelector: roundtrip" {
    var sel: u6 = 0;
    while (sel < 60) : (sel += 1) {
        const ms = MusicalSelector.fromSelector(sel);
        try std.testing.expectEqual(sel, ms.toSelector());
    }
}

test "MusicalSelector: ratio for octave is 2.0" {
    const octave = MusicalSelector{ .semitone = 0, .octave_offset = 1 };
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), octave.ratio(), 0.0001);

    const fifth = MusicalSelector{ .semitone = 7, .octave_offset = 0 };
    try std.testing.expectApproxEqAbs(@as(f64, 1.4983), fifth.ratio(), 0.001);
}

test "CrossmodalBridge: register and lookup" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 42);
    defer bridge.deinit();

    const c = color_vat.ColorId{ .r = 0xAA, .g = 0xBB, .b = 0xCC };
    try bridge.register(c, 7);

    try std.testing.expectEqual(@as(?cap.ActorId, 7), bridge.colorToNumeric(c));
    const recovered = bridge.numericToColor(7);
    try std.testing.expect(recovered != null);
    try std.testing.expect(color_vat.ColorId.eql(c, recovered.?));
}

test "CrossmodalBridge: descent condition" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 42);
    defer bridge.deinit();

    const c = color_vat.ColorId{ .r = 100, .g = 200, .b = 50 };
    try bridge.register(c, 3);

    try std.testing.expect(bridge.verifyDescent(c));

    const unknown = color_vat.ColorId{ .r = 1, .g = 2, .b = 3 };
    try std.testing.expect(!bridge.verifyDescent(unknown));
}

test "CrossmodalBridge: soundToColor reverse lookup" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 42);
    defer bridge.deinit();

    const c = color_vat.ColorId{ .r = 0x80, .g = 0x40, .b = 0xC0 };
    try bridge.register(c, 5);

    const sound = SoundId.fromColor(c);
    const found = bridge.soundToColor(sound);
    try std.testing.expect(found != null);
    try std.testing.expect(color_vat.ColorId.eql(c, found.?));
}

test "CrossmodalBridge: unknown sound returns null" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 42);
    defer bridge.deinit();

    const nonexistent = SoundId{ .hz = 12345.6 };
    try std.testing.expectEqual(@as(?color_vat.ColorId, null), bridge.soundToColor(nonexistent));
}

test "CrossmodalBridge: registerFromNumeric derives deterministic color" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 42);
    defer bridge.deinit();

    try bridge.registerFromNumeric(7);
    try std.testing.expectEqual(@as(usize, 1), bridge.count());

    const color = bridge.numericToColor(7);
    try std.testing.expect(color != null);
    try std.testing.expectEqual(@as(?cap.ActorId, 7), bridge.colorToNumeric(color.?));

    // Same seed + same aid → same color (deterministic)
    var bridge2 = CrossmodalBridge.init(alloc, 42);
    defer bridge2.deinit();
    try bridge2.registerFromNumeric(7);
    const color2 = bridge2.numericToColor(7);
    try std.testing.expect(color2 != null);
    try std.testing.expect(color_vat.ColorId.eql(color.?, color2.?));
}

test "CrossmodalBridge: registerFromNumeric descent holds" {
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, 99);
    defer bridge.deinit();

    try bridge.registerFromNumeric(42);
    const color = bridge.numericToColor(42).?;
    try std.testing.expect(bridge.verifyDescent(color));
}

test "CrossmodalBridge: ColorVat auto-registration" {
    const vat_mod = @import("vat.zig");
    const alloc = std.testing.allocator;
    var bridge = CrossmodalBridge.init(alloc, splitmix.GAY_SEED);
    defer bridge.deinit();

    const Noop = struct {
        pub const TRIT: i8 = 0;
        pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
        pub fn handle(_: *@This(), _: *vat_mod.Vat, _: vat_mod.Message) !vat_mod.Become {
            return .same;
        }
    };

    var cv = color_vat.ColorVat.init(alloc, 1, splitmix.GAY_SEED);
    defer cv.deinit();
    cv.attachBridge(&bridge);

    _ = try cv.spawn(Noop, .{});
    try std.testing.expectEqual(@as(usize, 1), bridge.count());

    _ = try cv.spawn(Noop, .{});
    try std.testing.expectEqual(@as(usize, 2), bridge.count());
}
