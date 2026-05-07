//! Cross-stack capability reference record.
//!
//! A CapRef ties the wire capability descriptor to the three integration
//! witnesses required by the OCapN stack contract:
//!
//!   <cap-ref wire secure-name color vat>
//!
//! - wire:        CapTP descriptor or sturdyref encoded as Syrup
//! - secure-name: magenc URI/CID or another content-addressed name
//! - color:       deterministic Gay.jl/leprechauns color token
//! - vat:         shepherd service name or browser vat id

const std = @import("std");
const syrup = @import("syrup");

pub const CapRef = struct {
    wire: syrup.Value,
    secure_name: []const u8,
    color: []const u8,
    vat: []const u8,

    pub fn toValue(self: CapRef, allocator: std.mem.Allocator) !syrup.Value {
        const label = try allocator.create(syrup.Value);
        label.* = syrup.Value.fromSymbol("cap-ref");

        const fields = try allocator.alloc(syrup.Value, 4);
        fields[0] = try cloneContainers(allocator, self.wire);
        fields[1] = syrup.Value.fromString(self.secure_name);
        fields[2] = syrup.Value.fromString(self.color);
        fields[3] = syrup.Value.fromString(self.vat);

        return syrup.Value.fromRecord(label, fields);
    }

    pub fn fromValue(value: syrup.Value) !CapRef {
        if (value != .record) return error.InvalidCapRef;

        const record = value.record;
        if (record.label.* != .symbol) return error.InvalidCapRef;
        if (!std.mem.eql(u8, record.label.symbol, "cap-ref")) return error.InvalidCapRef;
        if (record.fields.len != 4) return error.InvalidCapRef;

        return .{
            .wire = record.fields[0],
            .secure_name = try expectString(record.fields[1]),
            .color = try expectString(record.fields[2]),
            .vat = try expectString(record.fields[3]),
        };
    }
};

fn expectString(value: syrup.Value) ![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => error.InvalidCapRef,
    };
}

fn cloneContainers(allocator: std.mem.Allocator, value: syrup.Value) !syrup.Value {
    return switch (value) {
        .record => |record| blk: {
            const label = try allocator.create(syrup.Value);
            label.* = try cloneContainers(allocator, record.label.*);

            const fields = try allocator.alloc(syrup.Value, record.fields.len);
            for (record.fields, 0..) |field, i| {
                fields[i] = try cloneContainers(allocator, field);
            }
            break :blk syrup.Value.fromRecord(label, fields);
        },
        .list => |items| blk: {
            const cloned = try allocator.alloc(syrup.Value, items.len);
            for (items, 0..) |item, i| {
                cloned[i] = try cloneContainers(allocator, item);
            }
            break :blk syrup.Value.fromList(cloned);
        },
        .set => |items| blk: {
            const cloned = try allocator.alloc(syrup.Value, items.len);
            for (items, 0..) |item, i| {
                cloned[i] = try cloneContainers(allocator, item);
            }
            break :blk syrup.Value.fromSet(cloned);
        },
        .dictionary => |entries| blk: {
            const cloned = try allocator.alloc(syrup.Value.DictEntry, entries.len);
            for (entries, 0..) |entry, i| {
                cloned[i] = .{
                    .key = try cloneContainers(allocator, entry.key),
                    .value = try cloneContainers(allocator, entry.value),
                };
            }
            break :blk syrup.Value.fromDictionary(cloned);
        },
        .tagged => |tagged| blk: {
            const payload = try allocator.create(syrup.Value);
            payload.* = try cloneContainers(allocator, tagged.payload.*);
            break :blk syrup.Value.fromTagged(tagged.tag, payload);
        },
        .@"error" => |err| blk: {
            const data = try allocator.create(syrup.Value);
            data.* = try cloneContainers(allocator, err.data.*);
            break :blk syrup.Value.fromError(err.message, err.identifier, data);
        },
        else => value,
    };
}

test "CapRef encodes golden Syrup record" {
    const allocator = std.testing.allocator;

    const wire_label = syrup.Value.fromSymbol("desc:export");
    const wire_fields = [_]syrup.Value{syrup.Value.fromInteger(3)};
    const wire = syrup.Value.fromRecord(&wire_label, &wire_fields);

    const cap_ref = CapRef{
        .wire = wire,
        .secure_name = "m",
        .color = "#010203",
        .vat = "v",
    };

    const value = try cap_ref.toValue(allocator);
    defer value.deinitContainers(allocator);

    const bytes = try value.encodeAlloc(allocator);
    defer allocator.free(bytes);

    try std.testing.expectEqualStrings("<7'cap-ref<11'desc:export3+>1\"m7\"#0102031\"v>", bytes);
}

test "CapRef parses borrowed Syrup record" {
    const allocator = std.testing.allocator;
    const bytes = "<7'cap-ref<11'desc:export3+>1\"m7\"#0102031\"v>";

    var parser = syrup.Parser.init(bytes, allocator);
    var value = try parser.parse();
    defer value.deinitContainers(allocator);

    const cap_ref = try CapRef.fromValue(value);
    try std.testing.expectEqualStrings("m", cap_ref.secure_name);
    try std.testing.expectEqualStrings("#010203", cap_ref.color);
    try std.testing.expectEqualStrings("v", cap_ref.vat);

    try std.testing.expect(cap_ref.wire == .record);
    try std.testing.expectEqualStrings("desc:export", cap_ref.wire.record.label.symbol);
    try std.testing.expectEqual(@as(i64, 3), cap_ref.wire.record.fields[0].integer);
}

test "CapRef rejects wrong shape" {
    try std.testing.expectError(error.InvalidCapRef, CapRef.fromValue(syrup.Value.fromInteger(1)));
}
