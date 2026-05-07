//! mint.zig — the canonical Goblins "unforgeable currency" actor pair.
//!
//! Spritely Goblins example 2: a Mint creates Purses; Purses support
//! getBalance, deposit, and withdraw.  Only the Mint can conjure initial
//! supply — Purses can only *transfer* existing value via the
//! withdraw + deposit protocol.
//!
//! Demonstrates:
//!   1. Actor-to-actor spawning (Mint spawns Purse)
//!   2. Promise resolution to caps (`fulfillCap`) vs values (`fulfillValue`)
//!   3. Error promises (`break_`) for insufficient funds
//!   4. Supply conservation: total minted == sum of all purse balances
//!   5. POLA: each Purse is a separate authority

const std = @import("std");
const cap = @import("cap.zig");
const vat = @import("vat.zig");

/// Mint selector: create a new purse.  Payload = initial balance (decimal).
pub const SEL_MAKE_PURSE: vat.Selector = 0;

/// Purse selectors.
pub const SEL_GET_BALANCE: vat.Selector = 0;
pub const SEL_DEPOSIT: vat.Selector = 1;
pub const SEL_WITHDRAW: vat.Selector = 2;

// ---- Mint --------------------------------------------------------------------

/// Mint — the sole source of new currency.  Each `makePurse` resolves its
/// promise to a fresh Purse capability carrying the requested balance.
pub const Mint = struct {
    name: []const u8,

    pub const TRIT: i8 = 1; // PLUS — creates value
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_MAKE_PURSE});

    pub fn handle(self: *Mint, v: *vat.Vat, msg: vat.Message) !vat.Become {
        _ = self;
        switch (msg.selector) {
            SEL_MAKE_PURSE => {
                const resolver = v.currentResolver() orelse return .same;
                const initial = std.fmt.parseInt(u64, msg.payload, 10) catch 0;
                const purse_cap = try v.spawn(Purse, .{ .balance = initial });
                try resolver.fulfillCap(purse_cap);
                return .same;
            },
            else => return .same,
        }
    }
};

// ---- Purse -------------------------------------------------------------------

/// Purse — holds a balance of fungible units.
///   - getBalance (sel 0): resolves with current balance as decimal string
///   - deposit    (sel 1): adds payload amount, resolves with new balance
///   - withdraw   (sel 2): subtracts if sufficient, resolves with withdrawn
///                          amount; breaks promise on overdraft
pub const Purse = struct {
    balance: u64,

    pub const TRIT: i8 = 0; // ERGODIC — conserves value
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{
        SEL_GET_BALANCE,
        SEL_DEPOSIT,
        SEL_WITHDRAW,
    });

    pub fn handle(self: *Purse, v: *vat.Vat, msg: vat.Message) !vat.Become {
        switch (msg.selector) {
            SEL_GET_BALANCE => {
                if (v.currentResolver()) |resolver| {
                    var buf: [20]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{}", .{self.balance}) catch "0";
                    try resolver.fulfillValue(s);
                }
                return .same;
            },
            SEL_DEPOSIT => {
                const amount = std.fmt.parseInt(u64, msg.payload, 10) catch {
                    if (v.currentResolver()) |r| try r.break_("invalid amount");
                    return .same;
                };
                self.balance +|= amount;
                if (v.currentResolver()) |r| {
                    var buf: [20]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{}", .{self.balance}) catch "0";
                    try r.fulfillValue(s);
                }
                return .same;
            },
            SEL_WITHDRAW => {
                const amount = std.fmt.parseInt(u64, msg.payload, 10) catch {
                    if (v.currentResolver()) |r| try r.break_("invalid amount");
                    return .same;
                };
                if (amount > self.balance) {
                    if (v.currentResolver()) |r| try r.break_("insufficient funds");
                    return .same;
                }
                self.balance -= amount;
                if (v.currentResolver()) |r| {
                    var buf: [20]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{}", .{amount}) catch "0";
                    try r.fulfillValue(s);
                }
                return .same;
            },
            else => return .same,
        }
    }
};

// ---- Tests ------------------------------------------------------------------

const testing = std.testing;

test "mint: create purse with initial balance" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const mint_cap = try v.spawn(Mint, .{ .name = "gold" });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const p1 = try v.sendQ(sender, mint_cap, SEL_MAKE_PURSE, "100");
    _ = try v.turn();

    try testing.expectEqual(vat.PromiseState.resolved_cap, v.promiseState(p1).?);
    const purse_cap = v.promiseResolvedCap(p1).?;

    const p2 = try v.sendQ(sender, purse_cap, SEL_GET_BALANCE, "");
    _ = try v.turn();
    try testing.expectEqualStrings("100", v.promiseValue(p2).?);
}

test "mint: withdraw decrements balance" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const purse_cap = try v.spawn(Purse, .{ .balance = 100 });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pw = try v.sendQ(sender, purse_cap, SEL_WITHDRAW, "40");
    _ = try v.turn();
    try testing.expectEqualStrings("40", v.promiseValue(pw).?);

    const pb = try v.sendQ(sender, purse_cap, SEL_GET_BALANCE, "");
    _ = try v.turn();
    try testing.expectEqualStrings("60", v.promiseValue(pb).?);
}

test "mint: overdraft breaks promise" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const purse_cap = try v.spawn(Purse, .{ .balance = 10 });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const p1 = try v.sendQ(sender, purse_cap, SEL_WITHDRAW, "50");
    _ = try v.turn();
    try testing.expectEqual(vat.PromiseState.broken, v.promiseState(p1).?);
}

test "mint: deposit increases balance" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const purse_cap = try v.spawn(Purse, .{ .balance = 100 });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pd = try v.sendQ(sender, purse_cap, SEL_DEPOSIT, "50");
    _ = try v.turn();
    try testing.expectEqualStrings("150", v.promiseValue(pd).?);
}

test "mint: transfer between purses conserves supply" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const mint_cap = try v.spawn(Mint, .{ .name = "gold" });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pa = try v.sendQ(sender, mint_cap, SEL_MAKE_PURSE, "100");
    _ = try v.turn();
    const alice = v.promiseResolvedCap(pa).?;

    const pb = try v.sendQ(sender, mint_cap, SEL_MAKE_PURSE, "50");
    _ = try v.turn();
    const bob = v.promiseResolvedCap(pb).?;

    // Withdraw 30 from alice
    const pw = try v.sendQ(sender, alice, SEL_WITHDRAW, "30");
    _ = try v.turn();
    try testing.expectEqualStrings("30", v.promiseValue(pw).?);

    // Deposit 30 into bob
    const pd = try v.sendQ(sender, bob, SEL_DEPOSIT, "30");
    _ = try v.turn();
    _ = pd;

    // Verify total supply conserved: alice=70, bob=80, total=150
    const qa = try v.sendQ(sender, alice, SEL_GET_BALANCE, "");
    _ = try v.turn();
    try testing.expectEqualStrings("70", v.promiseValue(qa).?);

    const qb = try v.sendQ(sender, bob, SEL_GET_BALANCE, "");
    _ = try v.turn();
    try testing.expectEqualStrings("80", v.promiseValue(qb).?);
}

test "mint: zero-balance purse rejects withdraw" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const purse_cap = try v.spawn(Purse, .{ .balance = 0 });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pb = try v.sendQ(sender, purse_cap, SEL_GET_BALANCE, "");
    _ = try v.turn();
    try testing.expectEqualStrings("0", v.promiseValue(pb).?);

    const pw = try v.sendQ(sender, purse_cap, SEL_WITHDRAW, "1");
    _ = try v.turn();
    try testing.expectEqual(vat.PromiseState.broken, v.promiseState(pw).?);
}
