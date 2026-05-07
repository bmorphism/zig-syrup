//! Stellogen Evaluator - Process chaining and macro expansion
//! Implements (process c1 c2 ...) and (macro ...) semantics

const std = @import("std");
const ast = @import("ast.zig");
const executor = @import("executor.zig");

const Term = ast.Term;
const Ray = ast.Ray;
const Star = ast.Star;
const Constellation = ast.Constellation;
const Expr = ast.Expr;

pub const EvalError = error{
    UndefinedMacro,
    ArityMismatch,
    ProcessEmpty,
    OutOfMemory,
    NoInteraction,
    Contradiction,
};

/// Macro environment: name → (params, body)
pub const MacroEntry = struct {
    name: []const u8,
    params: []const []const u8,
    body: []const Expr,
};

/// Evaluation context with definitions and macros
pub const EvalContext = struct {
    allocator: std.mem.Allocator,
    defs: std.StringHashMapUnmanaged(Expr),
    macros: std.ArrayListUnmanaged(MacroEntry),

    pub fn init(allocator: std.mem.Allocator) EvalContext {
        return .{
            .allocator = allocator,
            .defs = std.StringHashMapUnmanaged(Expr){},
            .macros = std.ArrayListUnmanaged(MacroEntry).empty,
        };
    }

    pub fn deinit(self: *EvalContext) void {
        self.defs.deinit(self.allocator);
        self.macros.deinit(self.allocator);
    }

    pub fn addDef(self: *EvalContext, name: []const u8, value: Expr) !void {
        try self.defs.put(self.allocator, name, value);
    }

    pub fn addMacro(self: *EvalContext, entry: MacroEntry) !void {
        try self.macros.append(self.allocator, entry);
    }

    pub fn lookupDef(self: *const EvalContext, name: []const u8) ?Expr {
        return self.defs.get(name);
    }

    pub fn lookupMacro(self: *const EvalContext, name: []const u8) ?MacroEntry {
        // Last definition wins (allows overriding)
        var result: ?MacroEntry = null;
        for (self.macros.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                result = entry;
            }
        }
        return result;
    }
};

/// Execute a process chain: evaluate each step, merge result into next
/// (process c1 c2 ...) → exec(c1), merge into c2, exec(c2), ...
pub fn executeProcess(
    allocator: std.mem.Allocator,
    steps: []const Expr,
    linear: bool,
) EvalError!Constellation {
    if (steps.len == 0) return EvalError.ProcessEmpty;

    // Start with the first step
    var current = try exprToConstellation(allocator, steps[0]);
    current = executor.execute(allocator, current, linear) catch |err| switch (err) {
        error.NoInteraction, error.ArityMismatch, error.OccursCheck, error.Clash => current,
        error.Contradiction => return EvalError.Contradiction,
        error.OutOfMemory => return EvalError.OutOfMemory,
    };

    // Chain through remaining steps
    for (steps[1..]) |step| {
        const next = try exprToConstellation(allocator, step);
        current = try mergeConstellations(allocator, current, next);
        current = executor.execute(allocator, current, linear) catch |err| switch (err) {
            error.NoInteraction, error.ArityMismatch, error.OccursCheck, error.Clash => current,
            error.Contradiction => return EvalError.Contradiction,
            error.OutOfMemory => return EvalError.OutOfMemory,
        };
    }

    return current;
}

/// Merge two constellations: result stars from first + all stars from second
fn mergeConstellations(
    allocator: std.mem.Allocator,
    first: Constellation,
    second: Constellation,
) !Constellation {
    var merged = std.ArrayListUnmanaged(Star).empty;
    defer merged.deinit(allocator);

    for (first.stars) |star| {
        try merged.append(allocator, star);
    }
    for (second.stars) |star| {
        try merged.append(allocator, star);
    }

    return Constellation{
        .stars = try allocator.dupe(Star, merged.items),
    };
}

/// Convert an Expr to a Constellation for execution
fn exprToConstellation(allocator: std.mem.Allocator, expr: Expr) !Constellation {
    return switch (expr) {
        .constellation => |c| c,
        .star => |s| Constellation{
            .stars = try allocator.dupe(Star, &.{s}),
        },
        .raw => |t| Constellation{
            .stars = try allocator.dupe(Star, &.{
                Star{
                    .content = try allocator.dupe(Ray, &.{t}),
                    .is_state = true,
                },
            }),
        },
        .focus => |e| blk: {
            const inner = try exprToConstellation(allocator, e.*);
            // Mark all stars as states
            var stars = std.ArrayListUnmanaged(Star).empty;
            defer stars.deinit(allocator);
            for (inner.stars) |star| {
                try stars.append(allocator, .{
                    .content = star.content,
                    .bans = star.bans,
                    .is_state = true,
                });
            }
            break :blk Constellation{
                .stars = try allocator.dupe(Star, stars.items),
            };
        },
        else => Constellation{ .stars = &.{} },
    };
}

/// Substitute variables in an expression
/// For macro expansion: replace parameter names with argument values
pub fn substituteInTerm(
    allocator: std.mem.Allocator,
    term: Term,
    params: []const []const u8,
    args: []const Term,
) !Term {
    return switch (term) {
        .variable => |v| {
            // Check if variable matches a macro parameter
            for (params, 0..) |p, i| {
                if (std.mem.eql(u8, v.name, p) and i < args.len) {
                    return args[i];
                }
            }
            return term;
        },
        .function => |f| {
            if (f.args.len == 0) return term;
            var new_args = try allocator.alloc(Term, f.args.len);
            for (f.args, 0..) |arg, i| {
                new_args[i] = try substituteInTerm(allocator, arg, params, args);
            }
            return .{
                .function = .{
                    .id = f.id,
                    .args = new_args,
                },
            };
        },
    };
}

/// Substitute in a star
pub fn substituteInStar(
    allocator: std.mem.Allocator,
    star: Star,
    params: []const []const u8,
    args: []const Term,
) !Star {
    var new_content = try allocator.alloc(Ray, star.content.len);
    for (star.content, 0..) |ray, i| {
        new_content[i] = try substituteInTerm(allocator, ray, params, args);
    }
    return Star{
        .content = new_content,
        .bans = star.bans,
        .is_state = star.is_state,
    };
}

/// Substitute in a constellation
pub fn substituteInConstellation(
    allocator: std.mem.Allocator,
    constellation: Constellation,
    params: []const []const u8,
    args: []const Term,
) !Constellation {
    var new_stars = try allocator.alloc(Star, constellation.stars.len);
    for (constellation.stars, 0..) |star, i| {
        new_stars[i] = try substituteInStar(allocator, star, params, args);
    }
    return Constellation{ .stars = new_stars };
}

/// Evaluate a program: process defs, macros, and execute expressions
pub fn evalProgram(
    allocator: std.mem.Allocator,
    exprs: []const Expr,
) !struct { results: []const Constellation, ctx: EvalContext } {
    var ctx = EvalContext.init(allocator);
    var results = std.ArrayListUnmanaged(Constellation).empty;
    defer results.deinit(allocator);

    for (exprs) |expr| {
        switch (expr) {
            .def => |d| {
                try ctx.addDef(d.name, d.value.*);
            },
            .macro_def => |m| {
                try ctx.addMacro(.{
                    .name = m.name,
                    .params = m.params,
                    .body = m.body,
                });
            },
            .exec => |e| {
                const constellation = try exprToConstellation(allocator, e.constellation.*);
                const result = executor.execute(allocator, constellation, e.linear) catch |err| switch (err) {
                    error.NoInteraction, error.ArityMismatch, error.OccursCheck, error.Clash => constellation,
                    error.Contradiction => return EvalError.Contradiction,
                    error.OutOfMemory => return EvalError.OutOfMemory,
                };
                try results.append(allocator, result);
            },
            .process => |steps| {
                const result = try executeProcess(allocator, steps, false);
                try results.append(allocator, result);
            },
            else => {},
        }
    }

    return .{
        .results = try allocator.dupe(Constellation, results.items),
        .ctx = ctx,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "process: single step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // (process {[+a] @[-a X]}) → X resolves, result is empty or ok
    const a_pos = ast.makeAtom(.pos, "a");
    const a_neg = ast.makeAtom(.neg, "a");
    const x = ast.makeVar("X");

    const c = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{a_pos}), .is_state = false },
            Star{ .content = try alloc.dupe(Ray, &.{ a_neg, x }), .is_state = true },
        }),
    };

    const steps = try alloc.dupe(Expr, &.{Expr{ .constellation = c }});
    const result = try executeProcess(alloc, steps, false);
    // After fusion: +a fuses with -a, leaving just X (unbound)
    try std.testing.expect(result.stars.len >= 1);
}

test "process: two-step chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Step 1: {[+a] @[-a +b]} → result has +b
    // Step 2: {[-b ok]} → merged with +b, fuses to ok
    const a_pos = ast.makeAtom(.pos, "a");
    const a_neg = ast.makeAtom(.neg, "a");
    const b_pos = ast.makeAtom(.pos, "b");
    const b_neg = ast.makeAtom(.neg, "b");
    const ok = ast.makeAtom(.null, "ok");

    const step1 = Expr{ .constellation = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{a_pos}), .is_state = false },
            Star{ .content = try alloc.dupe(Ray, &.{ a_neg, b_pos }), .is_state = true },
        }),
    } };

    const step2 = Expr{ .constellation = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{ b_neg, ok }), .is_state = false },
        }),
    } };

    const steps = try alloc.dupe(Expr, &.{ step1, step2 });
    const result = try executeProcess(alloc, steps, false);

    // After step 1: state has [+b]
    // After merge + step 2: +b fuses with -b, leaving [ok]
    try std.testing.expect(executor.hasOk(result));
}

test "process: empty returns error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const empty: []const Expr = &.{};
    const result = executeProcess(alloc, empty, false);
    try std.testing.expectError(EvalError.ProcessEmpty, result);
}

test "mergeConstellations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const a = ast.makeAtom(.pos, "a");
    const b = ast.makeAtom(.neg, "b");

    const c1 = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{a}), .is_state = true },
        }),
    };
    const c2 = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{b}), .is_state = false },
        }),
    };

    const merged = try mergeConstellations(alloc, c1, c2);
    try std.testing.expectEqual(@as(usize, 2), merged.stars.len);
}

test "substituteInTerm: variable replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const x = ast.makeVar("X");
    const a = ast.makeAtom(.null, "a");

    const result = try substituteInTerm(alloc, x, &.{"X"}, &.{a});
    try std.testing.expect(result.eql(a));
}

test "substituteInTerm: nested function" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const x = ast.makeVar("X");
    const a = ast.makeAtom(.null, "a");
    const f_x = try ast.makeFunc(alloc, .pos, "f", &.{x});

    const result = try substituteInTerm(alloc, f_x, &.{"X"}, &.{a});
    const expected = try ast.makeFunc(alloc, .pos, "f", &.{a});
    try std.testing.expect(result.eql(expected));
}

test "evalProgram: def and exec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const a_pos = ast.makeAtom(.pos, "a");
    const a_neg = ast.makeAtom(.neg, "a");
    const ok = ast.makeAtom(.null, "ok");

    const c = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{a_pos}), .is_state = false },
            Star{ .content = try alloc.dupe(Ray, &.{ a_neg, ok }), .is_state = true },
        }),
    };

    const inner = try alloc.create(Expr);
    inner.* = Expr{ .constellation = c };

    const program = try alloc.dupe(Expr, &.{
        Expr{ .exec = .{ .linear = false, .constellation = inner } },
    });

    var eval_result = try evalProgram(alloc, program);
    defer eval_result.ctx.deinit();

    try std.testing.expectEqual(@as(usize, 1), eval_result.results.len);
    try std.testing.expect(executor.hasOk(eval_result.results[0]));
}

test "exprToConstellation: raw term" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const a = ast.makeAtom(.pos, "a");
    const c = try exprToConstellation(alloc, Expr{ .raw = a });
    try std.testing.expectEqual(@as(usize, 1), c.stars.len);
    try std.testing.expect(c.stars[0].is_state);
}

test "exprToConstellation: star" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const a = ast.makeAtom(.pos, "a");
    const star = Star{ .content = try alloc.dupe(Ray, &.{a}), .is_state = false };
    const c = try exprToConstellation(alloc, Expr{ .star = star });
    try std.testing.expectEqual(@as(usize, 1), c.stars.len);
}

test "process: three-step pipeline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Step 1: a → b
    // Step 2: b → c
    // Step 3: c → ok
    const a_pos = ast.makeAtom(.pos, "a");
    const a_neg = ast.makeAtom(.neg, "a");
    const b_pos = ast.makeAtom(.pos, "b");
    const b_neg = ast.makeAtom(.neg, "b");
    const c_pos = ast.makeAtom(.pos, "c");
    const c_neg = ast.makeAtom(.neg, "c");
    const ok = ast.makeAtom(.null, "ok");

    const step1 = Expr{ .constellation = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{a_pos}), .is_state = false },
            Star{ .content = try alloc.dupe(Ray, &.{ a_neg, b_pos }), .is_state = true },
        }),
    } };
    const step2 = Expr{ .constellation = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{ b_neg, c_pos }), .is_state = false },
        }),
    } };
    const step3 = Expr{ .constellation = Constellation{
        .stars = try alloc.dupe(Star, &.{
            Star{ .content = try alloc.dupe(Ray, &.{ c_neg, ok }), .is_state = false },
        }),
    } };

    const steps = try alloc.dupe(Expr, &.{ step1, step2, step3 });
    const result = try executeProcess(alloc, steps, false);
    try std.testing.expect(executor.hasOk(result));
}

test "lexer: angle brackets" {
    const lexer = @import("lexer.zig");
    var lex = lexer.Lexer.init("<f a b>");
    const tok1 = lex.nextToken();
    try std.testing.expectEqual(lexer.TokenKind.langle, tok1.kind);
    const tok2 = lex.nextToken();
    try std.testing.expectEqualStrings("f", tok2.text);
    const tok3 = lex.nextToken();
    try std.testing.expectEqualStrings("a", tok3.text);
    const tok4 = lex.nextToken();
    try std.testing.expectEqualStrings("b", tok4.text);
    const tok5 = lex.nextToken();
    try std.testing.expectEqual(lexer.TokenKind.rangle, tok5.kind);
}

test "parser: stack notation <f a b>" {
    const parser_mod = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try parser_mod.parse(alloc, "<f a b>");
    try std.testing.expectEqual(@as(usize, 1), result.len);

    // <f a b> → f(a(b)) — right fold
    switch (result[0]) {
        .raw => |term| {
            switch (term) {
                .function => |f| {
                    try std.testing.expectEqualStrings("f", f.id.name);
                    try std.testing.expectEqual(@as(usize, 1), f.args.len);
                    // Inner should be a(b)
                    switch (f.args[0]) {
                        .function => |inner| {
                            try std.testing.expectEqualStrings("a", inner.id.name);
                            try std.testing.expectEqual(@as(usize, 1), inner.args.len);
                            // Innermost should be b (atom)
                            switch (inner.args[0]) {
                                .function => |leaf| {
                                    try std.testing.expectEqualStrings("b", leaf.id.name);
                                    try std.testing.expectEqual(@as(usize, 0), leaf.args.len);
                                },
                                else => unreachable,
                            }
                        },
                        else => unreachable,
                    }
                },
                else => unreachable,
            }
        },
        else => unreachable,
    }
}

test "parser: process expression" {
    const parser_mod = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try parser_mod.parse(alloc, "(process {[+a] @[-a +b]} {[-b ok]})");
    try std.testing.expectEqual(@as(usize, 1), result.len);
    switch (result[0]) {
        .process => |steps| {
            try std.testing.expectEqual(@as(usize, 2), steps.len);
        },
        else => unreachable,
    }
}

test "parser: macro definition" {
    const parser_mod = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try parser_mod.parse(alloc, "(macro (double X) [+f X] [-f X])");
    try std.testing.expectEqual(@as(usize, 1), result.len);
    switch (result[0]) {
        .macro_def => |m| {
            try std.testing.expectEqualStrings("double", m.name);
            try std.testing.expectEqual(@as(usize, 1), m.params.len);
            try std.testing.expectEqualStrings("X", m.params[0]);
            try std.testing.expectEqual(@as(usize, 2), m.body.len);
        },
        else => unreachable,
    }
}
