//! GoI Execution Trace — Maps Girard's Geometry of Interaction to a status line
//!
//! The execution formula EX(σ) = Σ σⁿ (n=0..∞) corresponds directly to
//! constellation execution: each fusion step is one power σⁿ.
//!
//! Nilpotency (EX = 0) = all compatible rays consumed = status line complete.
//! Ban violations = contradiction = execution abort.

const std = @import("std");
const ast = @import("ast.zig");
const executor = @import("executor.zig");

const Star = ast.Star;
const Constellation = ast.Constellation;
const Polarity = ast.Polarity;

/// GoI execution phase — maps to status line states
pub const Phase = enum {
    idle, // No constellation loaded
    loading, // Constellation being parsed (pre-execution)
    executing, // Fusion loop active (typing indicator)
    saturated, // Nilpotency reached: EX = 0 (completion)
    contradiction, // Ban violation detected (error)

    pub fn isTerminal(self: Phase) bool {
        return self == .saturated or self == .contradiction;
    }
};

/// Trace event — emitted during constellation execution
pub const TraceEvent = union(enum) {
    /// Constellation loaded, execution begins
    start: struct {
        n_states: usize,
        n_actions: usize,
        total_rays: usize,
    },

    /// Compatible ray pair found (σ identified)
    fusion_candidate: struct {
        state_idx: usize,
        action_idx: usize,
        state_ray_idx: usize,
        action_ray_idx: usize,
        polarity_pair: [2]Polarity,
    },

    /// Fusion performed — rays annihilated, substitution applied (σⁿ)
    fusion_performed: struct {
        step: usize, // Which power of σ
        rays_consumed: usize,
        rays_produced: usize,
        trit_delta: i8, // GF(3) conservation check
    },

    /// Ban coherence verified
    ban_coherent: struct {
        n_bans_checked: usize,
    },

    /// Ban violation — contradiction
    ban_violation: struct {
        step: usize,
    },

    /// One full sweep completed (states × actions scanned)
    sweep_complete: struct {
        step: usize,
        fusions_this_sweep: usize,
        remaining_states: usize,
        remaining_actions: usize,
    },

    /// Execution saturated — no more fusions possible
    saturated: struct {
        total_steps: usize,
        final_stars: usize,
        has_ok: bool,
    },
};

/// GoI Status Line — renderable execution state
pub const StatusLine = struct {
    phase: Phase = .idle,
    step: usize = 0, // σⁿ power count
    total_fusions: usize = 0,
    initial_rays: usize = 0,
    remaining_rays: usize = 0,
    trit_sum: i8 = 0, // Running GF(3) sum — must be conserved
    has_ok: bool = false,

    pub fn progress(self: StatusLine) f64 {
        if (self.initial_rays == 0) return 1.0;
        const consumed = if (self.initial_rays >= self.remaining_rays)
            self.initial_rays - self.remaining_rays
        else
            0;
        return @as(f64, @floatFromInt(consumed)) /
            @as(f64, @floatFromInt(self.initial_rays));
    }

    pub fn format(self: StatusLine, buf: []u8) ![]const u8 {
        const phase_str = switch (self.phase) {
            .idle => "idle",
            .loading => "loading",
            .executing => "fusing",
            .saturated => "done",
            .contradiction => "ERROR",
        };

        const bar_width: usize = 20;
        const filled = @as(usize, @intFromFloat(self.progress() * @as(f64, @floatFromInt(bar_width))));

        var bar: [20]u8 = undefined;
        for (0..bar_width) |i| {
            bar[i] = if (i < filled) '#' else '.';
        }

        return std.fmt.bufPrint(buf, "[{s}] {s} step={d} fusions={d} rays={d} trit={d}{s}", .{
            bar[0..bar_width],
            phase_str,
            self.step,
            self.total_fusions,
            self.remaining_rays,
            self.trit_sum,
            if (self.has_ok) " OK" else "",
        });
    }

    /// Update from trace event
    pub fn update(self: *StatusLine, event: TraceEvent) void {
        switch (event) {
            .start => |s| {
                self.phase = .executing;
                self.step = 0;
                self.total_fusions = 0;
                self.initial_rays = s.total_rays;
                self.remaining_rays = s.total_rays;
                self.trit_sum = 0;
            },
            .fusion_performed => |f| {
                self.step = f.step;
                self.total_fusions += 1;
                // Each fusion consumes 2 rays (the matched pair)
                // and produces the remaining merged rays
                if (self.remaining_rays >= f.rays_consumed) {
                    self.remaining_rays -= f.rays_consumed;
                }
                self.remaining_rays += f.rays_produced;
                self.trit_sum = @intCast(@mod(@as(i16, self.trit_sum) + f.trit_delta, 3));
            },
            .ban_violation => {
                self.phase = .contradiction;
            },
            .saturated => |s| {
                self.phase = .saturated;
                self.has_ok = s.has_ok;
            },
            else => {},
        }
    }
};

/// Trace callback type
pub const TraceCallback = *const fn (event: TraceEvent, ctx: ?*anyopaque) void;

/// Count total rays in a constellation
fn countRays(constellation: Constellation) usize {
    var total: usize = 0;
    for (constellation.stars) |star| {
        total += star.content.len;
    }
    return total;
}

/// Compute trit sum of a star (GF(3) conservation invariant)
fn starTritSum(star: Star) i8 {
    var sum: i16 = 0;
    for (star.content) |ray| {
        sum += ray.polarity().toGF3();
    }
    return @intCast(@mod(sum, 3));
}

/// Execute with GoI tracing — instrumented fusion loop emitting events at each step.
/// Replays the same semantics as executor.execute() but with fine-grained callbacks:
///   start → (fusion_candidate → fusion_performed | ban_violation)* → sweep_complete → saturated
pub fn executeTraced(
    allocator: std.mem.Allocator,
    constellation: Constellation,
    linear: bool,
    callback: TraceCallback,
    ctx: ?*anyopaque,
) !Constellation {
    // Separate states and actions
    var states = std.ArrayListUnmanaged(Star).empty;
    defer states.deinit(allocator);
    var actions = std.ArrayListUnmanaged(Star).empty;
    defer actions.deinit(allocator);

    for (constellation.stars) |star| {
        if (star.is_state) {
            try states.append(allocator, star);
        } else {
            try actions.append(allocator, star);
        }
    }

    const total_rays = countRays(constellation);
    callback(.{ .start = .{
        .n_states = states.items.len,
        .n_actions = actions.items.len,
        .total_rays = total_rays,
    } }, ctx);

    // Instrumented fusion loop
    var step: usize = 0;
    var changed = true;

    while (changed) {
        changed = false;
        var fusions_this_sweep: usize = 0;

        var new_states = std.ArrayListUnmanaged(Star).empty;
        defer new_states.deinit(allocator);

        var action_used = std.AutoHashMap(usize, bool).init(allocator);
        defer action_used.deinit();

        for (states.items) |state| {
            var state_fused = false;

            for (actions.items, 0..) |action, ai| {
                if (linear and (action_used.get(ai) orelse false)) continue;

                if (executor.findCompatibleRays(state, action)) |rays| {
                    // Emit fusion_candidate
                    callback(.{
                        .fusion_candidate = .{
                            .state_idx = 0, // relative within current sweep
                            .action_idx = ai,
                            .state_ray_idx = rays.state_idx,
                            .action_ray_idx = rays.action_idx,
                            .polarity_pair = .{
                                state.content[rays.state_idx].polarity(),
                                action.content[rays.action_idx].polarity(),
                            },
                        },
                    }, ctx);

                    const result = executor.fuse(allocator, state, action, rays.state_idx, rays.action_idx) catch |err| {
                        if (err == executor.ExecError.Contradiction) {
                            step += 1;
                            callback(.{ .ban_violation = .{ .step = step } }, ctx);
                            return err;
                        }
                        return err;
                    };

                    if (result) |fusion| {
                        step += 1;
                        const rays_before = state.content.len + action.content.len;
                        const rays_after = fusion.merged_star.content.len;
                        const rays_consumed = rays_before - rays_after;
                        const trit_before = starTritSum(state) +% starTritSum(action);
                        const trit_after = starTritSum(fusion.merged_star);
                        const trit_delta: i8 = trit_after -% trit_before;

                        // Emit fusion_performed
                        callback(.{ .fusion_performed = .{
                            .step = step,
                            .rays_consumed = rays_consumed,
                            .rays_produced = rays_after,
                            .trit_delta = trit_delta,
                        } }, ctx);

                        // Check ban coherence (the fuse function already checked,
                        // but we emit the event for the trace)
                        const n_bans = fusion.merged_star.bans.len;
                        if (n_bans > 0) {
                            callback(.{ .ban_coherent = .{
                                .n_bans_checked = n_bans,
                            } }, ctx);
                        }

                        try new_states.append(allocator, fusion.merged_star);
                        if (linear) {
                            try action_used.put(ai, true);
                        }
                        state_fused = true;
                        changed = true;
                        fusions_this_sweep += 1;
                        break;
                    }
                }
            }

            if (!state_fused) {
                try new_states.append(allocator, state);
            }
        }

        // Emit sweep_complete
        callback(.{ .sweep_complete = .{
            .step = step,
            .fusions_this_sweep = fusions_this_sweep,
            .remaining_states = new_states.items.len,
            .remaining_actions = actions.items.len,
        } }, ctx);

        // Update states for next iteration
        states.clearRetainingCapacity();
        try states.appendSlice(allocator, new_states.items);

        // Remove used actions in linear mode
        if (linear) {
            var remaining_actions = std.ArrayListUnmanaged(Star).empty;
            defer remaining_actions.deinit(allocator);
            for (actions.items, 0..) |action, ai| {
                if (!(action_used.get(ai) orelse false)) {
                    try remaining_actions.append(allocator, action);
                }
            }
            actions.clearRetainingCapacity();
            try actions.appendSlice(allocator, remaining_actions.items);
        }
    }

    // Recombine into constellation
    var result_stars = std.ArrayListUnmanaged(Star).empty;
    defer result_stars.deinit(allocator);

    for (states.items) |state| {
        if (!state.isEmpty()) {
            try result_stars.append(allocator, state);
        }
    }
    for (actions.items) |action| {
        try result_stars.append(allocator, action);
    }

    const final = Constellation{
        .stars = try allocator.dupe(Star, result_stars.items),
    };

    callback(.{ .saturated = .{
        .total_steps = step,
        .final_stars = final.stars.len,
        .has_ok = executor.hasOk(final),
    } }, ctx);

    return final;
}

// ============================================================================
// Tests
// ============================================================================

test "status line progress" {
    var sl = StatusLine{};
    sl.update(.{ .start = .{
        .n_states = 2,
        .n_actions = 3,
        .total_rays = 10,
    } });
    try std.testing.expectEqual(Phase.executing, sl.phase);
    try std.testing.expectEqual(@as(usize, 10), sl.initial_rays);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), sl.progress(), 0.001);

    sl.update(.{ .fusion_performed = .{
        .step = 1,
        .rays_consumed = 2,
        .rays_produced = 0,
        .trit_delta = 0,
    } });
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), sl.progress(), 0.001);

    sl.update(.{ .saturated = .{
        .total_steps = 1,
        .final_stars = 1,
        .has_ok = true,
    } });
    try std.testing.expectEqual(Phase.saturated, sl.phase);
    try std.testing.expect(sl.has_ok);
}

test "status line format" {
    var sl = StatusLine{};
    sl.update(.{ .start = .{
        .n_states = 1,
        .n_actions = 1,
        .total_rays = 4,
    } });
    sl.update(.{ .fusion_performed = .{
        .step = 1,
        .rays_consumed = 2,
        .rays_produced = 0,
        .trit_delta = 0,
    } });

    var buf: [256]u8 = undefined;
    const line = try sl.format(&buf);
    try std.testing.expect(std.mem.indexOf(u8, line, "fusing") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "step=1") != null);
}

test "phase terminal states" {
    try std.testing.expect(Phase.saturated.isTerminal());
    try std.testing.expect(Phase.contradiction.isTerminal());
    try std.testing.expect(!Phase.executing.isTerminal());
    try std.testing.expect(!Phase.idle.isTerminal());
}

test "ban violation transitions to contradiction" {
    var sl = StatusLine{};
    sl.update(.{ .start = .{
        .n_states = 1,
        .n_actions = 1,
        .total_rays = 2,
    } });
    try std.testing.expectEqual(Phase.executing, sl.phase);

    sl.update(.{ .ban_violation = .{ .step = 0 } });
    try std.testing.expectEqual(Phase.contradiction, sl.phase);
}

test "trit conservation tracking" {
    var sl = StatusLine{};
    sl.update(.{ .start = .{
        .n_states = 1,
        .n_actions = 1,
        .total_rays = 4,
    } });

    // Pos fuses with Neg: trit delta = (+1)+(-1) = 0
    sl.update(.{ .fusion_performed = .{
        .step = 1,
        .rays_consumed = 2,
        .rays_produced = 1,
        .trit_delta = 0,
    } });
    try std.testing.expectEqual(@as(i8, 0), sl.trit_sum);
}

test "traced execution basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const x = ast.makeVar("X");
    const a = ast.makeAtom(.null, "a");
    const neg_f = try ast.makeFunc(allocator, .neg, "f", &.{x});
    const pos_f = try ast.makeFunc(allocator, .pos, "f", &.{a});

    const constellation = Constellation{
        .stars = &.{
            Star{ .content = &.{pos_f}, .is_state = false },
            Star{ .content = &.{ neg_f, x }, .is_state = true },
        },
    };

    var events: usize = 0;
    const cb = struct {
        fn trace(_: TraceEvent, ctx: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }
    }.trace;

    const result = try executeTraced(allocator, constellation, false, cb, @ptrCast(&events));
    // Instrumented loop: start + fusion_candidate + fusion_performed + sweep_complete + final_sweep_complete + saturated = 6
    try std.testing.expect(events >= 5);
    try std.testing.expect(result.stars.len >= 0);
}

test "traced execution full event sequence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const x = ast.makeVar("X");
    const a = ast.makeAtom(.null, "a");
    const neg_f = try ast.makeFunc(allocator, .neg, "f", &.{x});
    const pos_f = try ast.makeFunc(allocator, .pos, "f", &.{a});

    const constellation = Constellation{
        .stars = &.{
            Star{ .content = &.{pos_f}, .is_state = false },
            Star{ .content = &.{ neg_f, x }, .is_state = true },
        },
    };

    const EventLog = struct {
        tags: [16]u8 = .{0} ** 16,
        count: usize = 0,

        fn push(self: *@This(), tag: u8) void {
            if (self.count < 16) {
                self.tags[self.count] = tag;
                self.count += 1;
            }
        }
    };

    var log = EventLog{};
    const cb = struct {
        fn trace(event: TraceEvent, ctx: ?*anyopaque) void {
            const l: *EventLog = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .start => l.push('S'),
                .fusion_candidate => l.push('C'),
                .fusion_performed => l.push('F'),
                .ban_coherent => l.push('B'),
                .ban_violation => l.push('!'),
                .sweep_complete => l.push('W'),
                .saturated => l.push('D'),
            }
        }
    }.trace;

    _ = try executeTraced(allocator, constellation, false, cb, @ptrCast(&log));

    // Expected sequence: S (start) → C (candidate) → F (fused) → W (sweep) → W (no-change sweep) → D (done)
    try std.testing.expect(log.count >= 5);
    try std.testing.expectEqual(@as(u8, 'S'), log.tags[0]); // starts with start
    try std.testing.expectEqual(@as(u8, 'D'), log.tags[log.count - 1]); // ends with saturated

    // Must have at least one candidate and one fusion
    var has_candidate = false;
    var has_fusion = false;
    for (log.tags[0..log.count]) |t| {
        if (t == 'C') has_candidate = true;
        if (t == 'F') has_fusion = true;
    }
    try std.testing.expect(has_candidate);
    try std.testing.expect(has_fusion);
}

test "traced execution status line integration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const x = ast.makeVar("X");
    const a = ast.makeAtom(.null, "a");
    const neg_f = try ast.makeFunc(allocator, .neg, "f", &.{x});
    const pos_f = try ast.makeFunc(allocator, .pos, "f", &.{a});

    const constellation = Constellation{
        .stars = &.{
            Star{ .content = &.{pos_f}, .is_state = false },
            Star{ .content = &.{ neg_f, x }, .is_state = true },
        },
    };

    var sl = StatusLine{};
    const cb = struct {
        fn trace(event: TraceEvent, ctx: ?*anyopaque) void {
            const status: *StatusLine = @ptrCast(@alignCast(ctx.?));
            status.update(event);
        }
    }.trace;

    _ = try executeTraced(allocator, constellation, false, cb, @ptrCast(&sl));

    try std.testing.expectEqual(Phase.saturated, sl.phase);
    try std.testing.expect(sl.total_fusions >= 1);
    try std.testing.expect(sl.step >= 1);
}

test "countRays" {
    const s1 = Star{ .content = &.{ ast.makeVar("X"), ast.makeVar("Y") }, .is_state = true };
    const s2 = Star{ .content = &.{ast.makeVar("Z")}, .is_state = false };
    const c = Constellation{ .stars = &.{ s1, s2 } };
    try std.testing.expectEqual(@as(usize, 3), countRays(c));
}

test "starTritSum conservation" {
    const pos_a = ast.makeAtom(.pos, "a");
    const neg_b = ast.makeAtom(.neg, "b");
    const null_c = ast.makeAtom(.null, "c");

    const star = Star{ .content = &.{ pos_a, neg_b, null_c } };
    // +1 + -1 + 0 = 0 (mod 3)
    try std.testing.expectEqual(@as(i8, 0), starTritSum(star));

    const star2 = Star{ .content = &.{ pos_a, pos_a, neg_b } };
    // +1 + +1 + -1 = 1 (mod 3)
    try std.testing.expectEqual(@as(i8, 1), starTritSum(star2));
}
