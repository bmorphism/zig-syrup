//! OpenBCI Cyton projection into the transport-neutral BCI event schema.

const std = @import("std");
const cyton = @import("cyton_parser");
const bci_event = @import("bci_event");

pub const CYTON_TICKS_PER_SAMPLE: u128 = 564480;
pub const CYTON_SAMPLE_RATE_HZ: u32 = 250;

pub fn sampleQuality(
    overall: f32,
    bad_channels: []const u16,
    impedance_active: bool,
) bci_event.SampleQuality {
    return .{
        .overall = overall,
        .impedance_active = impedance_active,
        .bad_channels = bad_channels,
    };
}

pub fn sampleBatchEvent(
    sample: cyton.CytonSample,
    overall: f32,
    bad_channels: []const u16,
    impedance_active: bool,
    parents: []const u64,
) bci_event.EegSampleBatchEvent {
    const quality = sampleQuality(overall, bad_channels, impedance_active);
    const trit = quality.trit();

    return .{
        .header = .{
            .kind = .eeg_sample_batch,
            .source = .openbci_cyton,
            .seq = sample.sample_number,
            .tick = sample.timestamp,
            .parents = parents,
        },
        .tick_start = sample.timestamp,
        .tick_stride = CYTON_TICKS_PER_SAMPLE,
        .rate_hz = CYTON_SAMPLE_RATE_HZ,
        .channels = cyton.CYTON_NUM_CHANNELS,
        .sample_count = 1,
        .quality = quality,
        .trit = trit,
        .gf3_sum = @as(i32, trit.asInt()),
        .color_hex = bci_event.colorHexForTrit(trit),
    };
}

pub fn measuredImpedanceEvent(
    seq: u64,
    tick: i128,
    channels: []const bci_event.ChannelImpedance,
    impedance_active: bool,
    parents: []const u64,
) bci_event.ElectrodeImpedanceEvent {
    const overall = bci_event.impedanceOverallQuality(channels, impedance_active);
    const bad_count = countBadChannels(channels);

    return .{
        .header = .{
            .kind = .electrode_impedance,
            .source = .openbci_cyton,
            .seq = seq,
            .tick = tick,
            .parents = parents,
        },
        .mode = .measured,
        .channels = channels,
        .quality_trit = bci_event.tritFromQuality(overall, bad_count, impedance_active),
        .impedance_active = impedance_active,
    };
}

pub fn signalQualityFromImpedance(
    seq: u64,
    tick: i128,
    channels: []const bci_event.ChannelImpedance,
    bad_channel_out: []u16,
    impedance_active: bool,
    parents: []const u64,
) bci_event.SignalQualityEvent {
    const bad_channels = bci_event.collectBadImpedanceChannels(channels, bad_channel_out);
    const overall = bci_event.impedanceOverallQuality(channels, impedance_active);

    return .{
        .header = .{
            .kind = .signal_quality,
            .source = .openbci_cyton,
            .seq = seq,
            .tick = tick,
            .parents = parents,
        },
        .overall = overall,
        .impedance_active = impedance_active,
        .bad_channels = bad_channels,
        .quality_trit = bci_event.tritFromQuality(overall, bad_channels.len, impedance_active),
    };
}

fn countBadChannels(channels: []const bci_event.ChannelImpedance) usize {
    var count: usize = 0;
    for (channels) |channel| {
        if (channel.status.isBad()) count += 1;
    }
    return count;
}

test "Cyton sample timestamp projects directly to gated sample batch" {
    const sample = cyton.CytonSample{
        .timestamp = 1_128_960,
        .sample_number = 7,
        .channels = [_]f32{0} ** cyton.CYTON_NUM_CHANNELS,
        .accel = [_]i16{0} ** 3,
    };

    const batch = sampleBatchEvent(sample, 0.99, &.{}, true, &.{});

    try std.testing.expectEqual(bci_event.EventKind.eeg_sample_batch, batch.header.kind);
    try std.testing.expectEqual(bci_event.Source.openbci_cyton, batch.header.source);
    try std.testing.expectEqual(@as(u64, 7), batch.header.seq);
    try std.testing.expectEqual(@as(i128, 1_128_960), batch.header.tick);
    try std.testing.expectEqual(CYTON_TICKS_PER_SAMPLE, batch.tick_stride);
    try std.testing.expectEqual(CYTON_SAMPLE_RATE_HZ, batch.rate_hz);
    try std.testing.expectEqual(@as(u16, cyton.CYTON_NUM_CHANNELS), batch.channels);
    try std.testing.expect(batch.quality.gatesCognition());
    try std.testing.expectEqual(bci_event.Trit.minus, batch.trit);
    try std.testing.expectEqualStrings("#F50026", &batch.color_hex);
}

test "Cyton measured impedance snapshot exposes bad channels" {
    const channels = [_]bci_event.ChannelImpedance{
        bci_event.ChannelImpedance.measured(0, "Fp1", 5.2),
        bci_event.ChannelImpedance.measured(1, "Fp2", 14.0),
        bci_event.ChannelImpedance.measured(2, "C3", 31.0),
    };

    const event = measuredImpedanceEvent(99, 2_000, &channels, false, &.{});

    try std.testing.expectEqual(bci_event.EventKind.electrode_impedance, event.header.kind);
    try std.testing.expectEqual(bci_event.Source.openbci_cyton, event.header.source);
    try std.testing.expectEqual(bci_event.ImpedanceMode.measured, event.mode);
    try std.testing.expect(event.hasMeasuredValues());
    try std.testing.expectEqual(@as(usize, 1), event.badChannelCount());
    try std.testing.expectEqual(bci_event.Trit.minus, event.quality_trit);
}

test "Cyton measured impedance projects signal quality with caller-owned bad slice" {
    const channels = [_]bci_event.ChannelImpedance{
        bci_event.ChannelImpedance.measured(0, "Fp1", 4.0),
        bci_event.ChannelImpedance.measured(1, "Fp2", 8.5),
        bci_event.ChannelImpedance.measured(2, "C3", 27.0),
    };
    var bad: [cyton.CYTON_NUM_CHANNELS]u16 = undefined;

    const event = signalQualityFromImpedance(100, 3_000, &channels, &bad, false, &.{});

    try std.testing.expectEqual(bci_event.EventKind.signal_quality, event.header.kind);
    try std.testing.expectEqual(@as(usize, 1), event.bad_channels.len);
    try std.testing.expectEqual(@as(u16, 2), event.bad_channels[0]);
    try std.testing.expectEqual(bci_event.Trit.minus, event.quality_trit);
}

test "Cyton inactive high-quality sample batch remains plus" {
    const sample = cyton.CytonSample{
        .timestamp = 0,
        .sample_number = 42,
        .channels = [_]f32{0} ** cyton.CYTON_NUM_CHANNELS,
        .accel = [_]i16{0} ** 3,
    };

    const batch = sampleBatchEvent(sample, 0.95, &.{}, false, &.{});

    try std.testing.expect(!batch.quality.gatesCognition());
    try std.testing.expectEqual(bci_event.Trit.plus, batch.trit);
    try std.testing.expectEqual(@as(i32, 1), batch.gf3_sum);
    try std.testing.expectEqualStrings("#00E1A9", &batch.color_hex);
}
