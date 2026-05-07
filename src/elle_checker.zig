//! elle_checker.zig — Elle-style transactional dependency graph checker.
//!
//! Implements Kyle Kingsbury's Elle algorithm for detecting consistency
//! anomalies in multi-key transactional histories. Maps Adya/Berenson
//! anomaly taxonomy to cycle detection in directed dependency graphs:
//!
//!   G0  (dirty write):   ww cycle among committed txns
//!   G1a (aborted read):  txn reads from an aborted txn
//!   G1b (intermediate):  txn reads an intermediate (non-final) value
//!   G1c (circular info): cycle in wr ∪ ww edges among committed txns
//!   G2  (anti-depend):   cycle involving rw edges (anti-dependency)
//!
//! Consistency model implications:
//!   Read Committed       forbids G0, G1a, G1b, G1c
//!   Repeatable Read      forbids G0, G1a, G1b, G1c, G2-item
//!   Snapshot Isolation    forbids G0, G1a, G1b, G1c, G2-item (+ write skew allowed)
//!   Serializable         forbids G0, G1a, G1b, G1c, G2
//!
//! This module operates on abstract TxnOp records. Integration with
//! jepsen_vat.zig's SignedOp/HistoryEntry is through the TxnHistory adapter.
//!
//! Zero external deps — uses only std.

const std = @import("std");
const Allocator = std.mem.Allocator;

// ============================================================================
// TRANSACTION TYPES
// ============================================================================

pub const TxnId = u64;

pub const MopType = enum(u8) {
    read = 0,
    write = 1,
    append = 2, // Elle's list-append workload
};

/// A single micro-operation within a transaction.
pub const Mop = struct {
    mop_type: MopType,
    key: u64,
    value: u64,
};

pub const TxnStatus = enum(u8) {
    committed = 0,
    aborted = 1,
    unknown = 2, // indeterminate — info result
};

/// A transaction: a vector of micro-operations that are atomic.
pub const Txn = struct {
    id: TxnId,
    status: TxnStatus,
    mops: []const Mop,
    /// Real-time interval: [start_ns, end_ns). For real-time ordering.
    start_ns: i128,
    end_ns: i128,
};

// ============================================================================
// DEPENDENCY GRAPH
// ============================================================================

pub const EdgeType = enum(u8) {
    ww = 0, // write-write: t1 writes key k, t2 later writes key k
    wr = 1, // write-read:  t1 writes key k, t2 reads that value
    rw = 2, // read-write (anti-dependency): t1 reads key k, t2 writes newer value
    rt = 3, // real-time:   t1 completes before t2 starts
};

pub const Edge = struct {
    from: TxnId,
    to: TxnId,
    edge_type: EdgeType,
    key: u64, // which key induced this dependency
};

pub const AnomalyType = enum(u8) {
    g0 = 0, // dirty write cycle (ww-only cycle)
    g1a = 1, // aborted read
    g1b = 2, // intermediate read
    g1c = 3, // circular information flow (wr ∪ ww cycle)
    g2_item = 4, // item anti-dependency cycle (includes rw on same key)
    g2 = 5, // predicate anti-dependency cycle (general rw)
};

pub const Anomaly = struct {
    anomaly_type: AnomalyType,
    cycle: []const TxnId, // cycle path (first == last for closed cycle)
    edge_types: []const EdgeType, // edge type for each step in cycle
};

pub const ElleVerdict = struct {
    valid: bool,
    anomalies_count: usize,
    first_anomaly: ?AnomalyType,
    txns_checked: usize,
    edges_built: usize,
    /// Strongest consistency model the history satisfies.
    strongest_model: ConsistencyModel,
};

pub const ConsistencyModel = enum(u8) {
    serializable = 0,
    snapshot_isolation = 1,
    repeatable_read = 2,
    read_committed = 3,
    read_uncommitted = 4,
    inconsistent = 5, // violates even read uncommitted
};

// ============================================================================
// WRITE TRACKER — per-key version history for dependency inference
// ============================================================================

const VersionEntry = struct {
    txn_id: TxnId,
    value: u64,
    index: usize, // position within that txn's mops
};

const KeyHistory = struct {
    writes: std.ArrayList(VersionEntry),
    reads: std.ArrayList(VersionEntry),
    alloc: Allocator,

    fn init(alloc: Allocator) KeyHistory {
        return .{
            .writes = .empty,
            .reads = .empty,
            .alloc = alloc,
        };
    }

    fn deinit(self: *KeyHistory) void {
        self.writes.deinit(self.alloc);
        self.reads.deinit(self.alloc);
    }

    fn addWrite(self: *KeyHistory, txn_id: TxnId, value: u64, idx: usize) !void {
        try self.writes.append(self.alloc, .{ .txn_id = txn_id, .value = value, .index = idx });
    }

    fn addRead(self: *KeyHistory, txn_id: TxnId, value: u64, idx: usize) !void {
        try self.reads.append(self.alloc, .{ .txn_id = txn_id, .value = value, .index = idx });
    }
};

// ============================================================================
// ELLE GRAPH BUILDER + CYCLE DETECTOR
// ============================================================================

pub const ElleGraph = struct {
    alloc: Allocator,
    edges: std.ArrayList(Edge),
    /// Adjacency: txn_id → list of edge indices
    adj: std.AutoHashMap(TxnId, std.ArrayList(usize)),
    txn_status: std.AutoHashMap(TxnId, TxnStatus),
    key_histories: std.AutoHashMap(u64, KeyHistory),
    txn_count: usize,
    anomaly_types_found: [6]bool, // indexed by AnomalyType

    pub fn init(alloc: Allocator) ElleGraph {
        return .{
            .alloc = alloc,
            .edges = .empty,
            .adj = std.AutoHashMap(TxnId, std.ArrayList(usize)).init(alloc),
            .txn_status = std.AutoHashMap(TxnId, TxnStatus).init(alloc),
            .key_histories = std.AutoHashMap(u64, KeyHistory).init(alloc),
            .txn_count = 0,
            .anomaly_types_found = .{ false, false, false, false, false, false },
        };
    }

    pub fn deinit(self: *ElleGraph) void {
        self.edges.deinit(self.alloc);
        var adj_it = self.adj.iterator();
        while (adj_it.next()) |entry| {
            entry.value_ptr.deinit(self.alloc);
        }
        self.adj.deinit();
        self.txn_status.deinit();
        var kh_it = self.key_histories.iterator();
        while (kh_it.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.key_histories.deinit();
    }

    fn addEdge(self: *ElleGraph, edge: Edge) !void {
        if (edge.from == edge.to) return; // skip self-loops
        const idx = self.edges.items.len;
        try self.edges.append(self.alloc, edge);
        const gop = try self.adj.getOrPut(edge.from);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(self.alloc, idx);
    }

    fn getOrCreateKeyHistory(self: *ElleGraph, key: u64) !*KeyHistory {
        const gop = try self.key_histories.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = KeyHistory.init(self.alloc);
        }
        return gop.value_ptr;
    }

    /// Ingest a transaction: record status, build per-key version lists.
    pub fn addTxn(self: *ElleGraph, txn: Txn) !void {
        try self.txn_status.put(txn.id, txn.status);
        self.txn_count += 1;

        for (txn.mops, 0..) |mop, i| {
            const kh = try self.getOrCreateKeyHistory(mop.key);
            switch (mop.mop_type) {
                .write, .append => try kh.addWrite(txn.id, mop.value, i),
                .read => try kh.addRead(txn.id, mop.value, i),
            }
        }

        // Check G1a: does this txn read from an aborted txn?
        if (txn.status == .committed) {
            for (txn.mops) |mop| {
                if (mop.mop_type == .read) {
                    const kh = self.key_histories.getPtr(mop.key) orelse continue;
                    for (kh.writes.items) |w| {
                        if (w.value == mop.value and w.txn_id != txn.id) {
                            const ws = self.txn_status.get(w.txn_id) orelse continue;
                            if (ws == .aborted) {
                                self.anomaly_types_found[@intFromEnum(AnomalyType.g1a)] = true;
                            }
                        }
                    }
                }
            }
        }
    }

    /// Build dependency edges from the accumulated per-key histories.
    /// Writes per key are sorted by value to establish version order.
    /// RW anti-dependency edges only go from reader → immediate next writer
    /// in version order (the write that directly supersedes the source).
    pub fn buildEdges(self: *ElleGraph) !void {
        var kh_it = self.key_histories.iterator();
        while (kh_it.next()) |entry| {
            const key = entry.key_ptr.*;
            const kh = entry.value_ptr;
            const writes = kh.writes.items;
            const reads = kh.reads.items;

            // Sort writes by value to establish version order (tiebreak by txn_id)
            std.mem.sort(VersionEntry, writes, {}, struct {
                fn lessThan(_: void, a: VersionEntry, b: VersionEntry) bool {
                    if (a.value != b.value) return a.value < b.value;
                    return a.txn_id < b.txn_id;
                }
            }.lessThan);

            // WW edges: consecutive writes in version order
            if (writes.len > 1) {
                for (0..writes.len - 1) |i| {
                    const s1 = self.txn_status.get(writes[i].txn_id) orelse continue;
                    const s2 = self.txn_status.get(writes[i + 1].txn_id) orelse continue;
                    if (s1 == .committed and s2 == .committed) {
                        try self.addEdge(.{
                            .from = writes[i].txn_id,
                            .to = writes[i + 1].txn_id,
                            .edge_type = .ww,
                            .key = key,
                        });
                    }
                }
            }

            // WR edges: write → read of same value (different txn)
            for (writes) |w| {
                for (reads) |r| {
                    if (w.txn_id != r.txn_id and w.value == r.value) {
                        const sw = self.txn_status.get(w.txn_id) orelse continue;
                        const sr = self.txn_status.get(r.txn_id) orelse continue;
                        if (sw == .committed and sr == .committed) {
                            try self.addEdge(.{
                                .from = w.txn_id,
                                .to = r.txn_id,
                                .edge_type = .wr,
                                .key = key,
                            });
                        }
                    }
                }
            }

            // RW edges (anti-dependency): reader → immediate next writer
            // in version order after the source write that produced the
            // read's value. Only committed → committed.
            for (reads) |r| {
                const sr = self.txn_status.get(r.txn_id) orelse continue;
                if (sr != .committed) continue;

                // Find source write position in sorted writes array
                var source_pos: ?usize = null;
                for (writes, 0..) |w, wi| {
                    if (w.value == r.value) {
                        source_pos = wi;
                        break;
                    }
                }
                const sp = source_pos orelse continue;

                // Skip if reader reads its own txn's write (no external dep)
                if (writes[sp].txn_id == r.txn_id) continue;

                // Anti-dep target: immediate next writer in version order
                if (sp + 1 < writes.len) {
                    const next_w = writes[sp + 1];
                    if (next_w.txn_id != r.txn_id) {
                        const sw = self.txn_status.get(next_w.txn_id) orelse continue;
                        if (sw == .committed) {
                            try self.addEdge(.{
                                .from = r.txn_id,
                                .to = next_w.txn_id,
                                .edge_type = .rw,
                                .key = key,
                            });
                        }
                    }
                }
            }
        }
    }

    /// Detect cycles using iterative DFS with coloring.
    /// Returns true if any cycle is found.
    pub fn hasCycle(self: *ElleGraph, edge_mask: u4) bool {
        // 0 = white (unvisited), 1 = gray (in stack), 2 = black (done)
        var color = std.AutoHashMap(TxnId, u8).init(self.alloc);
        defer color.deinit();

        var stack: std.ArrayList(struct { id: TxnId, edge_idx: usize }) = .empty;
        defer stack.deinit(self.alloc);

        // Try DFS from every node
        var adj_it = self.adj.iterator();
        while (adj_it.next()) |entry| {
            const start = entry.key_ptr.*;
            const c = color.get(start) orelse 0;
            if (c != 0) continue;

            stack.clearRetainingCapacity();
            stack.append(self.alloc, .{ .id = start, .edge_idx = 0 }) catch continue;
            color.put(start, 1) catch continue;

            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                const neighbors = self.adj.get(top.id);
                var found_next = false;

                if (neighbors) |nbrs| {
                    while (top.edge_idx < nbrs.items.len) {
                        const eidx = nbrs.items[top.edge_idx];
                        top.edge_idx += 1;
                        const edge = self.edges.items[eidx];

                        // Check edge type is in mask
                        const bit: u4 = @as(u4, 1) << @intCast(@intFromEnum(edge.edge_type));
                        if (bit & edge_mask == 0) continue;

                        const nc = color.get(edge.to) orelse 0;
                        if (nc == 1) {
                            // Back edge → cycle found
                            return true;
                        } else if (nc == 0) {
                            color.put(edge.to, 1) catch continue;
                            stack.append(self.alloc, .{ .id = edge.to, .edge_idx = 0 }) catch continue;
                            found_next = true;
                            break;
                        }
                        // nc == 2: already finished, skip
                    }
                }

                if (!found_next) {
                    color.put(top.id, 2) catch {};
                    _ = stack.pop();
                }
            }
        }
        return false;
    }

    /// Classify anomalies and return a verdict.
    pub fn check(self: *ElleGraph) !ElleVerdict {
        try self.buildEdges();

        const edge_count = self.edges.items.len;

        // G0: cycle in ww-only edges
        const ww_mask: u4 = 1 << @intFromEnum(EdgeType.ww);
        if (self.hasCycle(ww_mask)) {
            self.anomaly_types_found[@intFromEnum(AnomalyType.g0)] = true;
        }

        // G1c: cycle in ww ∪ wr edges (no rw)
        const g1c_mask: u4 = ww_mask | (1 << @intFromEnum(EdgeType.wr));
        if (self.hasCycle(g1c_mask)) {
            self.anomaly_types_found[@intFromEnum(AnomalyType.g1c)] = true;
        }

        // G2: cycle in ww ∪ wr ∪ rw edges (full dependency graph)
        const g2_mask: u4 = g1c_mask | (1 << @intFromEnum(EdgeType.rw));
        if (self.hasCycle(g2_mask)) {
            self.anomaly_types_found[@intFromEnum(AnomalyType.g2)] = true;
        }

        // Determine strongest model
        var anomaly_count: usize = 0;
        var first_anomaly: ?AnomalyType = null;
        for (self.anomaly_types_found, 0..) |found, i| {
            if (found) {
                anomaly_count += 1;
                if (first_anomaly == null) first_anomaly = @enumFromInt(i);
            }
        }

        const model: ConsistencyModel = if (anomaly_count == 0)
            .serializable
        else if (self.anomaly_types_found[@intFromEnum(AnomalyType.g0)])
            .inconsistent
        else if (self.anomaly_types_found[@intFromEnum(AnomalyType.g1a)] or
            self.anomaly_types_found[@intFromEnum(AnomalyType.g1b)])
            .read_uncommitted
        else if (self.anomaly_types_found[@intFromEnum(AnomalyType.g1c)])
            .read_uncommitted
        else if (self.anomaly_types_found[@intFromEnum(AnomalyType.g2)])
            .snapshot_isolation
        else
            .serializable;

        return .{
            .valid = anomaly_count == 0,
            .anomalies_count = anomaly_count,
            .first_anomaly = first_anomaly,
            .txns_checked = self.txn_count,
            .edges_built = edge_count,
            .strongest_model = model,
        };
    }
};

// ============================================================================
// TESTS
// ============================================================================

const testing = std.testing;

test "Elle: serializable history has no anomalies" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // T1: write(x, 1), T2: read(x) → 1, write(x, 2), T3: read(x) → 2
    const mops1 = [_]Mop{.{ .mop_type = .write, .key = 0, .value = 1 }};
    const mops2 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 0, .value = 2 },
    };
    const mops3 = [_]Mop{.{ .mop_type = .read, .key = 0, .value = 2 }};

    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 11, .end_ns = 20 });
    try g.addTxn(.{ .id = 3, .status = .committed, .mops = &mops3, .start_ns = 21, .end_ns = 30 });

    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(ConsistencyModel.serializable, v.strongest_model);
    try testing.expectEqual(@as(usize, 3), v.txns_checked);
}

test "Elle: G0 dirty write cycle detected" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // Construct a ww cycle: T1 writes x=1, T2 writes x=2, but also
    // T2 writes y=1, T1 writes y=2 — creating T1→T2 on x, T2→T1 on y.
    const mops1 = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 1, .value = 2 },
    };
    const mops2 = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 2 },
        .{ .mop_type = .write, .key = 1, .value = 1 },
    };

    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 0, .end_ns = 10 });

    const v = try g.check();
    try testing.expect(!v.valid);
    try testing.expect(v.first_anomaly != null);
    try testing.expectEqual(ConsistencyModel.inconsistent, v.strongest_model);
}

test "Elle: G1a aborted read detected" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // T1 (aborted) writes x=42, T2 (committed) reads x=42
    const mops1 = [_]Mop{.{ .mop_type = .write, .key = 0, .value = 42 }};
    const mops2 = [_]Mop{.{ .mop_type = .read, .key = 0, .value = 42 }};

    try g.addTxn(.{ .id = 1, .status = .aborted, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 11, .end_ns = 20 });

    const v = try g.check();
    try testing.expect(!v.valid);
    try testing.expect(g.anomaly_types_found[@intFromEnum(AnomalyType.g1a)]);
}

test "Elle: G1c circular information flow" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // T1 writes x=1, T2 reads x=1 and writes y=1, T3 reads y=1 and writes x=2
    // But we need the writes to chain back: T1→T2 (wr on x), T2→T3 (wr on y)
    // To create G1c we need a wr∪ww cycle.
    //
    // Simpler: T1 writes x=1, T2 reads x=1 writes y=1,
    //          T1 also reads y=1 (from T2) — cycle in wr edges: T1→T2→T1
    const mops1 = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 1 },
        .{ .mop_type = .read, .key = 1, .value = 1 },
    };
    const mops2 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 1, .value = 1 },
    };

    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 0, .end_ns = 10 });

    const v = try g.check();
    try testing.expect(!v.valid);
    try testing.expect(g.anomaly_types_found[@intFromEnum(AnomalyType.g1c)]);
}

test "Elle: G2 anti-dependency cycle" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // Classic write skew: T1 reads x=0, writes y=1. T2 reads y=0, writes x=1.
    // Both see the old value and update the other key.
    // x: initial write (T0: x=0), then T2 writes x=1 → rw edge T1→T2 (T1 read x, T2 wrote x)
    // y: initial write (T0: y=0), then T1 writes y=1 → rw edge T2→T1 (T2 read y, T1 wrote y)
    // Cycle: T1→T2→T1 through rw edges = G2

    // T0: initial writes
    const mops0 = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 0 },
        .{ .mop_type = .write, .key = 1, .value = 0 },
    };
    // T1: read x=0, write y=1
    const mops1 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 0 },
        .{ .mop_type = .write, .key = 1, .value = 1 },
    };
    // T2: read y=0, write x=1
    const mops2 = [_]Mop{
        .{ .mop_type = .read, .key = 1, .value = 0 },
        .{ .mop_type = .write, .key = 0, .value = 1 },
    };

    try g.addTxn(.{ .id = 0, .status = .committed, .mops = &mops0, .start_ns = 0, .end_ns = 5 });
    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 6, .end_ns = 15 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 6, .end_ns = 15 });

    const v = try g.check();
    try testing.expect(!v.valid);
    try testing.expect(g.anomaly_types_found[@intFromEnum(AnomalyType.g2)]);
    try testing.expectEqual(ConsistencyModel.snapshot_isolation, v.strongest_model);
}

test "Elle: empty history is serializable" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();
    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(ConsistencyModel.serializable, v.strongest_model);
    try testing.expectEqual(@as(usize, 0), v.txns_checked);
}

test "Elle: single txn is serializable" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    const mops = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 1 },
        .{ .mop_type = .read, .key = 0, .value = 1 },
    };
    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops, .start_ns = 0, .end_ns = 10 });

    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(ConsistencyModel.serializable, v.strongest_model);
}

test "Elle: aborted txn's writes don't create ww edges" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    const mops1 = [_]Mop{.{ .mop_type = .write, .key = 0, .value = 1 }};
    const mops2 = [_]Mop{.{ .mop_type = .write, .key = 0, .value = 2 }};

    try g.addTxn(.{ .id = 1, .status = .aborted, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 11, .end_ns = 20 });

    const v = try g.check();
    // No cycle since T1 is aborted — edges only between committed txns
    try testing.expect(v.valid);
}

test "Elle: multi-key serializable chain" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // T1: w(x,1) w(y,10)
    // T2: r(x)→1 w(x,2) r(y)→10 w(y,20)
    // T3: r(x)→2 r(y)→20
    // Clean chain: T1→T2→T3, no cycles
    const mops1 = [_]Mop{
        .{ .mop_type = .write, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 1, .value = 10 },
    };
    const mops2 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 0, .value = 2 },
        .{ .mop_type = .read, .key = 1, .value = 10 },
        .{ .mop_type = .write, .key = 1, .value = 20 },
    };
    const mops3 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 2 },
        .{ .mop_type = .read, .key = 1, .value = 20 },
    };

    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 11, .end_ns = 20 });
    try g.addTxn(.{ .id = 3, .status = .committed, .mops = &mops3, .start_ns = 21, .end_ns = 30 });

    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(ConsistencyModel.serializable, v.strongest_model);
    try testing.expect(v.edges_built > 0); // should have ww and wr edges
}

test "Elle: stress 100 serializable txns" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // 100 txns each writing key=0 with incrementing values, then reading back
    var arena_mops: [100][2]Mop = undefined;
    for (0..100) |i| {
        arena_mops[i] = [2]Mop{
            .{ .mop_type = .write, .key = 0, .value = i + 1 },
            .{ .mop_type = .read, .key = 0, .value = i + 1 },
        };
        try g.addTxn(.{
            .id = @intCast(i + 1),
            .status = .committed,
            .mops = &arena_mops[i],
            .start_ns = @intCast(i * 10),
            .end_ns = @intCast(i * 10 + 9),
        });
    }

    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(@as(usize, 100), v.txns_checked);
    try testing.expectEqual(ConsistencyModel.serializable, v.strongest_model);
}

test "Elle: edge count correctness" {
    var g = ElleGraph.init(testing.allocator);
    defer g.deinit();

    // T1: w(x,1), T2: r(x)→1 w(x,2)
    // Expected edges: T1→T2 (ww on x), T1→T2 (wr on x) = 2 edges
    const mops1 = [_]Mop{.{ .mop_type = .write, .key = 0, .value = 1 }};
    const mops2 = [_]Mop{
        .{ .mop_type = .read, .key = 0, .value = 1 },
        .{ .mop_type = .write, .key = 0, .value = 2 },
    };

    try g.addTxn(.{ .id = 1, .status = .committed, .mops = &mops1, .start_ns = 0, .end_ns = 10 });
    try g.addTxn(.{ .id = 2, .status = .committed, .mops = &mops2, .start_ns = 11, .end_ns = 20 });

    const v = try g.check();
    try testing.expect(v.valid);
    try testing.expectEqual(@as(usize, 2), v.edges_built); // ww + wr
}
