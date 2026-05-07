//! Transport-neutral BCI event schema.
//!
//! This module keeps contact impedance separate from EEG samples. Impedance
//! checks may contaminate EEG windows, so downstream cognitive classifiers
//! should read the quality gate before consuming a sample batch.

const std = @import("std");

pub const Trit = enum(i8) {
    minus = -1,
    zero = 0,
    plus = 1,

    pub fn asInt(self: Trit) i8 {
        return @intFromEnum(self);
    }
};

pub fn colorHexForTrit(trit: Trit) [7]u8 {
    return switch (trit) {
        .plus => [7]u8{ '#', '0', '0', 'E', '1', 'A', '9' },
        .zero => [7]u8{ '#', 'F', 'F', 'E', '6', '4', 'E' },
        .minus => [7]u8{ '#', 'F', '5', '0', '0', '2', '6' },
    };
}

pub const EventKind = enum {
    eeg_sample_batch,
    electrode_impedance,
    signal_quality,
    device_config,
    human_input,
    agent_intent,
    network_path,
    collision_resolved,

    pub fn tag(self: EventKind) []const u8 {
        return switch (self) {
            .eeg_sample_batch => "eeg/sample-batch",
            .electrode_impedance => "electrode/impedance",
            .signal_quality => "signal/quality",
            .device_config => "device/config",
            .human_input => "human/input",
            .agent_intent => "agent/intent",
            .network_path => "network/path",
            .collision_resolved => "collision/resolved",
        };
    }
};

pub const Source = enum {
    openbci_cyton,
    openbci_ganglion,
    cognionics_hd72,
    dsi24,
    lsl,
    emacs,
    agent,
    network,
    unknown,
};

pub const EventHeader = struct {
    kind: EventKind,
    source: Source = .unknown,
    seq: u64,
    tick: i128,
    parents: []const u64 = &.{},
};

pub const QualityStatus = enum {
    good,
    fair,
    poor,
    unknown,

    pub fn fromKohm(kohm: f32) QualityStatus {
        if (!std.math.isFinite(kohm) or kohm < 0) return .unknown;
        if (kohm <= 10.0) return .good;
        if (kohm <= 25.0) return .fair;
        return .poor;
    }

    pub fn weight(self: QualityStatus) f32 {
        return switch (self) {
            .good => 1.0,
            .fair => 0.65,
            .poor => 0.0,
            .unknown => 0.4,
        };
    }

    pub fn isBad(self: QualityStatus) bool {
        return self == .poor;
    }
};

pub const ImpedanceMode = enum {
    measured,
    estimated,
    flag_only,
};

pub const ImpedanceUnit = enum {
    kohm,
};

pub const ChannelImpedance = struct {
    idx: u16,
    name: []const u8 = "",
    kohm: ?f32 = null,
    status: QualityStatus = .unknown,

    pub fn measured(idx: u16, name: []const u8, kohm: f32) ChannelImpedance {
        return .{
            .idx = idx,
            .name = name,
            .kohm = kohm,
            .status = QualityStatus.fromKohm(kohm),
        };
    }

    pub fn flagOnly(idx: u16, name: []const u8, status: QualityStatus) ChannelImpedance {
        return .{
            .idx = idx,
            .name = name,
            .status = status,
        };
    }
};

pub const SampleQuality = struct {
    overall: f32,
    impedance_active: bool = false,
    bad_channels: []const u16 = &.{},

    pub fn trit(self: SampleQuality) Trit {
        return tritFromQuality(self.overall, self.bad_channels.len, self.impedance_active);
    }

    pub fn gatesCognition(self: SampleQuality) bool {
        return self.impedance_active or self.trit() == .minus;
    }
};

pub const ElectrodeImpedanceEvent = struct {
    header: EventHeader,
    mode: ImpedanceMode,
    unit: ImpedanceUnit = .kohm,
    channels: []const ChannelImpedance = &.{},
    quality_trit: Trit,
    impedance_active: bool,

    pub fn derivedQualityTrit(self: ElectrodeImpedanceEvent) Trit {
        return tritFromQuality(
            impedanceOverallQuality(self.channels, self.impedance_active),
            self.badChannelCount(),
            self.impedance_active,
        );
    }

    pub fn badChannelCount(self: ElectrodeImpedanceEvent) usize {
        var count: usize = 0;
        for (self.channels) |channel| {
            if (channel.status.isBad()) count += 1;
        }
        return count;
    }

    pub fn hasMeasuredValues(self: ElectrodeImpedanceEvent) bool {
        for (self.channels) |channel| {
            if (channel.kohm != null) return true;
        }
        return false;
    }
};

pub const SignalQualityEvent = struct {
    header: EventHeader,
    overall: f32,
    impedance_active: bool,
    bad_channels: []const u16 = &.{},
    dropped_samples: u32 = 0,
    flatline_channels: u16 = 0,
    saturated_channels: u16 = 0,
    quality_trit: Trit,

    pub fn sampleQuality(self: SignalQualityEvent) SampleQuality {
        return .{
            .overall = self.overall,
            .impedance_active = self.impedance_active,
            .bad_channels = self.bad_channels,
        };
    }
};

pub const EegSampleBatchEvent = struct {
    header: EventHeader,
    tick_start: i128,
    tick_stride: u128,
    rate_hz: u32,
    channels: u16,
    sample_count: u32,
    quality: SampleQuality,
    trit: Trit,
    gf3_sum: i32,
    color_hex: [7]u8,
};

pub fn tritFromQuality(overall: f32, bad_channel_count: usize, impedance_active: bool) Trit {
    if (impedance_active or bad_channel_count > 0) return .minus;

    const q = clampQuality(overall);
    if (q < 0.40) return .minus;
    if (q < 0.80) return .zero;
    return .plus;
}

pub fn impedanceOverallQuality(channels: []const ChannelImpedance, impedance_active: bool) f32 {
    if (channels.len == 0) return if (impedance_active) 0.0 else 1.0;

    var total: f32 = 0.0;
    for (channels) |channel| total += channel.status.weight();
    return clampQuality(total / @as(f32, @floatFromInt(channels.len)));
}

pub fn collectBadImpedanceChannels(channels: []const ChannelImpedance, out: []u16) []const u16 {
    var count: usize = 0;
    for (channels) |channel| {
        if (channel.status.isBad() and count < out.len) {
            out[count] = channel.idx;
            count += 1;
        }
    }
    return out[0..count];
}

fn clampQuality(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0.0;
    return @max(0.0, @min(1.0, value));
}

test "kohm thresholds classify contact quality" {
    try std.testing.expectEqual(QualityStatus.good, QualityStatus.fromKohm(5.2));
    try std.testing.expectEqual(QualityStatus.fair, QualityStatus.fromKohm(12.4));
    try std.testing.expectEqual(QualityStatus.poor, QualityStatus.fromKohm(31.0));
    try std.testing.expectEqual(QualityStatus.unknown, QualityStatus.fromKohm(-1.0));
}

test "trit colors match BCI receiver palette" {
    try std.testing.expectEqualStrings("#00E1A9", &colorHexForTrit(.plus));
    try std.testing.expectEqualStrings("#FFE64E", &colorHexForTrit(.zero));
    try std.testing.expectEqualStrings("#F50026", &colorHexForTrit(.minus));
}

test "active impedance gates cognition as minus trit" {
    const quality = SampleQuality{
        .overall = 1.0,
        .impedance_active = true,
    };

    try std.testing.expectEqual(Trit.minus, quality.trit());
    try std.testing.expect(quality.gatesCognition());
}

test "bad impedance channels are projected by electrode index" {
    const channels = [_]ChannelImpedance{
        ChannelImpedance.measured(0, "Fp1", 5.2),
        ChannelImpedance.measured(1, "Fp2", 12.4),
        ChannelImpedance.measured(7, "T7", 40.0),
    };
    var scratch: [4]u16 = undefined;

    const bad = collectBadImpedanceChannels(&channels, &scratch);

    try std.testing.expectEqual(@as(usize, 1), bad.len);
    try std.testing.expectEqual(@as(u16, 7), bad[0]);
}

test "flag-only impedance carries no measured values but still gates quality" {
    const event = ElectrodeImpedanceEvent{
        .header = .{
            .kind = .electrode_impedance,
            .source = .dsi24,
            .seq = 42,
            .tick = 47040000,
        },
        .mode = .flag_only,
        .quality_trit = .minus,
        .impedance_active = true,
    };

    try std.testing.expect(!event.hasMeasuredValues());
    try std.testing.expectEqual(@as(usize, 0), event.badChannelCount());
    try std.testing.expectEqual(Trit.minus, event.derivedQualityTrit());
}

test "signal quality event projects sample gate" {
    const bad_channels = [_]u16{ 2, 5 };
    const event = SignalQualityEvent{
        .header = .{
            .kind = .signal_quality,
            .source = .openbci_cyton,
            .seq = 9,
            .tick = 141120000,
        },
        .overall = 0.95,
        .impedance_active = false,
        .bad_channels = &bad_channels,
        .quality_trit = .minus,
    };

    const quality = event.sampleQuality();
    try std.testing.expectEqual(Trit.minus, quality.trit());
    try std.testing.expect(quality.gatesCognition());
}
