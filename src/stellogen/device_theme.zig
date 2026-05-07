//! Device-Seeded Theme — USB identifiers → SplitMix64 → per-phase GoI status bar colors
//!
//! Maps hardware identity (idVendor, idProduct, bcdDevice, serial hash) into
//! deterministic color palettes via Gay.jl's SplitMix64 bijection.
//!
//! Topos structure diffing: constellation state deltas across fusion steps are
//! fingerprinted by structural hash → mapped to diff colors. This gives each
//! topological change (star creation, annihilation, ray migration) a unique
//! deterministic visual signature.
//!
//! Connection to GoI: the EX(σ) = Σ σⁿ execution trace becomes a colored
//! timeline where each σⁿ step gets its diff-color, and the status bar
//! background reflects the current phase via device-seeded palette.

const std = @import("std");
const splitmix = @import("gay_splitmix");
const goi_trace = @import("goi_trace.zig");

const Color = splitmix.Color;
const GayRng = splitmix.GayRng;
const Phase = goi_trace.Phase;
const TraceEvent = goi_trace.TraceEvent;

/// USB device identity — seeds the color derivation
pub const DeviceSeed = struct {
    vendor_id: u16,
    product_id: u16,
    bcd_device: u16 = 0,
    serial_hash: u32 = 0, // FNV-1a of serial string

    /// Combine device fields into a single 64-bit seed.
    /// Layout: [serial_hash:32][bcd:16][product:16] XOR [vendor:16 << 48]
    pub fn toSeed(self: DeviceSeed) u64 {
        const base: u64 = @as(u64, self.serial_hash) << 32 |
            @as(u64, self.bcd_device) << 16 |
            @as(u64, self.product_id);
        return base ^ (@as(u64, self.vendor_id) << 48);
    }

    /// Create from vendor/product pair (most common case)
    pub fn fromVendorProduct(vendor: u16, product: u16) DeviceSeed {
        return .{ .vendor_id = vendor, .product_id = product };
    }

    /// Hash a serial string (UTF-8) via FNV-1a 32-bit
    pub fn hashSerial(serial: []const u8) u32 {
        var h: u32 = 0x811c9dc5; // FNV offset basis
        for (serial) |byte| {
            h ^= byte;
            h *%= 0x01000193; // FNV prime
        }
        return h;
    }
};

/// Per-phase color assignment derived from device seed
pub const PhaseTheme = struct {
    idle: Color,
    loading: Color,
    executing: Color,
    saturated: Color,
    contradiction: Color,
    seed: u64,

    /// Derive 5 phase colors from a device seed using golden-angle HSL spacing
    pub fn fromDeviceSeed(ds: DeviceSeed) PhaseTheme {
        const seed = ds.toSeed();
        return fromSeed(seed);
    }

    pub fn fromSeed(seed: u64) PhaseTheme {
        // Base hue from seed, then 5 colors at golden angle spacing
        const h0 = splitmix.computeHue(seed, 0);
        const h1 = splitmix.computeHue(seed, 1);
        const h2 = splitmix.computeHue(seed, 2);
        const h3 = splitmix.computeHue(seed, 3);
        const h4 = splitmix.computeHue(seed, 4);

        return .{
            .idle = splitmix.hslToRgb(h0, 0.3, 0.4), // muted
            .loading = splitmix.hslToRgb(h1, 0.6, 0.5), // warming
            .executing = splitmix.hslToRgb(h2, 0.9, 0.55), // vivid
            .saturated = splitmix.hslToRgb(h3, 0.7, 0.6), // complete
            .contradiction = splitmix.hslToRgb(h4, 1.0, 0.45), // alert
            .seed = seed,
        };
    }

    /// Look up color for a GoI phase
    pub fn colorForPhase(self: PhaseTheme, phase: Phase) Color {
        return switch (phase) {
            .idle => self.idle,
            .loading => self.loading,
            .executing => self.executing,
            .saturated => self.saturated,
            .contradiction => self.contradiction,
        };
    }

    /// Format phase color as ANSI 24-bit escape: ESC[48;2;R;G;Bm (background)
    pub fn ansiBg(self: PhaseTheme, phase: Phase, buf: []u8) ![]const u8 {
        const c = self.colorForPhase(phase);
        const r: u8 = @intFromFloat(@round(std.math.clamp(c.r, 0.0, 1.0) * 255.0));
        const g: u8 = @intFromFloat(@round(std.math.clamp(c.g, 0.0, 1.0) * 255.0));
        const b: u8 = @intFromFloat(@round(std.math.clamp(c.b, 0.0, 1.0) * 255.0));
        return std.fmt.bufPrint(buf, "\x1b[48;2;{d};{d};{d}m", .{ r, g, b });
    }

    /// ANSI foreground escape
    pub fn ansiFg(self: PhaseTheme, phase: Phase, buf: []u8) ![]const u8 {
        const c = self.colorForPhase(phase);
        const r: u8 = @intFromFloat(@round(std.math.clamp(c.r, 0.0, 1.0) * 255.0));
        const g: u8 = @intFromFloat(@round(std.math.clamp(c.g, 0.0, 1.0) * 255.0));
        const b: u8 = @intFromFloat(@round(std.math.clamp(c.b, 0.0, 1.0) * 255.0));
        return std.fmt.bufPrint(buf, "\x1b[38;2;{d};{d};{d}m", .{ r, g, b });
    }
};

/// Topos structure fingerprint — hashes constellation topology for diff coloring.
///
/// The "topos" here is the category of star-labeled presheaves:
///   Objects = stars (typed by polarity profile)
///   Morphisms = ray connections (fusion candidates)
///
/// A diff between two constellation states captures which objects/morphisms
/// were created, annihilated, or transformed. The fingerprint hashes this
/// structural delta into a color.
pub const ToposDiff = struct {
    stars_before: usize,
    stars_after: usize,
    rays_before: usize,
    rays_after: usize,
    fusions_applied: usize,
    trit_delta: i8,

    /// Structural hash: encodes the shape of the transition
    pub fn fingerprint(self: ToposDiff) u64 {
        var state: u64 = 0;
        state = splitmix.splitmix64(state ^ @as(u64, self.stars_before));
        state = splitmix.splitmix64(state ^ @as(u64, self.stars_after));
        state = splitmix.splitmix64(state ^ @as(u64, self.rays_before));
        state = splitmix.splitmix64(state ^ @as(u64, self.rays_after));
        state = splitmix.splitmix64(state ^ @as(u64, self.fusions_applied));
        state = splitmix.splitmix64(state ^ @as(u64, @as(u8, @bitCast(self.trit_delta))));
        return state;
    }

    /// Map fingerprint to a diff color
    pub fn color(self: ToposDiff) Color {
        return splitmix.colorFromU64(self.fingerprint());
    }

    /// Classify the transition type
    pub fn classify(self: ToposDiff) DiffKind {
        if (self.stars_after < self.stars_before) return .annihilation;
        if (self.stars_after > self.stars_before) return .creation;
        if (self.rays_after < self.rays_before) return .contraction;
        if (self.rays_after > self.rays_before) return .expansion;
        return .identity;
    }
};

/// Transition classification (morphism type in the topos)
pub const DiffKind = enum {
    identity, // No structural change
    annihilation, // Stars removed (nilpotency step)
    creation, // Stars split/produced
    contraction, // Rays consumed (interaction)
    expansion, // Rays produced (substitution growth)
};

/// Themed status line — wraps StatusLine with device-seeded colors and diff tracking
pub const ThemedStatusLine = struct {
    status: goi_trace.StatusLine = .{},
    theme: PhaseTheme,
    diffs: [64]ToposDiff = undefined,
    diff_count: usize = 0,
    prev_stars: usize = 0,
    prev_rays: usize = 0,

    pub fn init(theme: PhaseTheme) ThemedStatusLine {
        return .{ .theme = theme };
    }

    /// Process a trace event: update status + record topos diff
    pub fn update(self: *ThemedStatusLine, event: TraceEvent) void {
        switch (event) {
            .start => |s| {
                self.prev_stars = s.n_states + s.n_actions;
                self.prev_rays = s.total_rays;
                self.diff_count = 0;
            },
            .fusion_performed => |f| {
                if (self.diff_count < 64) {
                    const cur_rays = if (self.prev_rays >= f.rays_consumed)
                        self.prev_rays - f.rays_consumed + f.rays_produced
                    else
                        f.rays_produced;
                    self.diffs[self.diff_count] = .{
                        .stars_before = self.prev_stars,
                        .stars_after = self.prev_stars, // fusion merges 2→1, net -1
                        .rays_before = self.prev_rays,
                        .rays_after = cur_rays,
                        .fusions_applied = f.step,
                        .trit_delta = f.trit_delta,
                    };
                    self.diff_count += 1;
                    self.prev_rays = cur_rays;
                }
            },
            .sweep_complete => |s| {
                self.prev_stars = s.remaining_states + s.remaining_actions;
            },
            else => {},
        }
        self.status.update(event);
    }

    /// Current phase color
    pub fn phaseColor(self: ThemedStatusLine) Color {
        return self.theme.colorForPhase(self.status.phase);
    }

    /// Get diff color for a specific fusion step
    pub fn diffColor(self: ThemedStatusLine, step: usize) ?Color {
        if (step >= self.diff_count) return null;
        return self.diffs[step].color();
    }

    /// Format themed status line with hex color tags:
    /// [#RRGGBB ████████████........] phase step=N fusions=M
    pub fn format(self: *ThemedStatusLine, buf: []u8) ![]const u8 {
        const phase_hex = self.phaseColor().toHex();

        const bar_width: usize = 20;
        const filled = @as(usize, @intFromFloat(self.status.progress() * @as(f64, @floatFromInt(bar_width))));

        var bar: [20]u8 = undefined;
        for (0..bar_width) |i| {
            bar[i] = if (i < filled) '#' else '.';
        }

        const phase_str = switch (self.status.phase) {
            .idle => "idle",
            .loading => "loading",
            .executing => "fusing",
            .saturated => "done",
            .contradiction => "ERROR",
        };

        return std.fmt.bufPrint(buf, "[{s} {s}] {s} step={d} fusions={d} diffs={d}{s}", .{
            &phase_hex,
            bar[0..bar_width],
            phase_str,
            self.status.step,
            self.status.total_fusions,
            self.diff_count,
            if (self.status.has_ok) " OK" else "",
        });
    }
};

// ============================================================================
// Well-known device seeds
// ============================================================================

/// Ledger Nano (idVendor=0x2c97 = 11415)
pub const LEDGER_SEED = DeviceSeed.fromVendorProduct(0x2c97, 0x0001);
/// YubiKey (idVendor=0x1050)
pub const YUBIKEY_SEED = DeviceSeed.fromVendorProduct(0x1050, 0x0407);
/// Arduino (idVendor=0x2341)
pub const ARDUINO_SEED = DeviceSeed.fromVendorProduct(0x2341, 0x0043);

// ============================================================================
// Tests
// ============================================================================

test "DeviceSeed toSeed deterministic" {
    const ds = DeviceSeed.fromVendorProduct(0x2c97, 0x0001);
    const s1 = ds.toSeed();
    const s2 = ds.toSeed();
    try std.testing.expectEqual(s1, s2);
    try std.testing.expect(s1 != 0);
}

test "DeviceSeed different devices different seeds" {
    const ledger = LEDGER_SEED.toSeed();
    const yubi = YUBIKEY_SEED.toSeed();
    const arduino = ARDUINO_SEED.toSeed();
    try std.testing.expect(ledger != yubi);
    try std.testing.expect(yubi != arduino);
    try std.testing.expect(ledger != arduino);
}

test "DeviceSeed serial hash" {
    const h1 = DeviceSeed.hashSerial("ABC123");
    const h2 = DeviceSeed.hashSerial("ABC123");
    const h3 = DeviceSeed.hashSerial("DEF456");
    try std.testing.expectEqual(h1, h2);
    try std.testing.expect(h1 != h3);
}

test "DeviceSeed with serial changes seed" {
    var ds1 = DeviceSeed.fromVendorProduct(0x2c97, 0x0001);
    ds1.serial_hash = DeviceSeed.hashSerial("serial-A");
    var ds2 = DeviceSeed.fromVendorProduct(0x2c97, 0x0001);
    ds2.serial_hash = DeviceSeed.hashSerial("serial-B");
    try std.testing.expect(ds1.toSeed() != ds2.toSeed());
}

test "PhaseTheme from Ledger device" {
    const theme = PhaseTheme.fromDeviceSeed(LEDGER_SEED);
    // All phase colors must be valid [0,1]
    inline for (.{ theme.idle, theme.loading, theme.executing, theme.saturated, theme.contradiction }) |c| {
        try std.testing.expect(c.r >= 0.0 and c.r <= 1.0);
        try std.testing.expect(c.g >= 0.0 and c.g <= 1.0);
        try std.testing.expect(c.b >= 0.0 and c.b <= 1.0);
    }
    // Phases must be distinct
    try std.testing.expect(!Color.eql(theme.idle, theme.executing));
    try std.testing.expect(!Color.eql(theme.executing, theme.saturated));
}

test "PhaseTheme deterministic" {
    const t1 = PhaseTheme.fromDeviceSeed(LEDGER_SEED);
    const t2 = PhaseTheme.fromDeviceSeed(LEDGER_SEED);
    try std.testing.expect(Color.eql(t1.idle, t2.idle));
    try std.testing.expect(Color.eql(t1.executing, t2.executing));
    try std.testing.expect(Color.eql(t1.saturated, t2.saturated));
}

test "PhaseTheme colorForPhase" {
    const theme = PhaseTheme.fromSeed(42);
    try std.testing.expect(Color.eql(theme.idle, theme.colorForPhase(.idle)));
    try std.testing.expect(Color.eql(theme.contradiction, theme.colorForPhase(.contradiction)));
}

test "PhaseTheme ANSI bg escape" {
    const theme = PhaseTheme.fromSeed(42);
    var buf: [64]u8 = undefined;
    const esc = try theme.ansiBg(.executing, &buf);
    try std.testing.expect(std.mem.startsWith(u8, esc, "\x1b[48;2;"));
    try std.testing.expect(std.mem.endsWith(u8, esc, "m"));
}

test "PhaseTheme ANSI fg escape" {
    const theme = PhaseTheme.fromSeed(42);
    var buf: [64]u8 = undefined;
    const esc = try theme.ansiFg(.saturated, &buf);
    try std.testing.expect(std.mem.startsWith(u8, esc, "\x1b[38;2;"));
}

test "ToposDiff fingerprint deterministic" {
    const diff = ToposDiff{
        .stars_before = 5,
        .stars_after = 4,
        .rays_before = 12,
        .rays_after = 10,
        .fusions_applied = 1,
        .trit_delta = 0,
    };
    try std.testing.expectEqual(diff.fingerprint(), diff.fingerprint());
}

test "ToposDiff different transitions different fingerprints" {
    const d1 = ToposDiff{
        .stars_before = 5,
        .stars_after = 4,
        .rays_before = 12,
        .rays_after = 10,
        .fusions_applied = 1,
        .trit_delta = 0,
    };
    const d2 = ToposDiff{
        .stars_before = 5,
        .stars_after = 3,
        .rays_before = 12,
        .rays_after = 8,
        .fusions_applied = 2,
        .trit_delta = -1,
    };
    try std.testing.expect(d1.fingerprint() != d2.fingerprint());
    try std.testing.expect(!Color.eql(d1.color(), d2.color()));
}

test "ToposDiff classify" {
    try std.testing.expectEqual(DiffKind.annihilation, (ToposDiff{
        .stars_before = 5,
        .stars_after = 4,
        .rays_before = 10,
        .rays_after = 8,
        .fusions_applied = 1,
        .trit_delta = 0,
    }).classify());
    try std.testing.expectEqual(DiffKind.contraction, (ToposDiff{
        .stars_before = 5,
        .stars_after = 5,
        .rays_before = 10,
        .rays_after = 8,
        .fusions_applied = 1,
        .trit_delta = 0,
    }).classify());
    try std.testing.expectEqual(DiffKind.identity, (ToposDiff{
        .stars_before = 5,
        .stars_after = 5,
        .rays_before = 10,
        .rays_after = 10,
        .fusions_applied = 0,
        .trit_delta = 0,
    }).classify());
}

test "ThemedStatusLine full lifecycle" {
    const theme = PhaseTheme.fromDeviceSeed(LEDGER_SEED);
    var tsl = ThemedStatusLine.init(theme);

    // Start
    tsl.update(.{ .start = .{
        .n_states = 2,
        .n_actions = 3,
        .total_rays = 10,
    } });
    try std.testing.expectEqual(Phase.executing, tsl.status.phase);
    try std.testing.expect(Color.eql(theme.executing, tsl.phaseColor()));

    // Fusion
    tsl.update(.{ .fusion_performed = .{
        .step = 1,
        .rays_consumed = 2,
        .rays_produced = 0,
        .trit_delta = 0,
    } });
    try std.testing.expectEqual(@as(usize, 1), tsl.diff_count);
    try std.testing.expect(tsl.diffColor(0) != null);

    // Sweep
    tsl.update(.{ .sweep_complete = .{
        .step = 1,
        .fusions_this_sweep = 1,
        .remaining_states = 2,
        .remaining_actions = 2,
    } });

    // Saturated
    tsl.update(.{ .saturated = .{
        .total_steps = 1,
        .final_stars = 2,
        .has_ok = true,
    } });
    try std.testing.expectEqual(Phase.saturated, tsl.status.phase);
    try std.testing.expect(Color.eql(theme.saturated, tsl.phaseColor()));
}

test "ThemedStatusLine format includes hex" {
    const theme = PhaseTheme.fromSeed(1069);
    var tsl = ThemedStatusLine.init(theme);
    tsl.update(.{ .start = .{
        .n_states = 1,
        .n_actions = 1,
        .total_rays = 4,
    } });

    var buf: [256]u8 = undefined;
    const line = try tsl.format(&buf);
    // Must contain hex color tag
    try std.testing.expect(std.mem.indexOf(u8, line, "#") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "fusing") != null);
}

test "ThemedStatusLine diff accumulation" {
    const theme = PhaseTheme.fromSeed(42);
    var tsl = ThemedStatusLine.init(theme);
    tsl.update(.{ .start = .{
        .n_states = 3,
        .n_actions = 3,
        .total_rays = 12,
    } });

    // 3 fusions with different shapes
    tsl.update(.{ .fusion_performed = .{ .step = 1, .rays_consumed = 2, .rays_produced = 0, .trit_delta = 0 } });
    tsl.update(.{ .fusion_performed = .{ .step = 2, .rays_consumed = 2, .rays_produced = 1, .trit_delta = 1 } });
    tsl.update(.{ .fusion_performed = .{ .step = 3, .rays_consumed = 4, .rays_produced = 0, .trit_delta = -1 } });

    try std.testing.expectEqual(@as(usize, 3), tsl.diff_count);

    // Each diff should have a unique color (different structural fingerprints)
    const c0 = tsl.diffColor(0).?;
    const c1 = tsl.diffColor(1).?;
    const c2 = tsl.diffColor(2).?;
    try std.testing.expect(!Color.eql(c0, c1));
    try std.testing.expect(!Color.eql(c1, c2));
}

test "ThemedStatusLine out of range diff returns null" {
    const theme = PhaseTheme.fromSeed(42);
    const tsl = ThemedStatusLine.init(theme);
    try std.testing.expect(tsl.diffColor(0) == null);
    try std.testing.expect(tsl.diffColor(999) == null);
}

test "well-known seeds are distinct" {
    const l = LEDGER_SEED.toSeed();
    const y = YUBIKEY_SEED.toSeed();
    const a = ARDUINO_SEED.toSeed();
    try std.testing.expect(l != y);
    try std.testing.expect(y != a);
    // All produce valid themes
    const tl = PhaseTheme.fromDeviceSeed(LEDGER_SEED);
    const ty = PhaseTheme.fromDeviceSeed(YUBIKEY_SEED);
    try std.testing.expect(!Color.eql(tl.executing, ty.executing));
}
