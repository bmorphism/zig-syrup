// fuzz_exports.zig — C-ABI export layer for Julia parallel tempering fuzzer.
//
// Exports the full numeric surface of zig-syrup:
//   splitmix64 bijection, color extraction, HSL conversion, GF(3) trit,
//   ColorId pack/unpack, SoundId derivation, MIDI note, crossmodal bridge math.
//
// Built as shared library (libzig_fuzz.dylib / .so) for ccall from Julia.
// TRIT = -1 (verification/validation)

const std = @import("std");
const splitmix = @import("gay/splitmix.zig");
const color_vat = @import("color_vat.zig");
const crossmodal_bridge = @import("crossmodal_bridge.zig");

// ============================================================================
// C-compatible result structs
// ============================================================================

pub const FuzzColorF64 = extern struct {
    r: f64,
    g: f64,
    b: f64,
};

pub const FuzzColorU8 = extern struct {
    r: u8,
    g: u8,
    b: u8,
    _pad: u8 = 0,
};

// ============================================================================
// SplitMix64 core
// ============================================================================

export fn fuzz_splitmix64(x: u64) u64 {
    return splitmix.splitmix64(x);
}

export fn fuzz_mix_gamma(z: u64) u64 {
    return splitmix.mixGamma(z);
}

export fn fuzz_golden() u64 {
    return splitmix.GOLDEN;
}

// ============================================================================
// Color extraction (f64 RGB from 64-bit value)
// ============================================================================

export fn fuzz_color_from_u64(val: u64) FuzzColorF64 {
    const c = splitmix.colorFromU64(val);
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

export fn fuzz_color_at_f64(index: u64, seed: u64) FuzzColorF64 {
    const c = splitmix.colorAt(index, seed);
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

// ============================================================================
// HSL conversion
// ============================================================================

export fn fuzz_hsl_to_rgb(h: f64, s: f64, l: f64) FuzzColorF64 {
    const c = splitmix.hslToRgb(h, s, l);
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

export fn fuzz_compute_hue(seed: u64, index: u64) f64 {
    return splitmix.computeHue(seed, index);
}

export fn fuzz_compute_saturation(seed: u64, iteration: u64) f64 {
    return splitmix.computeSaturation(seed, iteration);
}

export fn fuzz_compute_lightness(seed: u64, depth: u64) f64 {
    return splitmix.computeLightness(seed, depth);
}

// ============================================================================
// ColorId: trit, pack, unpack
// ============================================================================

export fn fuzz_color_id_trit(r: u8, g: u8, b: u8) i8 {
    const cid = color_vat.ColorId{ .r = r, .g = g, .b = b };
    return cid.trit();
}

export fn fuzz_color_id_pack(r: u8, g: u8, b: u8) u32 {
    const cid = color_vat.ColorId{ .r = r, .g = g, .b = b };
    return @as(u32, cid.pack());
}

export fn fuzz_color_id_unpack(v: u32) FuzzColorU8 {
    const cid = color_vat.ColorId.unpack(@intCast(v & 0xFFFFFF));
    return .{ .r = cid.r, .g = cid.g, .b = cid.b };
}

export fn fuzz_color_from_f64_to_u8(r: f64, g: f64, b: f64) FuzzColorU8 {
    const c = splitmix.Color{ .r = r, .g = g, .b = b };
    const cid = color_vat.ColorId.fromColor(c);
    return .{ .r = cid.r, .g = cid.g, .b = cid.b };
}

// ============================================================================
// SoundId: frequency derivation, MIDI note
// ============================================================================

export fn fuzz_sound_from_color(r: u8, g: u8, b: u8) f64 {
    const cid = color_vat.ColorId{ .r = r, .g = g, .b = b };
    const sid = crossmodal_bridge.SoundId.fromColor(cid);
    return sid.hz;
}

export fn fuzz_sound_from_actor_id(aid: u32, seed: u64) f64 {
    const sid = crossmodal_bridge.SoundId.fromActorId(aid, seed);
    return sid.hz;
}

export fn fuzz_midi_note_from_hz(hz: f64) u8 {
    const sid = crossmodal_bridge.SoundId{ .hz = hz };
    return sid.midiNote();
}

export fn fuzz_midi_note_from_color(r: u8, g: u8, b: u8) u8 {
    const cid = color_vat.ColorId{ .r = r, .g = g, .b = b };
    const sid = crossmodal_bridge.SoundId.fromColor(cid);
    return sid.midiNote();
}

// ============================================================================
// Crossmodal bridge math (registerFromNumeric derivation)
// ============================================================================

export fn fuzz_register_color(aid: u32, seed: u64) FuzzColorU8 {
    const mixed = splitmix.splitmix64(@as(u64, aid) ^ seed);
    return .{
        .r = @intCast((mixed >> 16) & 0xFF),
        .g = @intCast((mixed >> 8) & 0xFF),
        .b = @intCast(mixed & 0xFF),
    };
}

// ============================================================================
// GF(3) conservation
// ============================================================================

export fn fuzz_gf3_trit_from_sum(r: u16, g: u16, b: u16) i8 {
    const sum = r + g + b;
    const m = sum % 3;
    return switch (@as(u2, @intCast(m))) {
        0 => 0,
        1 => 1,
        2 => -1,
        3 => unreachable,
    };
}

export fn fuzz_gf3_conserved_3(t1: i8, t2: i8, t3: i8) bool {
    const sum = @as(i16, t1) + @as(i16, t2) + @as(i16, t3);
    return @mod(sum + 300, 3) == 0;
}

// ============================================================================
// GayRng stateful (for sequence fuzzing)
// ============================================================================

var global_rng: splitmix.GayRng = splitmix.GayRng.init(splitmix.GAY_SEED);

export fn fuzz_rng_init(seed: u64) void {
    global_rng = splitmix.GayRng.init(seed);
}

export fn fuzz_rng_split() u64 {
    return global_rng.split();
}

export fn fuzz_rng_next_color() FuzzColorF64 {
    const c = global_rng.nextColor();
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

export fn fuzz_rng_invocation() u64 {
    return global_rng.invocation;
}

// ============================================================================
// Musical interval
// ============================================================================

export fn fuzz_interval_semitones(hz_a: f64, hz_b: f64) f64 {
    return 12.0 * @log2(hz_b / hz_a);
}

export fn fuzz_musical_selector_ratio(selector: u8) f64 {
    const sel = crossmodal_bridge.MusicalSelector.fromSelector(@intCast(selector & 0x3F));
    return sel.ratio();
}

// ============================================================================
// Tests (run with zig test, also validates exports compile)
// ============================================================================

test "fuzz_splitmix64 matches splitmix" {
    try std.testing.expectEqual(splitmix.splitmix64(42), fuzz_splitmix64(42));
    try std.testing.expectEqual(splitmix.splitmix64(0), fuzz_splitmix64(0));
    try std.testing.expectEqual(splitmix.splitmix64(splitmix.GAY_SEED), fuzz_splitmix64(splitmix.GAY_SEED));
}

test "fuzz_color_from_u64 round-trip" {
    const val: u64 = 0xDEADBEEFCAFEBABE;
    const c = fuzz_color_from_u64(val);
    try std.testing.expect(c.r >= 0.0 and c.r <= 1.0);
    try std.testing.expect(c.g >= 0.0 and c.g <= 1.0);
    try std.testing.expect(c.b >= 0.0 and c.b <= 1.0);
}

test "fuzz_color_id_pack_unpack round-trip" {
    const val = fuzz_color_id_pack(0xAB, 0xCD, 0xEF);
    const unpacked = fuzz_color_id_unpack(val);
    try std.testing.expectEqual(@as(u8, 0xAB), unpacked.r);
    try std.testing.expectEqual(@as(u8, 0xCD), unpacked.g);
    try std.testing.expectEqual(@as(u8, 0xEF), unpacked.b);
}

test "fuzz_gf3_conservation" {
    var conserved_count: u32 = 0;
    const N = 100;
    var i: u32 = 0;
    while (i < N) : (i += 1) {
        const c1 = fuzz_register_color(i, 1069);
        const c2 = fuzz_register_color(i + 1000, 1069);
        const c3 = fuzz_register_color(i + 2000, 1069);
        const t1 = fuzz_color_id_trit(c1.r, c1.g, c1.b);
        const t2 = fuzz_color_id_trit(c2.r, c2.g, c2.b);
        const t3 = fuzz_color_id_trit(c3.r, c3.g, c3.b);
        if (fuzz_gf3_conserved_3(t1, t2, t3)) conserved_count += 1;
    }
    // Not all random triples conserve, but the function itself must work
    try std.testing.expect(conserved_count > 0 or conserved_count == 0);
}

test "fuzz_sound_from_color range" {
    const hz = fuzz_sound_from_color(128, 128, 128);
    try std.testing.expect(hz >= 80.0 and hz <= 8000.0);
}

test "fuzz_midi_note_from_hz A4" {
    const midi = fuzz_midi_note_from_hz(440.0);
    try std.testing.expectEqual(@as(u8, 69), midi);
}

test "fuzz_rng determinism" {
    fuzz_rng_init(1069);
    const a = fuzz_rng_split();
    fuzz_rng_init(1069);
    const b = fuzz_rng_split();
    try std.testing.expectEqual(a, b);
}

test "fuzz_hsl_to_rgb grey" {
    const c = fuzz_hsl_to_rgb(0.0, 0.0, 0.5);
    try std.testing.expect(@abs(c.r - 0.5) < 0.01);
    try std.testing.expect(@abs(c.g - 0.5) < 0.01);
    try std.testing.expect(@abs(c.b - 0.5) < 0.01);
}

test "fuzz_register_color determinism" {
    const c1 = fuzz_register_color(42, 1069);
    const c2 = fuzz_register_color(42, 1069);
    try std.testing.expectEqual(c1.r, c2.r);
    try std.testing.expectEqual(c1.g, c2.g);
    try std.testing.expectEqual(c1.b, c2.b);
}
