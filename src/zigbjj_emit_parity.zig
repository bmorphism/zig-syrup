//! Standalone CLI: emit parity test cases as JSONL on stdout.
//!
//!   zig run src/zigbjj_emit_parity.zig -- N SEED_BASE
//!
//! N defaults to 1000, SEED_BASE to 0xCAFE.

const std = @import("std");
const parity = @import("zigbjj_parity.zig");

const MainInit = if (@hasDecl(std.process, "Init")) std.process.Init else void;

pub const main = if (@hasDecl(std.process, "Init")) main16 else main15;

fn main15() !void {
    const Gpa = if (comptime @hasDecl(std.heap, "GeneralPurposeAllocator"))
        std.heap.GeneralPurposeAllocator(.{})
    else
        std.heap.DebugAllocator(.{});
    var gpa = Gpa{};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const json = try emitFromArgs(alloc, args);
    defer alloc.free(json);
    try writeStdout15(json);
}

fn main16(init: MainInit) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const json = try emitFromArgs(init.gpa, args);
    defer init.gpa.free(json);
    try writeStdout16(init.io, json);
}

fn emitFromArgs(alloc: std.mem.Allocator, args: []const []const u8) ![]u8 {
    const n: usize = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 1000;
    const seed_base: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0xCAFE;

    return try parity.emitCasesJsonl(alloc, n, seed_base);
}

fn writeStdout15(json: []const u8) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = std.fs.File.stdout().writer(&stdout_buf);
    try stdout_w.interface.writeAll(json);
    try stdout_w.interface.flush();
}

fn writeStdout16(io: std.Io, json: []const u8) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout_w.interface.writeAll(json);
    try stdout_w.interface.flush();
}
