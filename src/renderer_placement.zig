//! Renderer placement type system for tree-diffused rendering.
//!
//! This extends Moose-style runtime placement from compute hosts to renderers:
//! a tile can be placed on a terminal, GPU, browser, or agent context. The
//! agent-context renderer is a structural renderer: it emits compact text for
//! an LLM context window while preserving tile identity, parentage, type, clock,
//! and content address.

const std = @import("std");
const syrup = @import("syrup");
const datagram = @import("datagram_trit_flick");

pub const RendererPlacement = enum(u8) {
    TerminalRenderer = 0,
    GPURenderer = 1,
    BrowserRenderer = 2,
    AgentContextRenderer = 3,

    pub fn preservesStructure(self: RendererPlacement) bool {
        return switch (self) {
            .TerminalRenderer => true,
            .BrowserRenderer => true,
            .AgentContextRenderer => true,
            .GPURenderer => false,
        };
    }

    pub fn acceptsDatagrams(self: RendererPlacement) bool {
        return switch (self) {
            .TerminalRenderer, .GPURenderer, .BrowserRenderer => true,
            .AgentContextRenderer => false,
        };
    }

    pub fn fanoutHint(self: RendererPlacement) u16 {
        return switch (self) {
            .TerminalRenderer => 256,
            .GPURenderer => 4096,
            .BrowserRenderer => 1024,
            .AgentContextRenderer => 64,
        };
    }
};

pub const TileKind = enum(u8) {
    TextCell = 0,
    GlyphRun = 1,
    ImageRegion = 2,
    SemanticNode = 3,
    AgentNote = 4,
};

pub const PlacementError = error{
    IncompatiblePlacement,
    InvalidTreeEdge,
    BufferTooSmall,
    OutOfBounds,
    ResourceContest,
};

pub const OrgCategory = enum(u8) {
    TerminalTile = 0,
    GPUTile = 1,
    BrowserTile = 2,
    AgentContextTile = 3,

    pub fn name(self: OrgCategory) []const u8 {
        return switch (self) {
            .TerminalTile => "render-terminal",
            .GPUTile => "render-gpu",
            .BrowserTile => "render-browser",
            .AgentContextTile => "render-agent-context",
        };
    }
};

pub const TernaryCoinMode = enum(u1) {
    balanced = 0,
    unbalanced = 1,
};

pub const TernaryFace = enum(i2) {
    minus = -1,
    zero = 0,
    plus = 1,

    pub fn fromResidue(residue: u2) TernaryFace {
        return switch (residue) {
            0 => .zero,
            1 => .plus,
            2 => .minus,
            else => unreachable,
        };
    }

    pub fn balancedValue(self: TernaryFace) i2 {
        return @intFromEnum(self);
    }

    pub fn unbalancedValue(self: TernaryFace) u2 {
        return switch (self) {
            .zero => 0,
            .plus => 1,
            .minus => 2,
        };
    }

    pub fn terminalGlyph(self: TernaryFace, mode: TernaryCoinMode) u8 {
        return switch (mode) {
            .balanced => switch (self) {
                .minus => '-',
                .zero => '0',
                .plus => '+',
            },
            .unbalanced => switch (self) {
                .zero => '0',
                .plus => '1',
                .minus => '2',
            },
        };
    }
};

pub const ResourceClass = enum(u8) {
    terminal_cell_plane = 0,
    gpu_buffer_slice = 1,
    browser_dom_subtree = 2,
    agent_context_span = 3,
};

pub const TerminalCell = struct {
    row: u16,
    col: u16,
    plane: u8 = 0,

    pub fn address(self: TerminalCell) u64 {
        return (@as(u64, self.row) << 40) |
            (@as(u64, self.col) << 24) |
            (@as(u64, self.plane) << 16);
    }
};

pub const TileResourceClaim = struct {
    class: ResourceClass,
    owner_tile_id: u64,
    address: u64,
    shard: u16,
    generation: u64,
    bytes_hint: u32,

    /// Contention is toxic only when two writes claim the same resource address
    /// in the same generation. Shards are scheduling affinity, not locks.
    pub fn contests(a: TileResourceClaim, b: TileResourceClaim) bool {
        return a.class == b.class and
            a.address == b.address and
            a.generation == b.generation;
    }
};

pub const TileCoin = struct {
    tile_id: u64,
    entropy: u64,
    mode: TernaryCoinMode,
    face: TernaryFace,
    renderer: RendererPlacement,
    org_category: OrgCategory,
    resource: TileResourceClaim,
};

pub const TreeTile = struct {
    id: u64,
    parent_id: ?u64,
    depth: u16,
    kind: TileKind,
    renderer: RendererPlacement,
    tick: i64,
    payload_hash: u64,
    child_count: u16,

    pub fn root(id: u64, kind: TileKind, renderer: RendererPlacement, tick: i64, payload_hash: u64) TreeTile {
        return .{
            .id = id,
            .parent_id = null,
            .depth = 0,
            .kind = kind,
            .renderer = renderer,
            .tick = tick,
            .payload_hash = payload_hash,
            .child_count = 0,
        };
    }

    pub fn childOf(parent: TreeTile, id: u64, kind: TileKind, renderer: RendererPlacement, tick: i64, payload_hash: u64) TreeTile {
        return .{
            .id = id,
            .parent_id = parent.id,
            .depth = parent.depth + 1,
            .kind = kind,
            .renderer = renderer,
            .tick = tick,
            .payload_hash = payload_hash,
            .child_count = 0,
        };
    }
};

pub fn flipTileCoin(tile: TreeTile, seed: u64, shard_count: u16, mode: TernaryCoinMode) TileCoin {
    return flipTileCoinAt(tile, seed, shard_count, mode, defaultResourceAddress(tile));
}

pub fn flipTerminalTileCoin(tile: TreeTile, seed: u64, shard_count: u16, mode: TernaryCoinMode, cell: TerminalCell) TileCoin {
    var coin = flipTileCoinAt(tile, seed, shard_count, mode, cell.address());
    coin.resource.class = .terminal_cell_plane;
    coin.resource.bytes_hint = 1;
    return coin;
}

fn flipTileCoinAt(tile: TreeTile, seed: u64, shard_count: u16, mode: TernaryCoinMode, address: u64) TileCoin {
    const entropy = tileEntropy(tile, seed);
    const safe_shards: u16 = if (shard_count == 0) 1 else shard_count;
    return .{
        .tile_id = tile.id,
        .entropy = entropy,
        .mode = mode,
        .face = TernaryFace.fromResidue(@intCast(entropy % 3)),
        .renderer = tile.renderer,
        .org_category = orgCategoryFor(tile.renderer),
        .resource = .{
            .class = resourceClassFor(tile.renderer),
            .owner_tile_id = tile.id,
            .address = address,
            .shard = @intCast(entropy % safe_shards),
            .generation = @as(u64, @bitCast(tile.tick)),
            .bytes_hint = bytesHintFor(tile.kind, tile.renderer),
        },
    };
}

fn defaultResourceAddress(tile: TreeTile) u64 {
    return tile.id;
}

pub const TerminalTileWrite = struct {
    tile_id: u64,
    cell: TerminalCell,
    coin: TileCoin,
    glyph: u8,
    org_category: OrgCategory,

    pub fn fromTile(tile: TreeTile, seed: u64, shard_count: u16, mode: TernaryCoinMode, cell: TerminalCell) TerminalTileWrite {
        const coin = flipTerminalTileCoin(tile, seed, shard_count, mode, cell);
        return .{
            .tile_id = tile.id,
            .cell = cell,
            .coin = coin,
            .glyph = coin.face.terminalGlyph(mode),
            .org_category = coin.org_category,
        };
    }

    pub fn contests(a: TerminalTileWrite, b: TerminalTileWrite) bool {
        return TileResourceClaim.contests(a.coin.resource, b.coin.resource);
    }
};

pub fn composeTerminalCoins(coins: []const TileCoin, out: []u8) PlacementError![]const u8 {
    if (out.len < coins.len) return error.BufferTooSmall;
    for (coins, 0..) |coin, i| {
        out[i] = coin.face.terminalGlyph(coin.mode);
    }
    return out[0..coins.len];
}

pub fn composeTerminalWrites(writes: []const TerminalTileWrite, width: u16, height: u16, out: []u8) PlacementError![]const u8 {
    const len = @as(usize, width) * @as(usize, height);
    if (out.len < len) return error.BufferTooSmall;
    @memset(out[0..len], ' ');

    for (writes, 0..) |write, i| {
        if (write.cell.row >= height or write.cell.col >= width) return error.OutOfBounds;
        for (writes[0..i]) |prior| {
            if (write.contests(prior)) return error.ResourceContest;
        }

        const index = @as(usize, write.cell.row) * @as(usize, width) + @as(usize, write.cell.col);
        out[index] = write.glyph;
    }

    return out[0..len];
}

pub fn renderOrgCategoryLine(write: TerminalTileWrite, out: []u8) ![]const u8 {
    return std.fmt.bufPrint(
        out,
        "#+CATEGORY: {s}\ntile={d} row={d} col={d} plane={d} trit={d} mode={s}",
        .{
            write.org_category.name(),
            write.tile_id,
            write.cell.row,
            write.cell.col,
            write.cell.plane,
            write.coin.face.balancedValue(),
            @tagName(write.coin.mode),
        },
    );
}

pub const RenderPatch = struct {
    pub const syrup_label = "render:placement-patch";

    tile_id: u64,
    parent_id: u64,
    depth: u16,
    source: RendererPlacement,
    target: RendererPlacement,
    kind: TileKind,
    tick: i64,
    trit: datagram.Trit,
    child_count: u16,
    payload_hash: u64,
    placement_hash: u64,

    pub fn fromTile(tile: TreeTile, target: RendererPlacement) PlacementError!RenderPatch {
        if (!canCompose(tile.renderer, target)) return error.IncompatiblePlacement;
        return .{
            .tile_id = tile.id,
            .parent_id = tile.parent_id orelse 0,
            .depth = tile.depth,
            .source = tile.renderer,
            .target = target,
            .kind = tile.kind,
            .tick = tile.tick,
            .trit = datagram.tritForTick(tile.tick),
            .child_count = tile.child_count,
            .payload_hash = tile.payload_hash,
            .placement_hash = placementHash(tile.renderer, target, tile.payload_hash),
        };
    }

    pub fn toSyrup(self: RenderPatch, allocator: std.mem.Allocator) !syrup.Value {
        return syrup.serialize(RenderPatch, self, allocator);
    }

    pub fn contentAddress(self: RenderPatch) u64 {
        var h: u64 = 0xcbf29ce484222325;
        hashU64(&h, self.tile_id);
        hashU64(&h, self.parent_id);
        hashU64(&h, self.depth);
        hashU64(&h, @intFromEnum(self.source));
        hashU64(&h, @intFromEnum(self.target));
        hashU64(&h, @intFromEnum(self.kind));
        hashU64(&h, @as(u64, @bitCast(self.tick)));
        hashU64(&h, @intFromEnum(self.trit));
        hashU64(&h, self.child_count);
        hashU64(&h, self.payload_hash);
        hashU64(&h, self.placement_hash);
        return h;
    }

    pub fn toDatagram(self: RenderPatch, connection_id: u64, path_id: u32, nonce: u64, cost: u32) !datagram.DatagramTick {
        return datagram.DatagramTick.init(
            connection_id,
            path_id,
            nonce,
            self.tick,
            payloadKindFor(self.target, self.kind),
            cost,
            std.mem.asBytes(&self.contentAddress()),
        );
    }

    pub fn renderAgentContext(self: RenderPatch, out: []u8) ![]const u8 {
        if (self.target != .AgentContextRenderer) return error.IncompatiblePlacement;
        return std.fmt.bufPrint(
            out,
            "tile={d} parent={d} depth={d} kind={s} source={s} target={s} tick={d} trit={d} children={d} payload=0x{x} placement=0x{x}",
            .{
                self.tile_id,
                self.parent_id,
                self.depth,
                @tagName(self.kind),
                @tagName(self.source),
                @tagName(self.target),
                self.tick,
                self.trit.toInt(),
                self.child_count,
                self.payload_hash,
                self.placement_hash,
            },
        );
    }
};

pub fn chooseRenderer(kind: TileKind, inspectable: bool, high_bandwidth: bool) RendererPlacement {
    if (inspectable or kind == .SemanticNode or kind == .AgentNote) return .AgentContextRenderer;
    if (high_bandwidth or kind == .ImageRegion) return .GPURenderer;
    if (kind == .GlyphRun) return .BrowserRenderer;
    return .TerminalRenderer;
}

pub fn orgCategoryFor(renderer: RendererPlacement) OrgCategory {
    return switch (renderer) {
        .TerminalRenderer => .TerminalTile,
        .GPURenderer => .GPUTile,
        .BrowserRenderer => .BrowserTile,
        .AgentContextRenderer => .AgentContextTile,
    };
}

pub fn canCompose(source: RendererPlacement, target: RendererPlacement) bool {
    if (source == target) return true;
    return switch (source) {
        .TerminalRenderer => target == .BrowserRenderer or target == .AgentContextRenderer,
        .BrowserRenderer => target == .GPURenderer or target == .AgentContextRenderer,
        .GPURenderer => target == .BrowserRenderer,
        .AgentContextRenderer => false,
    };
}

pub fn diffuse(parent: TreeTile, child: TreeTile, target: RendererPlacement) PlacementError!RenderPatch {
    if (child.parent_id == null or child.parent_id.? != parent.id or child.depth != parent.depth + 1) {
        return error.InvalidTreeEdge;
    }
    return RenderPatch.fromTile(child, target);
}

fn payloadKindFor(renderer: RendererPlacement, kind: TileKind) datagram.PayloadKind {
    return switch (renderer) {
        .TerminalRenderer => .terminal_cell,
        .GPURenderer => .media_frame,
        .BrowserRenderer => if (kind == .ImageRegion) .media_frame else .terminal_cell,
        .AgentContextRenderer => .pressure,
    };
}

fn resourceClassFor(renderer: RendererPlacement) ResourceClass {
    return switch (renderer) {
        .TerminalRenderer => .terminal_cell_plane,
        .GPURenderer => .gpu_buffer_slice,
        .BrowserRenderer => .browser_dom_subtree,
        .AgentContextRenderer => .agent_context_span,
    };
}

fn bytesHintFor(kind: TileKind, renderer: RendererPlacement) u32 {
    return switch (renderer) {
        .TerminalRenderer => switch (kind) {
            .TextCell => 1,
            .GlyphRun => 64,
            else => 128,
        },
        .GPURenderer => switch (kind) {
            .ImageRegion => 4096,
            else => 1024,
        },
        .BrowserRenderer => 512,
        .AgentContextRenderer => 256,
    };
}

fn tileEntropy(tile: TreeTile, seed: u64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    hashU64(&h, seed);
    hashU64(&h, tile.id);
    hashU64(&h, tile.parent_id orelse 0);
    hashU64(&h, tile.depth);
    hashU64(&h, @intFromEnum(tile.kind));
    hashU64(&h, @intFromEnum(tile.renderer));
    hashU64(&h, @as(u64, @bitCast(tile.tick)));
    hashU64(&h, tile.payload_hash);
    return h;
}

fn placementHash(source: RendererPlacement, target: RendererPlacement, payload_hash: u64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    hashU64(&h, @intFromEnum(source));
    hashU64(&h, @intFromEnum(target));
    hashU64(&h, payload_hash);
    return h;
}

fn hashU64(h: *u64, value: anytype) void {
    const bytes = std.mem.asBytes(&value);
    for (bytes) |byte| {
        h.* ^= byte;
        h.* *%= 0x100000001b3;
    }
}

test "renderer placement composition rules" {
    try std.testing.expect(canCompose(.TerminalRenderer, .BrowserRenderer));
    try std.testing.expect(canCompose(.TerminalRenderer, .AgentContextRenderer));
    try std.testing.expect(canCompose(.BrowserRenderer, .AgentContextRenderer));
    try std.testing.expect(canCompose(.GPURenderer, .BrowserRenderer));
    try std.testing.expect(!canCompose(.GPURenderer, .AgentContextRenderer));
    try std.testing.expect(!canCompose(.AgentContextRenderer, .TerminalRenderer));
}

test "renderer choice extends placement from compute to renderers" {
    try std.testing.expectEqual(RendererPlacement.TerminalRenderer, chooseRenderer(.TextCell, false, false));
    try std.testing.expectEqual(RendererPlacement.GPURenderer, chooseRenderer(.ImageRegion, false, false));
    try std.testing.expectEqual(RendererPlacement.AgentContextRenderer, chooseRenderer(.SemanticNode, false, true));
    try std.testing.expectEqual(RendererPlacement.AgentContextRenderer, chooseRenderer(.TextCell, true, false));
}

test "tile coins are ternary only" {
    const tile = TreeTile.root(69, .TextCell, .TerminalRenderer, 0, 0xabc);
    const balanced = flipTileCoin(tile, 1069, 8, .balanced);
    const unbalanced = flipTileCoin(tile, 1069, 8, .unbalanced);

    try std.testing.expectEqual(balanced.face, unbalanced.face);
    try std.testing.expect(balanced.face.balancedValue() >= -1);
    try std.testing.expect(balanced.face.balancedValue() <= 1);
    try std.testing.expect(unbalanced.face.unbalancedValue() <= 2);
    try std.testing.expect(balanced.face.terminalGlyph(.balanced) == '-' or
        balanced.face.terminalGlyph(.balanced) == '0' or
        balanced.face.terminalGlyph(.balanced) == '+');
    try std.testing.expect(unbalanced.face.terminalGlyph(.unbalanced) >= '0');
    try std.testing.expect(unbalanced.face.terminalGlyph(.unbalanced) <= '2');
}

test "tile resource claims are independent unless same address generation contests" {
    const a_tile = TreeTile.root(1, .TextCell, .TerminalRenderer, 0, 0xaaa);
    const b_tile = TreeTile.root(2, .TextCell, .TerminalRenderer, 0, 0xbbb);
    const a = flipTileCoin(a_tile, 1069, 4, .balanced);
    const b = flipTileCoin(b_tile, 1069, 4, .balanced);
    const a_again = flipTileCoin(a_tile, 1069, 4, .balanced);

    try std.testing.expect(!TileResourceClaim.contests(a.resource, b.resource));
    try std.testing.expect(TileResourceClaim.contests(a.resource, a_again.resource));
}

test "terminal coin composition preserves ternary glyphs" {
    const root_tile = TreeTile.root(1, .TextCell, .TerminalRenderer, 0, 0xaaa);
    const child_a = TreeTile.childOf(root_tile, 2, .TextCell, .TerminalRenderer, 1, 0xbbb);
    const child_b = TreeTile.childOf(root_tile, 3, .TextCell, .TerminalRenderer, 2, 0xccc);

    const coins = [_]TileCoin{
        flipTileCoin(root_tile, 1069, 8, .balanced),
        flipTileCoin(child_a, 1069, 8, .balanced),
        flipTileCoin(child_b, 1069, 8, .balanced),
    };

    var buf: [3]u8 = undefined;
    const rendered = try composeTerminalCoins(&coins, &buf);

    for (rendered) |glyph| {
        try std.testing.expect(glyph == '-' or glyph == '0' or glyph == '+');
    }
}

test "terminal writes compose by cell address without shared locks" {
    const root_tile = TreeTile.root(1, .TextCell, .TerminalRenderer, 0, 0xaaa);
    const child_a = TreeTile.childOf(root_tile, 2, .TextCell, .TerminalRenderer, 1, 0xbbb);
    const child_b = TreeTile.childOf(root_tile, 3, .TextCell, .TerminalRenderer, 2, 0xccc);

    const writes = [_]TerminalTileWrite{
        TerminalTileWrite.fromTile(root_tile, 1069, 8, .balanced, .{ .row = 0, .col = 0 }),
        TerminalTileWrite.fromTile(child_a, 1069, 8, .balanced, .{ .row = 0, .col = 2 }),
        TerminalTileWrite.fromTile(child_b, 1069, 8, .balanced, .{ .row = 1, .col = 1 }),
    };

    var frame: [6]u8 = undefined;
    const rendered = try composeTerminalWrites(&writes, 3, 2, &frame);

    try std.testing.expectEqual(@as(usize, 6), rendered.len);
    try std.testing.expect(rendered[0] == '-' or rendered[0] == '0' or rendered[0] == '+');
    try std.testing.expectEqual(@as(u8, ' '), rendered[1]);
    try std.testing.expect(rendered[2] == '-' or rendered[2] == '0' or rendered[2] == '+');
    try std.testing.expectEqual(@as(u8, ' '), rendered[3]);
    try std.testing.expect(rendered[4] == '-' or rendered[4] == '0' or rendered[4] == '+');
    try std.testing.expectEqual(@as(u8, ' '), rendered[5]);
}

test "terminal writes reject same cell generation contest" {
    const a_tile = TreeTile.root(10, .TextCell, .TerminalRenderer, 0, 0xaaa);
    const b_tile = TreeTile.root(11, .TextCell, .TerminalRenderer, 0, 0xbbb);
    const cell: TerminalCell = .{ .row = 1, .col = 1 };
    const writes = [_]TerminalTileWrite{
        TerminalTileWrite.fromTile(a_tile, 1069, 8, .unbalanced, cell),
        TerminalTileWrite.fromTile(b_tile, 1069, 8, .unbalanced, cell),
    };

    var frame: [4]u8 = undefined;
    try std.testing.expect(TerminalTileWrite.contests(writes[0], writes[1]));
    try std.testing.expectError(error.ResourceContest, composeTerminalWrites(&writes, 2, 2, &frame));
}

test "terminal write org category keeps render category" {
    const tile = TreeTile.root(69, .TextCell, .TerminalRenderer, 0, 0xabc);
    const write = TerminalTileWrite.fromTile(tile, 1069, 8, .balanced, .{ .row = 4, .col = 2 });

    var buf: [128]u8 = undefined;
    const rendered = try renderOrgCategoryLine(write, &buf);

    try std.testing.expect(std.mem.indexOf(u8, rendered, "#+CATEGORY: render-terminal") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "tile=69") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "trit=") != null);
}

test "tree diffusion emits renderer placement patch" {
    const root_tile = TreeTile.root(1, .SemanticNode, .TerminalRenderer, 0, 0xaaaa);
    const child = TreeTile.childOf(root_tile, 2, .TextCell, .TerminalRenderer, 141_120_000, 0xbbbb);

    const patch = try diffuse(root_tile, child, .AgentContextRenderer);
    try std.testing.expectEqual(@as(u64, 2), patch.tile_id);
    try std.testing.expectEqual(@as(u64, 1), patch.parent_id);
    try std.testing.expectEqual(datagram.Trit.plus, patch.trit);
    try std.testing.expect(patch.placement_hash != child.payload_hash);
}

test "agent context renderer preserves structured text" {
    const tile = TreeTile.root(42, .SemanticNode, .BrowserRenderer, 0, 0x1234);
    const patch = try RenderPatch.fromTile(tile, .AgentContextRenderer);

    var buf: [256]u8 = undefined;
    const rendered = try patch.renderAgentContext(&buf);

    try std.testing.expect(std.mem.indexOf(u8, rendered, "tile=42") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "kind=SemanticNode") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "target=AgentContextRenderer") != null);
}

test "placement patch can pulse through datagram lane" {
    const tile = TreeTile.root(7, .GlyphRun, .BrowserRenderer, 141_120_000, 0xcafe);
    const patch = try RenderPatch.fromTile(tile, .GPURenderer);
    const pulse = try patch.toDatagram(0x6969, 1, 0x71d0995e41c188e0, 900);

    try std.testing.expectEqual(datagram.PayloadKind.media_frame, pulse.kind);
    try std.testing.expectEqual(datagram.Trit.plus, pulse.trit);
    try std.testing.expect(pulse.payload_hash != 0);
}

test "invalid tree edge is rejected" {
    const parent = TreeTile.root(1, .SemanticNode, .TerminalRenderer, 0, 0);
    var child = TreeTile.childOf(parent, 2, .TextCell, .TerminalRenderer, 0, 0);
    child.parent_id = 99;

    try std.testing.expectError(error.InvalidTreeEdge, diffuse(parent, child, .AgentContextRenderer));
}
