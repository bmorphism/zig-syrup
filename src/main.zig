const std = @import("std");
const syrup = @import("syrup.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const stdout = std.io.getStdOut().writer();

    // Read input from file or stdin
    var args = std.process.args();
    _ = args.next(); // skip program name

    const input = if (args.next()) |path| blk: {
        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();
        break :blk try file.readToEndAlloc(allocator, 1024 * 1024);
    } else blk: {
        break :blk try std.io.getStdIn().readToEndAlloc(allocator, 1024 * 1024);
    };
    defer allocator.free(input);

    try stdout.print("Input: {d} bytes\n", .{input.len});

    // Decode
    var decoder = syrup.Decoder.init(allocator, input);
    const value = decoder.decode() catch |err| {
        try stdout.print("Decode error: {s}\n", .{@errorName(err)});
        return;
    };
    defer value.deinit(allocator);

    // Stats
    switch (value) {
        .list => |items| {
            try stdout.print("Decoded: list of {d} items\n", .{items.len});

            // Count record types
            var records: usize = 0;
            for (items) |item| {
                switch (item) {
                    .record => records += 1,
                    else => {},
                }
            }
            try stdout.print("Records: {d}\n", .{records});

            // Print first 5
            if (items.len > 0) {
                try stdout.print("\nFirst 5 records:\n", .{});
                for (items[0..@min(5, items.len)]) |item| {
                    switch (item) {
                        .record => |rec| {
                            // Print label
                            switch (rec.label.*) {
                                .symbol => |s| try stdout.print("  <{s}", .{s}),
                                else => try stdout.print("  <??", .{}),
                            }
                            // Print first string field (the word name)
                            for (rec.fields) |field| {
                                switch (field) {
                                    .string => |s| {
                                        try stdout.print(" \"{s}\"", .{s});
                                        break;
                                    },
                                    else => {},
                                }
                            }
                            try stdout.print(">\n", .{});
                        },
                        else => {},
                    }
                }
            }

            // Re-encode to verify roundtrip
            var encoder = syrup.Encoder.init(allocator);
            defer encoder.deinit();
            try encoder.encode(value);
            const reencoded = encoder.result();

            try stdout.print("\nRoundtrip: {d} bytes\n", .{reencoded.len});
            if (std.mem.eql(u8, input, reencoded)) {
                try stdout.print("ROUNDTRIP OK — bitwise identical\n", .{});
            } else {
                try stdout.print("ROUNDTRIP MISMATCH — {d} vs {d} bytes\n", .{ input.len, reencoded.len });
            }
        },
        else => {
            try stdout.print("Decoded: not a list\n", .{});
        },
    }
}
