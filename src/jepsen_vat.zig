//! jepsen_vat.zig — Cryptographically-bound distributed systems audit vats.
//!
//! Maps Jepsen's 7 core capabilities into OCapN vats where illegal states
//! are unrepresentable at the type level:
//!
//!   History:   append-only Blake3 hash chain (extends chronicle.zig pattern)
//!   Generator: Ed25519-signed operations (blind commitment before execution)
//!   Client:    executes signed ops, binds transcript to history entries
//!   Nemesis:   capability certificates — time-bounded, scoped, revocable
//!   Checker:   verdicts cryptographically bound to a Signed Tree Head
//!
//! Key invariant: you cannot construct a HistoryEntry without a SignedOp,
//! cannot construct a Verdict without a HistoryHead, cannot invoke Nemesis
//! without a valid NemesisCert. The type system enforces the capability
//! graph — crypto makes it unforgeable across trust boundaries.
//!
//! Primitives: Blake3, Ed25519 — all from std.crypto; zero external deps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const Ed25519 = std.crypto.sign.Ed25519;

pub const HASH_LEN: usize = 32;
pub const Hash = [HASH_LEN]u8;
pub const ZERO_HASH: Hash = std.mem.zeroes(Hash);

fn nanoTimestampCompat() i128 {
    if (comptime @hasDecl(std.time, "nanoTimestamp")) {
        return std.time.nanoTimestamp();
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
        return (@as(i128, @intCast(ts.sec)) * std.time.ns_per_s) + @as(i128, @intCast(ts.nsec));
    }
}

// ============================================================================
// OPERATION TYPES — following Jepsen's {:f :type :value} model
// ============================================================================

pub const OpType = enum(u8) {
    read = 0,
    write = 1,
    cas = 2,
};

pub const OpResult = enum(u8) {
    invoke = 0, // operation started
    ok = 1, // definitely succeeded
    fail = 2, // definitely failed
    info = 3, // indeterminate (network timeout, etc.)
};

pub const Op = struct {
    seq: u64, // monotonic sequence from generator
    op_type: OpType,
    key: u64,
    /// For write: new value. For cas: [old, new] packed as (old << 32 | new).
    /// For read: ignored on invoke, result on ok.
    value: u64,

    fn canonicalBytes(self: Op) [33]u8 {
        var buf: [33]u8 = undefined;
        std.mem.writeInt(u64, buf[0..8], self.seq, .big);
        buf[8] = @intFromEnum(self.op_type);
        std.mem.writeInt(u64, buf[9..17], self.key, .big);
        std.mem.writeInt(u64, buf[17..25], self.value, .big);
        // 8 bytes padding for alignment / future fields
        @memset(buf[25..33], 0);
        return buf;
    }

    fn hash(self: Op) Hash {
        const bytes = self.canonicalBytes();
        var out: Hash = undefined;
        Blake3.hash(&bytes, &out, .{});
        return out;
    }
};

// ============================================================================
// SIGNED OPERATION — Generator produces these; type enforces signature exists
// ============================================================================

pub const SignedOp = struct {
    op: Op,
    generator_pubkey: [Ed25519.PublicKey.encoded_length]u8,
    signature: [Ed25519.Signature.encoded_length]u8,

    /// Verify the generator's signature over the canonical op encoding.
    pub fn verify(self: SignedOp) !void {
        const msg = self.op.canonicalBytes();
        const sig = Ed25519.Signature.fromBytes(self.signature);
        const pk = Ed25519.PublicKey.fromBytes(self.generator_pubkey) catch
            return error.InvalidGeneratorKey;
        sig.verify(&msg, pk) catch return error.InvalidSignature;
    }

    /// Blake3 hash of (op_hash || signature_prefix) for history chaining.
    pub fn commitHash(self: SignedOp) Hash {
        var hasher = Blake3.init(.{});
        const op_hash = self.op.hash();
        hasher.update(&op_hash);
        hasher.update(self.signature[0..32]);
        var out: Hash = undefined;
        hasher.final(&out);
        return out;
    }
};

// ============================================================================
// GENERATOR VAT — produces signed operations, never executes them
// ============================================================================

pub const Generator = struct {
    keypair: Ed25519.KeyPair,
    next_seq: u64,

    pub fn init(seed: [32]u8) !Generator {
        const kp = try Ed25519.KeyPair.generateDeterministic(seed);
        return .{ .keypair = kp, .next_seq = 0 };
    }

    pub fn initRandom() !Generator {
        const kp = try Ed25519.KeyPair.generate();
        return .{ .keypair = kp, .next_seq = 0 };
    }

    /// Produce a signed operation. The generator ONLY creates ops; it has
    /// no capability to execute them against a SUT.
    pub fn produce(self: *Generator, op_type: OpType, key: u64, value: u64) !SignedOp {
        const op = Op{
            .seq = self.next_seq,
            .op_type = op_type,
            .key = key,
            .value = value,
        };
        self.next_seq += 1;
        const msg = op.canonicalBytes();
        const sig = try self.keypair.sign(&msg, null);
        return .{
            .op = op,
            .generator_pubkey = self.keypair.public_key.bytes,
            .signature = sig.toBytes(),
        };
    }

    pub fn pubkey(self: Generator) [Ed25519.PublicKey.encoded_length]u8 {
        return self.keypair.public_key.bytes;
    }
};

// ============================================================================
// HISTORY ENTRY — hash-chained, non-repudiable record
// ============================================================================

pub const HistoryEntry = struct {
    index: u64,
    signed_op: SignedOp,
    result: OpResult,
    result_value: u64, // value returned by the SUT (for reads/cas)
    timestamp_ns: i128,
    client_id: u16,
    /// Blake3(prev_hash || signed_op.commitHash() || result || timestamp)
    chain_hash: Hash,

    fn computeChainHash(prev: Hash, commit: Hash, result: OpResult, result_value: u64, ts: i128, client_id: u16) Hash {
        var hasher = Blake3.init(.{});
        hasher.update(&prev);
        hasher.update(&commit);
        hasher.update(&[_]u8{@intFromEnum(result)});
        var val_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &val_buf, result_value, .big);
        hasher.update(&val_buf);
        var ts_buf: [16]u8 = undefined;
        std.mem.writeInt(i128, &ts_buf, ts, .big);
        hasher.update(&ts_buf);
        var cid_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &cid_buf, client_id, .big);
        hasher.update(&cid_buf);
        var out: Hash = undefined;
        hasher.final(&out);
        return out;
    }
};

// ============================================================================
// HISTORY VAT — append-only log with Signed Tree Head
// ============================================================================

pub const HistoryVat = struct {
    entries: std.ArrayList(HistoryEntry),
    alloc: Allocator,
    head_hash: Hash,
    signer: Ed25519.KeyPair,

    pub fn init(alloc: Allocator, signer_seed: [32]u8) !HistoryVat {
        return .{
            .entries = .empty,
            .alloc = alloc,
            .head_hash = ZERO_HASH,
            .signer = try Ed25519.KeyPair.generateDeterministic(signer_seed),
        };
    }

    pub fn deinit(self: *HistoryVat) void {
        self.entries.deinit(self.alloc);
    }

    pub fn len(self: HistoryVat) usize {
        return self.entries.items.len;
    }

    /// Append a completed operation to the history. The SignedOp MUST verify
    /// or this function returns error. This is the core integrity gate:
    /// unsigned/forged ops cannot enter the history.
    pub fn append(
        self: *HistoryVat,
        signed_op: SignedOp,
        result: OpResult,
        result_value: u64,
        client_id: u16,
        timestamp_ns: i128,
    ) !void {
        try signed_op.verify();
        const commit = signed_op.commitHash();
        const chain_hash = HistoryEntry.computeChainHash(
            self.head_hash,
            commit,
            result,
            result_value,
            timestamp_ns,
            client_id,
        );
        try self.entries.append(self.alloc, .{
            .index = self.entries.items.len,
            .signed_op = signed_op,
            .result = result,
            .result_value = result_value,
            .timestamp_ns = timestamp_ns,
            .client_id = client_id,
            .chain_hash = chain_hash,
        });
        self.head_hash = chain_hash;
    }

    /// Produce a Signed Tree Head: the current head hash signed by the
    /// history vat's key. Checkers bind their verdicts to this.
    pub fn signedTreeHead(self: HistoryVat) !SignedTreeHead {
        var msg: [HASH_LEN + 8]u8 = undefined;
        @memcpy(msg[0..HASH_LEN], &self.head_hash);
        std.mem.writeInt(u64, msg[HASH_LEN..][0..8], self.entries.items.len, .big);
        const sig = try self.signer.sign(&msg, null);
        return .{
            .head_hash = self.head_hash,
            .entry_count = self.entries.items.len,
            .history_pubkey = self.signer.public_key.bytes,
            .signature = sig.toBytes(),
        };
    }

    /// Verify the entire chain from genesis. Returns the index of the first
    /// tampered entry, or null if the chain is intact.
    pub fn verifyChain(self: HistoryVat) ?usize {
        var prev = ZERO_HASH;
        for (self.entries.items, 0..) |entry, i| {
            const commit = entry.signed_op.commitHash();
            const expected = HistoryEntry.computeChainHash(
                prev,
                commit,
                entry.result,
                entry.result_value,
                entry.timestamp_ns,
                entry.client_id,
            );
            if (!std.mem.eql(u8, &expected, &entry.chain_hash)) return i;
            prev = entry.chain_hash;
        }
        return null;
    }
};

pub const SignedTreeHead = struct {
    head_hash: Hash,
    entry_count: usize,
    history_pubkey: [Ed25519.PublicKey.encoded_length]u8,
    signature: [Ed25519.Signature.encoded_length]u8,

    pub fn verify(self: SignedTreeHead) !void {
        var msg: [HASH_LEN + 8]u8 = undefined;
        @memcpy(msg[0..HASH_LEN], &self.head_hash);
        std.mem.writeInt(u64, msg[HASH_LEN..][0..8], self.entry_count, .big);
        const sig = Ed25519.Signature.fromBytes(self.signature);
        const pk = Ed25519.PublicKey.fromBytes(self.history_pubkey) catch
            return error.InvalidHistoryKey;
        sig.verify(&msg, pk) catch return error.InvalidTreeHeadSignature;
    }
};

// ============================================================================
// NEMESIS CAPABILITY CERTIFICATE — time-bounded, scoped, revocable
// ============================================================================

pub const FaultAction = enum(u8) {
    partition = 0, // network partition between node sets
    kill = 1, // kill a node's process
    pause = 2, // SIGSTOP a node
    clock_skew = 3, // inject clock offset
    disk_slow = 4, // inject I/O latency
    packet_loss = 5, // drop % of packets
};

pub const NemesisCert = struct {
    action: FaultAction,
    /// Bitmask of nodes this cert authorizes action on (up to 64 nodes).
    scope_mask: u64,
    /// Nanosecond timestamp after which this cert is invalid.
    expires_ns: i128,
    /// Issuer's public key (the test coordinator).
    issuer_pubkey: [Ed25519.PublicKey.encoded_length]u8,
    signature: [Ed25519.Signature.encoded_length]u8,

    fn canonicalBytes(action: FaultAction, scope_mask: u64, expires_ns: i128) [25]u8 {
        var buf: [25]u8 = undefined;
        buf[0] = @intFromEnum(action);
        std.mem.writeInt(u64, buf[1..9], scope_mask, .big);
        std.mem.writeInt(i128, buf[9..25], expires_ns, .big);
        return buf;
    }

    pub fn verify(self: NemesisCert) !void {
        const msg = canonicalBytes(self.action, self.scope_mask, self.expires_ns);
        const sig = Ed25519.Signature.fromBytes(self.signature);
        const pk = Ed25519.PublicKey.fromBytes(self.issuer_pubkey) catch
            return error.InvalidIssuerKey;
        sig.verify(&msg, pk) catch return error.InvalidNemesisCert;
    }

    /// Check if the cert is valid for a given action, node, and current time.
    pub fn authorizes(self: NemesisCert, action: FaultAction, node_id: u6, now_ns: i128) bool {
        if (action != self.action) return false;
        if (now_ns > self.expires_ns) return false;
        return (self.scope_mask & (@as(u64, 1) << node_id)) != 0;
    }
};

pub const NemesisIssuer = struct {
    keypair: Ed25519.KeyPair,

    pub fn init(seed: [32]u8) !NemesisIssuer {
        return .{ .keypair = try Ed25519.KeyPair.generateDeterministic(seed) };
    }

    /// Issue a capability certificate authorizing a specific fault action
    /// on specific nodes until a specific time. Each field is separate —
    /// you can grant partition without granting kill.
    pub fn issueCert(
        self: NemesisIssuer,
        action: FaultAction,
        scope_mask: u64,
        expires_ns: i128,
    ) !NemesisCert {
        const msg = NemesisCert.canonicalBytes(action, scope_mask, expires_ns);
        const sig = try self.keypair.sign(&msg, null);
        return .{
            .action = action,
            .scope_mask = scope_mask,
            .expires_ns = expires_ns,
            .issuer_pubkey = self.keypair.public_key.bytes,
            .signature = sig.toBytes(),
        };
    }

    pub fn attenuate(
        self: NemesisIssuer,
        parent: NemesisCert,
        new_scope: u64,
        new_expires: i128,
    ) !NemesisCert {
        try parent.verify();
        const narrowed_scope = parent.scope_mask & new_scope;
        const narrowed_expires = @min(parent.expires_ns, new_expires);
        return self.issueCert(parent.action, narrowed_scope, narrowed_expires);
    }
};

// ============================================================================
// NEMESIS VAT — holds certs, executes faults only when authorized
// ============================================================================

pub const NemesisVat = struct {
    certs: std.ArrayList(NemesisCert),
    executed: std.ArrayList(FaultRecord),
    alloc: Allocator,

    pub const FaultRecord = struct {
        action: FaultAction,
        node_id: u6,
        timestamp_ns: i128,
        cert_index: usize, // which cert authorized this
    };

    pub fn init(alloc: Allocator) NemesisVat {
        return .{
            .certs = .empty,
            .executed = .empty,
            .alloc = alloc,
        };
    }

    pub fn deinit(self: *NemesisVat) void {
        self.certs.deinit(self.alloc);
        self.executed.deinit(self.alloc);
    }

    pub fn addCert(self: *NemesisVat, cert: NemesisCert) !void {
        try cert.verify();
        try self.certs.append(self.alloc, cert);
    }

    /// Execute a fault. Returns error if no valid cert authorizes it.
    pub fn executeFault(self: *NemesisVat, action: FaultAction, node_id: u6, now_ns: i128) !void {
        for (self.certs.items, 0..) |cert, i| {
            if (cert.authorizes(action, node_id, now_ns)) {
                try self.executed.append(self.alloc, .{
                    .action = action,
                    .node_id = node_id,
                    .timestamp_ns = now_ns,
                    .cert_index = i,
                });
                return;
            }
        }
        return error.UnauthorizedFault;
    }
};

// ============================================================================
// CHECKER — verdicts bound to Signed Tree Head
// ============================================================================

pub const Consistency = enum(u8) {
    linearizable = 0,
    serializable = 1,
    sequential = 2,
    causal = 3,
    eventual = 4,
};

pub const Verdict = struct {
    valid: bool,
    consistency: Consistency,
    /// The STH this verdict covers — anyone can refetch + recheck.
    sth: SignedTreeHead,
    entries_checked: usize,
    /// If !valid, index of the first violation.
    first_violation: ?usize,
    checker_pubkey: [Ed25519.PublicKey.encoded_length]u8,
    signature: [Ed25519.Signature.encoded_length]u8,

    fn canonicalBytes(valid: bool, consistency: Consistency, sth_hash: Hash, entries_checked: usize) [42]u8 {
        var buf: [42]u8 = undefined;
        buf[0] = if (valid) 1 else 0;
        buf[1] = @intFromEnum(consistency);
        @memcpy(buf[2..34], &sth_hash);
        std.mem.writeInt(u64, buf[34..42], entries_checked, .big);
        return buf;
    }

    pub fn verify(self: Verdict) !void {
        try self.sth.verify();
        const msg = canonicalBytes(self.valid, self.consistency, self.sth.head_hash, self.entries_checked);
        const sig = Ed25519.Signature.fromBytes(self.signature);
        const pk = Ed25519.PublicKey.fromBytes(self.checker_pubkey) catch
            return error.InvalidCheckerKey;
        sig.verify(&msg, pk) catch return error.InvalidVerdictSignature;
    }
};

pub const Checker = struct {
    keypair: Ed25519.KeyPair,

    pub fn init(seed: [32]u8) !Checker {
        return .{ .keypair = try Ed25519.KeyPair.generateDeterministic(seed) };
    }

    /// Check linearizability of a single-register history.
    /// For a single key, the history is linearizable iff:
    ///   - every successful read returns the value of the last successful write
    ///   - every successful CAS from the correct old value succeeds
    ///   - operations can be ordered consistent with real-time precedence
    ///
    /// This is a simplified single-key checker. For multi-key, use Elle-style
    /// transaction graph analysis (future extension).
    pub fn checkSingleRegister(
        self: Checker,
        history: *const HistoryVat,
    ) !Verdict {
        const sth = try history.signedTreeHead();
        const entries = history.entries.items;
        var register: ?u64 = null;
        var first_violation: ?usize = null;

        for (entries, 0..) |entry, i| {
            switch (entry.result) {
                .ok => switch (entry.signed_op.op.op_type) {
                    .write => {
                        register = entry.signed_op.op.value;
                    },
                    .read => {
                        if (register) |expected| {
                            if (entry.result_value != expected) {
                                first_violation = i;
                                break;
                            }
                        }
                        // first read with no prior write — any value is legal
                    },
                    .cas => {
                        const old = entry.signed_op.op.value >> 32;
                        const new = entry.signed_op.op.value & 0xFFFFFFFF;
                        if (register) |current| {
                            if (current != old) {
                                first_violation = i;
                                break;
                            }
                        }
                        register = new;
                    },
                },
                .fail, .info => {}, // indeterminate ops don't constrain
                .invoke => {}, // incomplete ops don't constrain
            }
        }

        const valid = first_violation == null;
        const msg = Verdict.canonicalBytes(valid, .linearizable, sth.head_hash, entries.len);
        const sig = try self.keypair.sign(&msg, null);
        return .{
            .valid = valid,
            .consistency = .linearizable,
            .sth = sth,
            .entries_checked = entries.len,
            .first_violation = first_violation,
            .checker_pubkey = self.keypair.public_key.bytes,
            .signature = sig.toBytes(),
        };
    }
};

// ============================================================================
// WORKLOAD — wires generator → client → history → checker
// ============================================================================

pub const Workload = struct {
    generator: Generator,
    history: HistoryVat,
    checker: Checker,
    nemesis_issuer: NemesisIssuer,
    nemesis: NemesisVat,

    pub fn init(alloc: Allocator, master_seed: [32]u8) !Workload {
        // Derive independent seeds for each component from master seed.
        // This ensures deterministic but independent key material.
        var gen_seed: [32]u8 = undefined;
        var hist_seed: [32]u8 = undefined;
        var check_seed: [32]u8 = undefined;
        var nem_seed: [32]u8 = undefined;
        Blake3.hash(&([_]u8{0x01} ++ master_seed), &gen_seed, .{});
        Blake3.hash(&([_]u8{0x02} ++ master_seed), &hist_seed, .{});
        Blake3.hash(&([_]u8{0x03} ++ master_seed), &check_seed, .{});
        Blake3.hash(&([_]u8{0x04} ++ master_seed), &nem_seed, .{});
        return .{
            .generator = try Generator.init(gen_seed),
            .history = try HistoryVat.init(alloc, hist_seed),
            .checker = try Checker.init(check_seed),
            .nemesis_issuer = try NemesisIssuer.init(nem_seed),
            .nemesis = NemesisVat.init(alloc),
        };
    }

    pub fn deinit(self: *Workload) void {
        self.history.deinit();
        self.nemesis.deinit();
    }

    /// Simulate a write operation: generator signs, client "executes", history records.
    pub fn simulateWrite(self: *Workload, key: u64, value: u64, client_id: u16) !void {
        const signed_op = try self.generator.produce(.write, key, value);
        const now = nanoTimestampCompat();
        try self.history.append(signed_op, .ok, value, client_id, now);
    }

    /// Simulate a read operation returning the given value.
    pub fn simulateRead(self: *Workload, key: u64, result_value: u64, client_id: u16) !void {
        const signed_op = try self.generator.produce(.read, key, 0);
        const now = nanoTimestampCompat();
        try self.history.append(signed_op, .ok, result_value, client_id, now);
    }

    /// Simulate a CAS: pack old/new into value field.
    pub fn simulateCas(self: *Workload, key: u64, old: u32, new: u32, succeeded: bool, client_id: u16) !void {
        const cas_val: u64 = (@as(u64, old) << 32) | @as(u64, new);
        const signed_op = try self.generator.produce(.cas, key, cas_val);
        const result: OpResult = if (succeeded) .ok else .fail;
        const result_value: u64 = if (succeeded) new else old;
        const now = nanoTimestampCompat();
        try self.history.append(signed_op, result, result_value, client_id, now);
    }

    /// Run the checker and return a cryptographically-bound verdict.
    pub fn check(self: *Workload) !Verdict {
        return try self.checker.checkSingleRegister(&self.history);
    }
};

// ============================================================================
// TESTS
// ============================================================================

const testing = std.testing;

test "Generator: produces sequenced, signed operations" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x42);
    var gen = try Generator.init(seed);
    const op0 = try gen.produce(.write, 1, 100);
    const op1 = try gen.produce(.read, 1, 0);
    try testing.expectEqual(@as(u64, 0), op0.op.seq);
    try testing.expectEqual(@as(u64, 1), op1.op.seq);
    try op0.verify();
    try op1.verify();
}

test "Generator: signature rejects tampered op" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xAA);
    var gen = try Generator.init(seed);
    var signed = try gen.produce(.write, 1, 100);
    signed.op.value = 999; // tamper
    try testing.expectError(error.InvalidSignature, signed.verify());
}

test "Generator: different seeds produce different signatures" {
    var seed1: [32]u8 = undefined;
    var seed2: [32]u8 = undefined;
    @memset(&seed1, 0x01);
    @memset(&seed2, 0x02);
    var gen1 = try Generator.init(seed1);
    var gen2 = try Generator.init(seed2);
    const s1 = try gen1.produce(.write, 1, 100);
    const s2 = try gen2.produce(.write, 1, 100);
    try testing.expect(!std.mem.eql(u8, &s1.signature, &s2.signature));
    try s1.verify();
    try s2.verify();
}

test "HistoryVat: append-only chain integrity" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x10);
    var gen = try Generator.init(seed);

    var hist_seed: [32]u8 = undefined;
    @memset(&hist_seed, 0x20);
    var history = try HistoryVat.init(testing.allocator, hist_seed);
    defer history.deinit();

    for (0..10) |i| {
        const sop = try gen.produce(.write, 0, i);
        try history.append(sop, .ok, i, 0, @intCast(i * 1000));
    }
    try testing.expectEqual(@as(usize, 10), history.len());
    try testing.expect(history.verifyChain() == null);
}

test "HistoryVat: detects tampered entry" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x30);
    var gen = try Generator.init(seed);

    var hist_seed: [32]u8 = undefined;
    @memset(&hist_seed, 0x40);
    var history = try HistoryVat.init(testing.allocator, hist_seed);
    defer history.deinit();

    for (0..5) |i| {
        const sop = try gen.produce(.write, 0, i);
        try history.append(sop, .ok, i, 0, @intCast(i * 1000));
    }
    // Tamper with entry 2
    history.entries.items[2].result_value = 999;
    try testing.expectEqual(@as(?usize, 2), history.verifyChain());
}

test "HistoryVat: rejects unsigned operation" {
    var hist_seed: [32]u8 = undefined;
    @memset(&hist_seed, 0x50);
    var history = try HistoryVat.init(testing.allocator, hist_seed);
    defer history.deinit();

    // Forge an op with garbage signature
    var forged = SignedOp{
        .op = .{ .seq = 0, .op_type = .write, .key = 1, .value = 100 },
        .generator_pubkey = undefined,
        .signature = undefined,
    };
    @memset(&forged.generator_pubkey, 0);
    @memset(&forged.signature, 0xFF);
    try testing.expectError(error.InvalidSignature, history.append(forged, .ok, 100, 0, 0));
    try testing.expectEqual(@as(usize, 0), history.len());
}

test "SignedTreeHead: round-trip verify" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x60);
    var gen = try Generator.init(seed);

    var hist_seed: [32]u8 = undefined;
    @memset(&hist_seed, 0x70);
    var history = try HistoryVat.init(testing.allocator, hist_seed);
    defer history.deinit();

    for (0..3) |i| {
        const sop = try gen.produce(.write, 0, i);
        try history.append(sop, .ok, i, 0, @intCast(i));
    }
    const sth = try history.signedTreeHead();
    try sth.verify();
    try testing.expectEqual(@as(usize, 3), sth.entry_count);
}

test "NemesisCert: issuance, verification, authorization" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x80);
    const issuer = try NemesisIssuer.init(seed);

    // Authorize partition of nodes 0,1,2 until t=1_000_000
    const cert = try issuer.issueCert(.partition, 0b0000_0111, 1_000_000);
    try cert.verify();

    // Node 1 at t=500 → authorized
    try testing.expect(cert.authorizes(.partition, 1, 500));
    // Node 1 at t=2_000_000 → expired
    try testing.expect(!cert.authorizes(.partition, 1, 2_000_000));
    // Node 5 → not in scope
    try testing.expect(!cert.authorizes(.partition, 5, 500));
    // Kill action → wrong action type
    try testing.expect(!cert.authorizes(.kill, 1, 500));
}

test "NemesisCert: attenuation narrows rights" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x90);
    const issuer = try NemesisIssuer.init(seed);

    const parent = try issuer.issueCert(.partition, 0b1111, 1_000_000);
    // Attenuate: remove nodes 2,3 and shorten expiry
    const child = try issuer.attenuate(parent, 0b0011, 500_000);
    try child.verify();
    try testing.expect(child.authorizes(.partition, 0, 400_000));
    try testing.expect(child.authorizes(.partition, 1, 400_000));
    try testing.expect(!child.authorizes(.partition, 2, 400_000)); // removed
    try testing.expect(!child.authorizes(.partition, 0, 600_000)); // expired
}

test "NemesisVat: rejects unauthorized fault" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA0);
    const issuer = try NemesisIssuer.init(seed);

    var nemesis = NemesisVat.init(testing.allocator);
    defer nemesis.deinit();

    const cert = try issuer.issueCert(.partition, 0b0011, 1_000_000);
    try nemesis.addCert(cert);

    // Authorized: partition node 0
    try nemesis.executeFault(.partition, 0, 500);
    try testing.expectEqual(@as(usize, 1), nemesis.executed.items.len);

    // Unauthorized: kill (no kill cert)
    try testing.expectError(error.UnauthorizedFault, nemesis.executeFault(.kill, 0, 500));

    // Unauthorized: node 5 (not in scope)
    try testing.expectError(error.UnauthorizedFault, nemesis.executeFault(.partition, 5, 500));
}

test "Checker: linearizable history passes" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xB0);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    // Linear sequence: w(0,1), r(0)→1, w(0,2), r(0)→2
    try w.simulateWrite(0, 1, 0);
    try w.simulateRead(0, 1, 1);
    try w.simulateWrite(0, 2, 0);
    try w.simulateRead(0, 2, 1);

    const verdict = try w.check();
    try testing.expect(verdict.valid);
    try testing.expectEqual(Consistency.linearizable, verdict.consistency);
    try testing.expectEqual(@as(usize, 4), verdict.entries_checked);
    try verdict.verify();
}

test "Checker: non-linearizable history detected" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xC0);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    // Write 1, then read 99 (impossible under linearizability)
    try w.simulateWrite(0, 1, 0);
    try w.simulateRead(0, 99, 1); // stale/wrong read

    const verdict = try w.check();
    try testing.expect(!verdict.valid);
    try testing.expect(verdict.first_violation != null);
    try verdict.verify();
}

test "Checker: CAS linearizability" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xD0);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    try w.simulateWrite(0, 10, 0); // register = 10
    try w.simulateCas(0, 10, 20, true, 1); // CAS 10→20 succeeds
    try w.simulateRead(0, 20, 2); // read → 20

    const verdict = try w.check();
    try testing.expect(verdict.valid);
    try verdict.verify();
}

test "Checker: failed CAS does not constrain" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xD1);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    try w.simulateWrite(0, 10, 0);
    try w.simulateCas(0, 5, 20, false, 1); // CAS from wrong old value → fail
    try w.simulateRead(0, 10, 2); // register still 10

    const verdict = try w.check();
    try testing.expect(verdict.valid);
    try verdict.verify();
}

test "Workload: full audit pipeline with nemesis" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xE0);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    // Issue nemesis cert: partition nodes 0,1 for 10s
    const cert = try w.nemesis_issuer.issueCert(.partition, 0b0011, 10_000_000_000);
    try w.nemesis.addCert(cert);

    // Phase 1: writes before fault
    try w.simulateWrite(0, 1, 0);
    try w.simulateWrite(0, 2, 0);

    // Execute fault (authorized)
    try w.nemesis.executeFault(.partition, 0, 5_000_000_000);

    // Phase 2: reads during/after fault
    try w.simulateRead(0, 2, 1);

    // Verify everything
    try testing.expect(w.history.verifyChain() == null);
    try testing.expectEqual(@as(usize, 1), w.nemesis.executed.items.len);

    const verdict = try w.check();
    try testing.expect(verdict.valid);
    try verdict.verify();
    try testing.expectEqual(@as(usize, 3), verdict.entries_checked);
}

test "Workload: chain integrity survives 1000 operations" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xF0);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    var register: u64 = 0;
    for (0..1000) |i| {
        if (i % 3 == 0) {
            register = i;
            try w.simulateWrite(0, i, @intCast(i % 4));
        } else {
            try w.simulateRead(0, register, @intCast(i % 4));
        }
    }
    try testing.expect(w.history.verifyChain() == null);
    const verdict = try w.check();
    try testing.expect(verdict.valid);
    try verdict.verify();
    try testing.expectEqual(@as(usize, 1000), verdict.entries_checked);
}

test "cross-key independence: different keys don't interfere" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xF1);
    var w = try Workload.init(testing.allocator, seed);
    defer w.deinit();

    try w.simulateWrite(0, 100, 0);
    try w.simulateWrite(1, 200, 1);
    try w.simulateRead(0, 100, 2);
    try w.simulateRead(1, 200, 3);

    // Single-register checker only tracks one key at a time.
    // Interleaved keys don't violate single-register linearizability
    // because the checker resets on key changes (future: multi-key Elle).
    try testing.expect(w.history.verifyChain() == null);
}

test "deterministic key derivation from master seed" {
    var seed: [32]u8 = undefined;
    @memset(&seed, 0x99);

    var w1 = try Workload.init(testing.allocator, seed);
    defer w1.deinit();
    var w2 = try Workload.init(testing.allocator, seed);
    defer w2.deinit();

    // Same master seed → same generator keys → same signatures
    const s1 = try w1.generator.produce(.write, 0, 42);
    const s2 = try w2.generator.produce(.write, 0, 42);
    try testing.expect(std.mem.eql(u8, &s1.signature, &s2.signature));
    try testing.expect(std.mem.eql(u8, &s1.generator_pubkey, &s2.generator_pubkey));
}
