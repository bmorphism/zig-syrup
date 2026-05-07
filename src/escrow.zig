//! escrow.zig — atomic two-party exchange using Mint/Purse.
//!
//! Spritely Goblins example 3: the Escrow coordinates an atomic swap.
//! Alice gives N units to Bob, Bob gives M units to Alice — atomically.
//! If either party has insufficient funds, the exchange rolls back.
//!
//! In the Goblins synchronous turn model, the escrow executes within a
//! single turn.  In zig-syrup's message-passing model, the test-level
//! code orchestrates the multi-step withdraw → verify → deposit protocol,
//! mirroring how a real distributed escrow operates with explicit phases.

const std = @import("std");
const cap = @import("cap.zig");
const vat = @import("vat.zig");
const mint_mod = @import("mint.zig");

pub const SEL_EXECUTE: vat.Selector = 0;
pub const SEL_STATUS: vat.Selector = 1;

pub const Phase = enum { idle, executing, complete, failed };

/// Escrow — two-party atomic exchange coordinator.
///
/// Spawn with the two purse capabilities.  Send `execute` with payload
/// "alice_gives,bob_gives" (decimal, comma-separated) to validate and
/// accept a swap request.
pub const Escrow = struct {
    alice_purse: cap.Capability,
    bob_purse: cap.Capability,
    phase: Phase = .idle,

    pub const TRIT: i8 = -1; // MINUS — validates/constrains
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{ SEL_EXECUTE, SEL_STATUS });

    pub fn handle(self: *Escrow, v: *vat.Vat, msg: vat.Message) !vat.Become {
        switch (msg.selector) {
            SEL_EXECUTE => {
                if (self.phase != .idle) {
                    if (v.currentResolver()) |r| try r.break_("escrow already used");
                    return .same;
                }
                const comma = std.mem.indexOfScalar(u8, msg.payload, ',') orelse {
                    if (v.currentResolver()) |r| try r.break_("bad payload");
                    return .same;
                };
                _ = std.fmt.parseInt(u64, msg.payload[0..comma], 10) catch {
                    if (v.currentResolver()) |r| try r.break_("invalid alice amount");
                    return .same;
                };
                _ = std.fmt.parseInt(u64, msg.payload[comma + 1 ..], 10) catch {
                    if (v.currentResolver()) |r| try r.break_("invalid bob amount");
                    return .same;
                };
                self.phase = .executing;
                if (v.currentResolver()) |r| try r.fulfillValue("accepted");
                return .same;
            },
            SEL_STATUS => {
                if (v.currentResolver()) |r| {
                    const label = switch (self.phase) {
                        .idle => "idle",
                        .executing => "executing",
                        .complete => "complete",
                        .failed => "failed",
                    };
                    try r.fulfillValue(label);
                }
                return .same;
            },
            else => return .same,
        }
    }
};

// ---- Test helpers -----------------------------------------------------------

const testing = std.testing;

fn setupMintAndPurses(
    v: *vat.Vat,
    alice_bal: []const u8,
    bob_bal: []const u8,
) !struct { mint: cap.Capability, alice: cap.Capability, bob: cap.Capability, sender: cap.Capability } {
    const mint_cap = try v.spawn(mint_mod.Mint, .{ .name = "gold" });
    const sender = cap.Capability{
        .target = cap.pack(1, 99),
        .sender = 0,
        .facet = cap.FACET_FULL,
    };

    const pa = try v.sendQ(sender, mint_cap, mint_mod.SEL_MAKE_PURSE, alice_bal);
    _ = try v.turn();
    const alice = v.promiseResolvedCap(pa).?;

    const pb = try v.sendQ(sender, mint_cap, mint_mod.SEL_MAKE_PURSE, bob_bal);
    _ = try v.turn();
    const bob = v.promiseResolvedCap(pb).?;

    return .{ .mint = mint_cap, .alice = alice, .bob = bob, .sender = sender };
}

fn getBalance(v: *vat.Vat, sender: cap.Capability, purse: cap.Capability) ![]const u8 {
    const p = try v.sendQ(sender, purse, mint_mod.SEL_GET_BALANCE, "");
    _ = try v.turn();
    return v.promiseValue(p).?;
}

// ---- Tests ------------------------------------------------------------------

test "escrow: successful swap" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const s = try setupMintAndPurses(&v, "100", "200");

    // Phase 1: Withdraw from both sides
    const pw_a = try v.sendQ(s.sender, s.alice, mint_mod.SEL_WITHDRAW, "30");
    _ = try v.turn();
    try testing.expectEqualStrings("30", v.promiseValue(pw_a).?);

    const pw_b = try v.sendQ(s.sender, s.bob, mint_mod.SEL_WITHDRAW, "50");
    _ = try v.turn();
    try testing.expectEqualStrings("50", v.promiseValue(pw_b).?);

    // Phase 2: Cross-deposit
    _ = try v.sendQ(s.sender, s.alice, mint_mod.SEL_DEPOSIT, "50");
    _ = try v.turn();
    _ = try v.sendQ(s.sender, s.bob, mint_mod.SEL_DEPOSIT, "30");
    _ = try v.turn();

    // Verify: alice=120 (100-30+50), bob=180 (200-50+30), total=300
    try testing.expectEqualStrings("120", try getBalance(&v, s.sender, s.alice));
    try testing.expectEqualStrings("180", try getBalance(&v, s.sender, s.bob));
}

test "escrow: insufficient funds prevents exchange" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const s = try setupMintAndPurses(&v, "10", "200");

    // Alice tries to withdraw 50 but only has 10
    const pw_a = try v.sendQ(s.sender, s.alice, mint_mod.SEL_WITHDRAW, "50");
    _ = try v.turn();
    try testing.expectEqual(vat.PromiseState.broken, v.promiseState(pw_a).?);

    // No money moved
    try testing.expectEqualStrings("10", try getBalance(&v, s.sender, s.alice));
    try testing.expectEqualStrings("200", try getBalance(&v, s.sender, s.bob));
}

test "escrow: partial failure rollback" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const s = try setupMintAndPurses(&v, "100", "20");

    // Alice withdraws 30 — succeeds
    const pw_a = try v.sendQ(s.sender, s.alice, mint_mod.SEL_WITHDRAW, "30");
    _ = try v.turn();
    try testing.expectEqualStrings("30", v.promiseValue(pw_a).?);

    // Bob tries to withdraw 50 (has 20) — fails
    const pw_b = try v.sendQ(s.sender, s.bob, mint_mod.SEL_WITHDRAW, "50");
    _ = try v.turn();
    try testing.expectEqual(vat.PromiseState.broken, v.promiseState(pw_b).?);

    // Rollback: return alice's 30
    _ = try v.sendQ(s.sender, s.alice, mint_mod.SEL_DEPOSIT, "30");
    _ = try v.turn();

    // Both back to originals
    try testing.expectEqualStrings("100", try getBalance(&v, s.sender, s.alice));
    try testing.expectEqualStrings("20", try getBalance(&v, s.sender, s.bob));
}

test "escrow: actor validates request" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const s = try setupMintAndPurses(&v, "100", "200");
    const escrow_cap = try v.spawn(Escrow, .{
        .alice_purse = s.alice,
        .bob_purse = s.bob,
    });

    const p1 = try v.sendQ(s.sender, escrow_cap, SEL_EXECUTE, "30,50");
    _ = try v.turn();
    try testing.expectEqualStrings("accepted", v.promiseValue(p1).?);

    const p2 = try v.sendQ(s.sender, escrow_cap, SEL_STATUS, "");
    _ = try v.turn();
    try testing.expectEqualStrings("executing", v.promiseValue(p2).?);
}

test "escrow: reject reuse" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const s = try setupMintAndPurses(&v, "100", "200");
    const escrow_cap = try v.spawn(Escrow, .{
        .alice_purse = s.alice,
        .bob_purse = s.bob,
    });

    const p1 = try v.sendQ(s.sender, escrow_cap, SEL_EXECUTE, "30,50");
    _ = try v.turn();
    try testing.expectEqualStrings("accepted", v.promiseValue(p1).?);

    // Second execute rejected
    const p2 = try v.sendQ(s.sender, escrow_cap, SEL_EXECUTE, "10,20");
    _ = try v.turn();
    try testing.expectEqual(vat.PromiseState.broken, v.promiseState(p2).?);
}
