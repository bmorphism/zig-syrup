//! greeter.zig — the canonical "hello world" Goblins actor.
//!
//! Spritely Goblins example 1: a Greeter is an actor that accepts a name
//! (selector 0 = "greet") and replies with "Hello, <name>!" via a promise.
//!
//! This is the entry-point example from the Spritely Goblins tutorial,
//! translated to zig-syrup's vat.zig runtime. It demonstrates:
//!
//!   1. Actor spawn via `vat.spawn(Greeter, .{...})`
//!   2. Eventual send via `vat.sendQ` (Goblins `<-`)
//!   3. Promise resolution via `Resolver.fulfillValue`
//!   4. Comptime SELECTORS for POLA (only selector 0 accepted)
//!   5. GF(3) trit assignment (ERGODIC — a stateless service)

const std = @import("std");
const cap = @import("cap.zig");
const vat = @import("vat.zig");

const SEL_GREET: vat.Selector = 0;

pub const Greeter = struct {
    prefix: []const u8,

    pub const TRIT: i8 = 0; // ERGODIC — stateless service
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{SEL_GREET});

    pub fn handle(self: *Greeter, v: *vat.Vat, msg: vat.Message) !vat.Become {
        switch (msg.selector) {
            SEL_GREET => {
                const resolver = v.currentResolver() orelse return .same;
                // Build "Hello, <name>!" reply
                var buf: [256]u8 = undefined;
                const reply = std.fmt.bufPrint(&buf, "{s}, {s}!", .{
                    self.prefix,
                    msg.payload,
                }) catch "Hello!";
                try resolver.fulfillValue(reply);
                return .same;
            },
            else => return .same,
        }
    }
};

/// Cell — mutable state actor (Goblins `make-cell` / `define-cell`).
/// Selector 0 = get (returns current value), selector 1 = set (stores payload).
pub const Cell = struct {
    value: []u8,
    alloc: std.mem.Allocator,

    pub const TRIT: i8 = 0;
    pub const SELECTORS: cap.SelectorMask = cap.maskOf(&.{ 0, 1 });
    pub const SEL_GET: vat.Selector = 0;
    pub const SEL_SET: vat.Selector = 1;

    pub fn handle(self: *Cell, v: *vat.Vat, msg: vat.Message) !vat.Become {
        switch (msg.selector) {
            SEL_GET => {
                if (v.currentResolver()) |resolver| {
                    try resolver.fulfillValue(self.value);
                }
                return .same;
            },
            SEL_SET => {
                const new = try self.alloc.dupe(u8, msg.payload);
                self.alloc.free(self.value);
                self.value = new;
                if (v.currentResolver()) |resolver| {
                    try resolver.fulfillValue("ok");
                }
                return .same;
            },
            else => return .same,
        }
    }

    pub fn deinit(self: *Cell, alloc: std.mem.Allocator) void {
        self.alloc.free(self.value);
        _ = alloc;
    }
};

// ---- Tests ------------------------------------------------------------------

const testing = std.testing;

test "greeter: greet returns prefixed hello" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const greeter_cap = try v.spawn(Greeter, .{ .prefix = "Hello" });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pid = try v.sendQ(sender, greeter_cap, SEL_GREET, "Alice");
    _ = try v.turn();

    try testing.expectEqual(vat.PromiseState.resolved_value, v.promiseState(pid).?);
    try testing.expectEqualStrings("Hello, Alice!", v.promiseValue(pid).?);
}

test "greeter: custom prefix" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const greeter_cap = try v.spawn(Greeter, .{ .prefix = "Howdy" });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const pid = try v.sendQ(sender, greeter_cap, SEL_GREET, "Bob");
    _ = try v.turn();

    try testing.expectEqualStrings("Howdy, Bob!", v.promiseValue(pid).?);
}

test "greeter: POLA rejects unknown selector" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const greeter_cap = try v.spawn(Greeter, .{ .prefix = "Hello" });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    const err = v.send(sender, greeter_cap, 5, "Eve");
    try testing.expectError(error.FacetDenies, err);
}

test "cell: get returns current value, set updates it" {
    const alloc = testing.allocator;
    var v = vat.Vat.init(alloc, 1);
    defer v.deinit();

    const initial = try alloc.dupe(u8, "zero");
    const cell_cap = try v.spawn(Cell, .{ .value = initial, .alloc = alloc });
    const sender = cap.Capability{ .target = cap.pack(1, 99), .sender = 0, .facet = cap.FACET_FULL };

    // get
    const p1 = try v.sendQ(sender, cell_cap, Cell.SEL_GET, "");
    _ = try v.turn();
    try testing.expectEqualStrings("zero", v.promiseValue(p1).?);

    // set
    const p2 = try v.sendQ(sender, cell_cap, Cell.SEL_SET, "one");
    _ = try v.turn();
    try testing.expectEqualStrings("ok", v.promiseValue(p2).?);

    // get again
    const p3 = try v.sendQ(sender, cell_cap, Cell.SEL_GET, "");
    _ = try v.turn();
    try testing.expectEqualStrings("one", v.promiseValue(p3).?);
}
