//! sound_vat.zig — actors addressed by deterministic frequency, not numeric index.
//!
//! Parallel to ColorVat: the numeric vat's sequential ActorIds are hidden
//! behind Hz-addressed SoundIds derived from SplitMix64. Frequency has no
//! successor function — you cannot increment a frequency to reach an adjacent
//! actor. Unguessability is inherent in the logarithmic mapping.
//!
//! Each spawn advances the RNG, maps the result to [80, 8000] Hz (piano range),
//! and stores the bidirectional SoundId ↔ ActorId mapping.
//!
//! Musical operations are first-class: interval between actors, pitch class,
//! octave, and MIDI note are all O(1) from the SoundId.
//!
//! TRIT = 0 (ergodic — infrastructure/coordination)

const std = @import("std");
const vat = @import("vat.zig");
const cap = @import("cap.zig");
const splitmix = @import("gay/splitmix.zig");
const crossmodal = @import("crossmodal_bridge.zig");

const Allocator = std.mem.Allocator;
const SoundId = crossmodal.SoundId;

/// Quantized SoundId key for HashMap usage. We quantize to centihz (0.01 Hz)
/// to avoid floating-point equality issues while preserving musical precision.
pub const SoundKey = struct {
    centihz: u32, // Hz × 100, so 440.00 Hz → 44000

    pub fn fromSound(s: SoundId) SoundKey {
        const clamped = std.math.clamp(s.hz, 0.0, 42949672.0); // max u32/100
        return .{ .centihz = @intFromFloat(@round(clamped * 100.0)) };
    }

    pub fn toSound(self: SoundKey) SoundId {
        return .{ .hz = @as(f64, @floatFromInt(self.centihz)) / 100.0 };
    }

    pub fn eql(a: SoundKey, b: SoundKey) bool {
        return a.centihz == b.centihz;
    }
};

/// HashMap context for SoundKey
pub const SoundKeyContext = struct {
    pub fn hash(_: SoundKeyContext, key: SoundKey) u64 {
        var h = std.hash.Wyhash.init(0);
        const bytes: [4]u8 = @bitCast(key.centihz);
        h.update(&bytes);
        return h.final();
    }

    pub fn eql(_: SoundKeyContext, a: SoundKey, b: SoundKey) bool {
        return a.centihz == b.centihz;
    }
};

/// A vat where actors are addressed by deterministic frequency.
/// Numbers exist only as internal plumbing; the external API is Hz-only.
pub const SoundVat = struct {
    inner: vat.Vat,
    rng: splitmix.GayRng,
    sound_to_actor: std.HashMap(SoundKey, cap.ActorId, SoundKeyContext, std.hash_map.default_max_load_percentage),
    actor_to_sound: std.AutoHashMap(cap.ActorId, SoundKey),
    bridge: ?*crossmodal.CrossmodalBridge = null,
    spawn_count: u64 = 0,
    trit_sum: i32 = 0,

    pub fn init(allocator: Allocator, vat_id: cap.VatId, seed: u64) SoundVat {
        return .{
            .inner = vat.Vat.init(allocator, vat_id),
            .rng = splitmix.GayRng.init(seed),
            .sound_to_actor = std.HashMap(SoundKey, cap.ActorId, SoundKeyContext, std.hash_map.default_max_load_percentage).init(allocator),
            .actor_to_sound = std.AutoHashMap(cap.ActorId, SoundKey).init(allocator),
        };
    }

    /// Connect a shared CrossmodalBridge for auto-registration on spawn.
    pub fn attachBridge(self: *SoundVat, b: *crossmodal.CrossmodalBridge) void {
        self.bridge = b;
    }

    pub fn deinit(self: *SoundVat) void {
        self.sound_to_actor.deinit();
        self.actor_to_sound.deinit();
        self.inner.deinit();
    }

    /// Spawn an actor, returning its frequency identity.
    pub fn spawn(self: *SoundVat, comptime B: type, init_state: B) !SoundId {
        // Derive Hz from RNG: map u64 → [80, 8000] Hz via log scale
        const raw = self.rng.split();
        const norm = @as(f64, @floatFromInt(raw & 0xFFFFFF)) / @as(f64, @floatFromInt(@as(u64, 0xFFFFFF)));
        const hz = 80.0 * std.math.pow(f64, 100.0, norm);
        const sound = SoundId{ .hz = hz };
        const key = SoundKey.fromSound(sound);

        const capability = try self.inner.spawn(B, init_state);
        const aid = cap.actorOf(capability.target);

        self.sound_to_actor.putNoClobber(key, aid) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.actor_to_sound.putNoClobber(aid, key) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (self.bridge) |b| try b.registerFromNumeric(aid);
        self.spawn_count += 1;
        const beh_trit: i8 = if (@hasDecl(B, "TRIT")) B.TRIT else 0;
        self.trit_sum += @as(i32, beh_trit);
        return sound;
    }

    /// Eventual send — target is a frequency, not a number.
    pub fn send(
        self: *SoundVat,
        sender_sound: SoundId,
        target_sound: SoundId,
        sel: vat.Selector,
        payload: []const u8,
    ) !void {
        const sender_key = SoundKey.fromSound(sender_sound);
        const target_key = SoundKey.fromSound(target_sound);
        const sender_aid = self.sound_to_actor.get(sender_key) orelse return error.UnknownSound;
        const target_aid = self.sound_to_actor.get(target_key) orelse return error.UnknownSound;
        const sender_cap = cap.Capability{
            .target = cap.pack(self.inner.id, sender_aid),
            .facet = cap.FACET_FULL,
        };
        const target_cap = cap.Capability{
            .target = cap.pack(self.inner.id, target_aid),
            .facet = cap.FACET_FULL,
        };
        try self.inner.send(sender_cap, target_cap, sel, payload);
    }

    /// Eventual send with promise return — Hz-addressed pipelining.
    pub fn sendQ(
        self: *SoundVat,
        sender_sound: SoundId,
        target_sound: SoundId,
        sel: vat.Selector,
        payload: []const u8,
    ) !vat.PromiseId {
        const sender_key = SoundKey.fromSound(sender_sound);
        const target_key = SoundKey.fromSound(target_sound);
        const sender_aid = self.sound_to_actor.get(sender_key) orelse return error.UnknownSound;
        const target_aid = self.sound_to_actor.get(target_key) orelse return error.UnknownSound;
        const sender_cap = cap.Capability{
            .target = cap.pack(self.inner.id, sender_aid),
            .facet = cap.FACET_FULL,
        };
        const target_cap = cap.Capability{
            .target = cap.pack(self.inner.id, target_aid),
            .facet = cap.FACET_FULL,
        };
        return self.inner.sendQ(sender_cap, target_cap, sel, payload);
    }

    /// Run turns until quiescence.
    pub fn quiesce(self: *SoundVat, max_turns: u32) !u32 {
        var turns: u32 = 0;
        while (turns < max_turns) {
            const ran = self.inner.turn() catch |e| {
                turns += 1;
                return e;
            };
            if (!ran) break;
            turns += 1;
        }
        return turns;
    }

    /// Abduce: given a frequency, recover the numeric ActorId.
    pub fn abduce(self: *const SoundVat, sound: SoundId) ?cap.ActorId {
        return self.sound_to_actor.get(SoundKey.fromSound(sound));
    }

    /// Reverse: given a numeric ActorId, recover its frequency.
    pub fn soundOf(self: *const SoundVat, aid: cap.ActorId) ?SoundId {
        const key = self.actor_to_sound.get(aid) orelse return null;
        return key.toSound();
    }

    /// Musical interval (semitones) between two actors.
    pub fn intervalBetween(self: *const SoundVat, a: SoundId, b: SoundId) ?f64 {
        // Verify both exist
        if (self.abduce(a) == null) return null;
        if (self.abduce(b) == null) return null;
        return a.intervalSemitones(b);
    }

    /// GF(3) conservation check.
    pub fn isConserved(self: *const SoundVat) bool {
        return @mod(self.trit_sum, 3) == 0;
    }

    pub fn actorCount(self: *const SoundVat) usize {
        return self.sound_to_actor.count();
    }
};

// ============================================================================
// Test behaviors
// ============================================================================

const Echo = struct {
    pub const TRIT: i8 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.FACET_FULL;
    last_payload: [64]u8 = undefined,
    last_len: usize = 0,

    pub fn handle(self: *Echo, _: *vat.Vat, msg: vat.Message) !vat.Become {
        const n = @min(msg.payload.len, 64);
        @memcpy(self.last_payload[0..n], msg.payload[0..n]);
        self.last_len = n;
        return .same;
    }
};

const Oscillator = struct {
    pub const TRIT: i8 = 1;
    pub const SEL_PING: u6 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_PING});
    ping_count: u32 = 0,

    pub fn handle(self: *Oscillator, _: *vat.Vat, msg: vat.Message) !vat.Become {
        if (msg.selector == SEL_PING) self.ping_count += 1;
        return .same;
    }
};

const Damper = struct {
    pub const TRIT: i8 = -1;
    pub const SEL_MUTE: u6 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_MUTE});

    pub fn handle(_: *Damper, _: *vat.Vat, msg: vat.Message) !vat.Become {
        if (msg.selector == SEL_MUTE) return .terminate;
        return .same;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "SoundKey: roundtrip quantization" {
    const s = SoundId{ .hz = 440.0 };
    const key = SoundKey.fromSound(s);
    const recovered = key.toSound();
    try std.testing.expectApproxEqAbs(@as(f64, 440.0), recovered.hz, 0.01);
}

test "SoundKey: eql for same frequency" {
    const a = SoundKey.fromSound(SoundId{ .hz = 261.63 });
    const b = SoundKey.fromSound(SoundId{ .hz = 261.63 });
    try std.testing.expect(SoundKey.eql(a, b));
}

test "SoundVat: spawn returns deterministic frequencies" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, splitmix.GAY_SEED);
    defer sv.deinit();

    const s1 = try sv.spawn(Echo, .{});
    const s2 = try sv.spawn(Echo, .{});

    // Same seed → same first two frequencies
    var sv2 = SoundVat.init(alloc, 2, splitmix.GAY_SEED);
    defer sv2.deinit();

    const s1b = try sv2.spawn(Echo, .{});
    const s2b = try sv2.spawn(Echo, .{});

    try std.testing.expectApproxEqAbs(s1.hz, s1b.hz, 0.01);
    try std.testing.expectApproxEqAbs(s2.hz, s2b.hz, 0.01);
    try std.testing.expect(@abs(s1.hz - s2.hz) > 0.1); // distinct
}

test "SoundVat: frequencies in piano range" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        const s = try sv.spawn(Echo, .{});
        try std.testing.expect(s.hz >= 80.0);
        try std.testing.expect(s.hz <= 8000.0);
    }
}

test "SoundVat: send between Hz-addressed actors" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, splitmix.GAY_SEED);
    defer sv.deinit();

    const echo_sound = try sv.spawn(Echo, .{});
    const sender_sound = try sv.spawn(Echo, .{});

    try sv.send(sender_sound, echo_sound, 0, "ping");
    const turns = try sv.quiesce(10);
    try std.testing.expect(turns >= 1);
}

test "SoundVat: abduce and soundOf reverse lookup" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    const sound = try sv.spawn(Echo, .{});
    const aid = sv.abduce(sound);
    try std.testing.expect(aid != null);

    const recovered = sv.soundOf(aid.?);
    try std.testing.expect(recovered != null);
    try std.testing.expectApproxEqAbs(sound.hz, recovered.?.hz, 0.01);
}

test "SoundVat: unknown sound returns error" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    const known = try sv.spawn(Echo, .{});
    const unknown = SoundId{ .hz = 12345.6 };

    try std.testing.expectError(error.UnknownSound, sv.send(known, unknown, 0, ""));
    try std.testing.expectError(error.UnknownSound, sv.send(unknown, known, 0, ""));
}

test "SoundVat: GF(3) trit conservation" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, splitmix.GAY_SEED);
    defer sv.deinit();

    // Echo(0) + Oscillator(+1) + Damper(-1) = 0
    _ = try sv.spawn(Echo, .{});
    _ = try sv.spawn(Oscillator, .{});
    _ = try sv.spawn(Damper, .{});

    try std.testing.expect(sv.isConserved());
    try std.testing.expectEqual(@as(usize, 3), sv.actorCount());
}

test "SoundVat: intervalBetween two actors" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    const a = try sv.spawn(Echo, .{});
    const b = try sv.spawn(Echo, .{});

    const interval = sv.intervalBetween(a, b);
    try std.testing.expect(interval != null);
    // Interval is defined (non-null) and finite
    try std.testing.expect(!std.math.isNan(interval.?));
    try std.testing.expect(!std.math.isInf(interval.?));
}

test "SoundVat: sendQ returns promise" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    const target = try sv.spawn(Echo, .{});
    const sender = try sv.spawn(Echo, .{});

    const pid = try sv.sendQ(sender, target, 0, "query");
    const state = sv.inner.promiseState(pid);
    try std.testing.expect(state != null);
    try std.testing.expectEqual(vat.PromiseState.pending, state.?);

    _ = try sv.quiesce(10);
}

test "SoundVat: MIDI note from spawned actor" {
    const alloc = std.testing.allocator;
    var sv = SoundVat.init(alloc, 1, 42);
    defer sv.deinit();

    const sound = try sv.spawn(Echo, .{});
    const midi = sound.midiNote();
    try std.testing.expect(midi <= 127);
    // Pitch class is 0..11
    try std.testing.expect(sound.pitchClass() < 12);
}
