//! color_vat.zig — actors addressed by deterministic color, not numeric index.
//!
//! The numeric vat uses (VatId, ActorId) pairs — sequential integers that
//! impose a total ordering capability systems must actively suppress. Colors
//! have no "next": you cannot increment a color to guess an adjacent actor.
//! Unguessability is natural, not enforced.
//!
//! Design:
//!   - ColorVat wraps vat.Vat internally
//!   - Each spawn advances a SplitMix64 RNG and assigns the resulting color
//!   - HashMap(ColorId → ActorId) + reverse map for membrane translation
//!   - External API uses only ColorId; numeric indices are hidden
//!   - GF(3) trit conservation is preserved (inherited from inner Vat)
//!
//! TRIT = 0 (ergodic — infrastructure/coordination)

const std = @import("std");
const vat = @import("vat.zig");
const cap = @import("cap.zig");
const splitmix = @import("gay/splitmix.zig");
const crossmodal_bridge = @import("crossmodal_bridge.zig");

const Allocator = std.mem.Allocator;

/// Compact 3-byte RGB color identifier. No "next" — unguessable by design.
pub const ColorId = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn fromColor(c: splitmix.Color) ColorId {
        return .{
            .r = @intFromFloat(@round(std.math.clamp(c.r, 0.0, 1.0) * 255.0)),
            .g = @intFromFloat(@round(std.math.clamp(c.g, 0.0, 1.0) * 255.0)),
            .b = @intFromFloat(@round(std.math.clamp(c.b, 0.0, 1.0) * 255.0)),
        };
    }

    pub fn toColor(self: ColorId) splitmix.Color {
        return .{
            .r = @as(f64, @floatFromInt(self.r)) / 255.0,
            .g = @as(f64, @floatFromInt(self.g)) / 255.0,
            .b = @as(f64, @floatFromInt(self.b)) / 255.0,
        };
    }

    pub fn toHex(self: ColorId) [7]u8 {
        return self.toColor().toHex();
    }

    pub fn eql(a: ColorId, b: ColorId) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    /// GF(3) trit derived from color: (r + g + b) mod 3, mapped to {-1, 0, +1}
    pub fn trit(self: ColorId) i8 {
        const sum: u16 = @as(u16, self.r) + @as(u16, self.g) + @as(u16, self.b);
        const m = sum % 3;
        return switch (m) {
            0 => 0,
            1 => 1,
            2 => -1,
            else => unreachable,
        };
    }

    /// Pack to u24 for compact storage / wire format
    pub fn pack(self: ColorId) u24 {
        return @as(u24, self.r) << 16 | @as(u24, self.g) << 8 | @as(u24, self.b);
    }

    pub fn unpack(v: u24) ColorId {
        return .{
            .r = @intCast((v >> 16) & 0xFF),
            .g = @intCast((v >> 8) & 0xFF),
            .b = @intCast(v & 0xFF),
        };
    }
};

/// HashMap context for ColorId keys
pub const ColorIdContext = struct {
    pub fn hash(_: ColorIdContext, key: ColorId) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(&.{ key.r, key.g, key.b });
        return h.final();
    }

    pub fn eql(_: ColorIdContext, a: ColorId, b: ColorId) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

/// A vat where actors are addressed by deterministic color.
/// Numbers exist only as internal plumbing; the external API is color-only.
pub const ColorVat = struct {
    inner: vat.Vat,
    rng: splitmix.GayRng,
    color_to_actor: std.HashMap(ColorId, cap.ActorId, ColorIdContext, std.hash_map.default_max_load_percentage),
    actor_to_color: std.AutoHashMap(cap.ActorId, ColorId),
    bridge: ?*crossmodal_bridge.CrossmodalBridge = null,
    spawn_count: u64 = 0,
    trit_sum: i32 = 0,

    pub fn init(allocator: Allocator, vat_id: cap.VatId, seed: u64) ColorVat {
        return .{
            .inner = vat.Vat.init(allocator, vat_id),
            .rng = splitmix.GayRng.init(seed),
            .color_to_actor = std.HashMap(ColorId, cap.ActorId, ColorIdContext, std.hash_map.default_max_load_percentage).init(allocator),
            .actor_to_color = std.AutoHashMap(cap.ActorId, ColorId).init(allocator),
        };
    }

    /// Connect a shared CrossmodalBridge for auto-registration on spawn.
    pub fn attachBridge(self: *ColorVat, b: *crossmodal_bridge.CrossmodalBridge) void {
        self.bridge = b;
    }

    pub fn deinit(self: *ColorVat) void {
        self.color_to_actor.deinit();
        self.actor_to_color.deinit();
        self.inner.deinit();
    }

    /// Spawn an actor, returning its color identity. The numeric ActorId
    /// is hidden — callers interact via color only.
    pub fn spawn(self: *ColorVat, comptime B: type, init_state: B) !ColorId {
        const color = ColorId.fromColor(self.rng.nextColor());
        const capability = try self.inner.spawn(B, init_state);
        const aid = cap.actorOf(capability.target);
        self.color_to_actor.putNoClobber(color, aid) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.actor_to_color.putNoClobber(aid, color) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (self.bridge) |b| try b.register(color, aid);
        self.spawn_count += 1;
        const beh_trit: i8 = if (@hasDecl(B, "TRIT")) B.TRIT else 0;
        self.trit_sum += @as(i32, beh_trit);
        return color;
    }

    /// Eventual send — target is a color, not a number.
    pub fn send(
        self: *ColorVat,
        sender_color: ColorId,
        target_color: ColorId,
        sel: vat.Selector,
        payload: []const u8,
    ) !void {
        const sender_aid = self.color_to_actor.get(sender_color) orelse return error.UnknownColor;
        const target_aid = self.color_to_actor.get(target_color) orelse return error.UnknownColor;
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

    /// Eventual send with promise return — color-addressed pipelining.
    pub fn sendQ(
        self: *ColorVat,
        sender_color: ColorId,
        target_color: ColorId,
        sel: vat.Selector,
        payload: []const u8,
    ) !vat.PromiseId {
        const sender_aid = self.color_to_actor.get(sender_color) orelse return error.UnknownColor;
        const target_aid = self.color_to_actor.get(target_color) orelse return error.UnknownColor;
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
    pub fn quiesce(self: *ColorVat, max_turns: u32) !u32 {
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

    /// Abduce: given a color, recover the numeric ActorId for membrane translation.
    pub fn abduce(self: *const ColorVat, color: ColorId) ?cap.ActorId {
        return self.color_to_actor.get(color);
    }

    /// Reverse: given a numeric ActorId, recover its color (for inbound membrane translation).
    pub fn colorOf(self: *const ColorVat, aid: cap.ActorId) ?ColorId {
        return self.actor_to_color.get(aid);
    }

    /// GF(3) conservation check: trit sum ≡ 0 mod 3.
    pub fn isConserved(self: *const ColorVat) bool {
        return @mod(self.trit_sum, 3) == 0;
    }

    /// How many actors are alive in this vat.
    pub fn actorCount(self: *const ColorVat) usize {
        return self.color_to_actor.count();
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

const Terminator = struct {
    pub const TRIT: i8 = -1;
    pub const SEL_DIE: u6 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_DIE});

    pub fn handle(_: *Terminator, _: *vat.Vat, msg: vat.Message) !vat.Become {
        if (msg.selector == SEL_DIE) return .terminate;
        return .same;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "ColorId: roundtrip pack/unpack" {
    const c = ColorId{ .r = 0xAB, .g = 0xCD, .b = 0xEF };
    const val = c.pack();
    const unpacked = ColorId.unpack(val);
    try std.testing.expect(ColorId.eql(c, unpacked));
}

test "ColorId: trit deterministic" {
    const c1 = ColorId{ .r = 0, .g = 0, .b = 0 }; // sum=0, mod3=0 → trit=0
    const c2 = ColorId{ .r = 1, .g = 0, .b = 0 }; // sum=1, mod3=1 → trit=1
    const c3 = ColorId{ .r = 2, .g = 0, .b = 0 }; // sum=2, mod3=2 → trit=-1
    try std.testing.expectEqual(@as(i8, 0), c1.trit());
    try std.testing.expectEqual(@as(i8, 1), c2.trit());
    try std.testing.expectEqual(@as(i8, -1), c3.trit());
}

test "ColorId: toHex roundtrip" {
    const c = ColorId{ .r = 0xFF, .g = 0x00, .b = 0x80 };
    const hex = c.toHex();
    try std.testing.expectEqualSlices(u8, "#FF0080", &hex);
}

test "ColorVat: spawn returns deterministic colors" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, splitmix.GAY_SEED);
    defer cv.deinit();

    const c1 = try cv.spawn(Echo, .{});
    const c2 = try cv.spawn(Echo, .{});

    // Same seed → same first two colors, every time
    var cv2 = ColorVat.init(alloc, 2, splitmix.GAY_SEED);
    defer cv2.deinit();

    const c1b = try cv2.spawn(Echo, .{});
    const c2b = try cv2.spawn(Echo, .{});

    try std.testing.expect(ColorId.eql(c1, c1b));
    try std.testing.expect(ColorId.eql(c2, c2b));
    try std.testing.expect(!ColorId.eql(c1, c2));
}

test "ColorVat: send between color-addressed actors" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, splitmix.GAY_SEED);
    defer cv.deinit();

    const echo_color = try cv.spawn(Echo, .{});
    const sender_color = try cv.spawn(Echo, .{});

    try cv.send(sender_color, echo_color, 0, "hello");
    const turns = try cv.quiesce(10);
    try std.testing.expect(turns >= 1);
}

test "ColorVat: abduce and colorOf reverse lookup" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, 42);
    defer cv.deinit();

    const color = try cv.spawn(Echo, .{});
    const aid = cv.abduce(color);
    try std.testing.expect(aid != null);

    const recovered = cv.colorOf(aid.?);
    try std.testing.expect(recovered != null);
    try std.testing.expect(ColorId.eql(color, recovered.?));
}

test "ColorVat: unknown color returns error" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, 42);
    defer cv.deinit();

    const known = try cv.spawn(Echo, .{});
    const unknown = ColorId{ .r = 0xDE, .g = 0xAD, .b = 0x00 };

    try std.testing.expectError(error.UnknownColor, cv.send(known, unknown, 0, ""));
    try std.testing.expectError(error.UnknownColor, cv.send(unknown, known, 0, ""));
}

test "ColorVat: GF(3) trit conservation" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, splitmix.GAY_SEED);
    defer cv.deinit();

    // Echo(0) + Counter(+1) + Terminator(-1) = 0 — conserved
    _ = try cv.spawn(Echo, .{});
    _ = try cv.spawn(Counter, .{});
    _ = try cv.spawn(Terminator, .{});

    try std.testing.expect(cv.isConserved());
    try std.testing.expectEqual(@as(usize, 3), cv.actorCount());
}

test "ColorVat: genesis seed produces deterministic first color" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, splitmix.GAY_SEED);
    defer cv.deinit();

    const first = try cv.spawn(Echo, .{});

    // Must match a standalone GayRng with the same seed
    var rng = splitmix.GayRng.init(splitmix.GAY_SEED);
    const expected = ColorId.fromColor(rng.nextColor());
    try std.testing.expect(ColorId.eql(first, expected));
}

test "ColorVat: sendQ returns promise" {
    const alloc = std.testing.allocator;
    var cv = ColorVat.init(alloc, 1, 42);
    defer cv.deinit();

    const target = try cv.spawn(Echo, .{});
    const sender = try cv.spawn(Echo, .{});

    const pid = try cv.sendQ(sender, target, 0, "query");
    const state = cv.inner.promiseState(pid);
    try std.testing.expect(state != null);
    try std.testing.expectEqual(vat.PromiseState.pending, state.?);

    _ = try cv.quiesce(10);
}
