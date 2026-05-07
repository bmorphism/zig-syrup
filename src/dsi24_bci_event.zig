//! DSI-24 projection into the transport-neutral BCI event schema.

const std = @import("std");
const dsi24 = @import("dsi24_parser");
const bci_event = @import("bci_event");

pub const DSI24_TICKS_PER_SAMPLE: u128 = 470400;
pub const DSI24_SAMPLE_RATE_HZ: u32 = 300;

pub fn tickForSample(origin_tick: i128, origin_counter: u32, sample_counter: u32) i128 {
    if (sample_counter >= origin_counter) {
        const delta = @as(i128, sample_counter - origin_counter);
        return origin_tick + delta * @as(i128, @intCast(DSI24_TICKS_PER_SAMPLE));
    }

    const delta = @as(i128, origin_counter - sample_counter);
    return origin_tick - delta * @as(i128, @intCast(DSI24_TICKS_PER_SAMPLE));
}

pub fn impedanceEvent(
    sample: dsi24.DSI24Sample,
    origin_tick: i128,
    origin_counter: u32,
    parents: []const u64,
) bci_event.ElectrodeImpedanceEvent {
    const active = sample.impedance_flag != 0;
    const trit = if (active) bci_event.Trit.minus else bci_event.Trit.plus;

    return .{
        .header = .{
            .kind = .electrode_impedance,
            .source = .dsi24,
            .seq = sample.sample_counter,
            .tick = tickForSample(origin_tick, origin_counter, sample.sample_counter),
            .parents = parents,
        },
        .mode = .flag_only,
        .quality_trit = trit,
        .impedance_active = active,
    };
}

pub fn signalQualityEvent(
    sample: dsi24.DSI24Sample,
    origin_tick: i128,
    origin_counter: u32,
    overall: f32,
    bad_channels: []const u16,
    parents: []const u64,
) bci_event.SignalQualityEvent {
    const active = sample.impedance_flag != 0;

    return .{
        .header = .{
            .kind = .signal_quality,
            .source = .dsi24,
            .seq = sample.sample_counter,
            .tick = tickForSample(origin_tick, origin_counter, sample.sample_counter),
            .parents = parents,
        },
        .overall = overall,
        .impedance_active = active,
        .bad_channels = bad_channels,
        .quality_trit = bci_event.tritFromQuality(overall, bad_channels.len, active),
    };
}

pub fn sampleQuality(
    sample: dsi24.DSI24Sample,
    overall: f32,
    bad_channels: []const u16,
) bci_event.SampleQuality {
    return .{
        .overall = overall,
        .impedance_active = sample.impedance_flag != 0,
        .bad_channels = bad_channels,
    };
}

pub fn sampleBatchEvent(
    sample: dsi24.DSI24Sample,
    origin_tick: i128,
    origin_counter: u32,
    overall: f32,
    bad_channels: []const u16,
    parents: []const u64,
) bci_event.EegSampleBatchEvent {
    const tick = tickForSample(origin_tick, origin_counter, sample.sample_counter);
    const quality = sampleQuality(sample, overall, bad_channels);
    const trit = quality.trit();

    return .{
        .header = .{
            .kind = .eeg_sample_batch,
            .source = .dsi24,
            .seq = sample.sample_counter,
            .tick = tick,
            .parents = parents,
        },
        .tick_start = tick,
        .tick_stride = DSI24_TICKS_PER_SAMPLE,
        .rate_hz = DSI24_SAMPLE_RATE_HZ,
        .channels = dsi24.DSI24_NUM_EEG_CHANNELS,
        .sample_count = 1,
        .quality = quality,
        .trit = trit,
        .gf3_sum = @as(i32, trit.asInt()),
        .color_hex = bci_event.colorHexForTrit(trit),
    };
}

test "DSI-24 sample counter projects to exact trit-tick stride" {
    try std.testing.expectEqual(@as(i128, 1_000_000), tickForSample(1_000_000, 10, 10));
    try std.testing.expectEqual(@as(i128, 1_470_400), tickForSample(1_000_000, 10, 11));
    try std.testing.expectEqual(@as(i128, 529_600), tickForSample(1_000_000, 10, 9));
}

test "active DSI-24 impedance flag becomes flag-only minus event" {
    const sample = dsi24.DSI24Sample{
        .timestamp_us = 0,
        .sample_counter = 42,
        .eeg_channels = [_]f32{0} ** dsi24.DSI24_NUM_EEG_CHANNELS,
        .aux_channels = [_]f32{0} ** dsi24.DSI24_NUM_AUX_CHANNELS,
        .trigger = 0,
        .battery_pct = 90,
        .impedance_flag = 1,
    };

    const event = impedanceEvent(sample, 1000, 40, &.{});

    try std.testing.expectEqual(bci_event.EventKind.electrode_impedance, event.header.kind);
    try std.testing.expectEqual(bci_event.Source.dsi24, event.header.source);
    try std.testing.expectEqual(@as(u64, 42), event.header.seq);
    try std.testing.expectEqual(bci_event.ImpedanceMode.flag_only, event.mode);
    try std.testing.expectEqual(bci_event.Trit.minus, event.quality_trit);
    try std.testing.expect(event.impedance_active);
    try std.testing.expect(!event.hasMeasuredValues());
}

test "inactive DSI-24 impedance flag leaves signal quality ungated" {
    const sample = dsi24.DSI24Sample{
        .timestamp_us = 0,
        .sample_counter = 7,
        .eeg_channels = [_]f32{0} ** dsi24.DSI24_NUM_EEG_CHANNELS,
        .aux_channels = [_]f32{0} ** dsi24.DSI24_NUM_AUX_CHANNELS,
        .trigger = 0,
        .battery_pct = 90,
        .impedance_flag = 0,
    };

    const event = signalQualityEvent(sample, 0, 7, 0.95, &.{}, &.{});
    const quality = event.sampleQuality();

    try std.testing.expectEqual(bci_event.EventKind.signal_quality, event.header.kind);
    try std.testing.expectEqual(bci_event.Trit.plus, event.quality_trit);
    try std.testing.expect(!quality.gatesCognition());
}

test "active DSI-24 impedance flag gates EEG sample batch" {
    const sample = dsi24.DSI24Sample{
        .timestamp_us = 0,
        .sample_counter = 12,
        .eeg_channels = [_]f32{0} ** dsi24.DSI24_NUM_EEG_CHANNELS,
        .aux_channels = [_]f32{0} ** dsi24.DSI24_NUM_AUX_CHANNELS,
        .trigger = 0,
        .battery_pct = 90,
        .impedance_flag = 1,
    };

    const batch = sampleBatchEvent(sample, 1_000, 10, 0.99, &.{}, &.{});

    try std.testing.expectEqual(bci_event.EventKind.eeg_sample_batch, batch.header.kind);
    try std.testing.expectEqual(@as(i128, 941_800), batch.tick_start);
    try std.testing.expectEqual(DSI24_TICKS_PER_SAMPLE, batch.tick_stride);
    try std.testing.expectEqual(DSI24_SAMPLE_RATE_HZ, batch.rate_hz);
    try std.testing.expectEqual(@as(u16, dsi24.DSI24_NUM_EEG_CHANNELS), batch.channels);
    try std.testing.expectEqual(@as(u32, 1), batch.sample_count);
    try std.testing.expect(batch.quality.impedance_active);
    try std.testing.expect(batch.quality.gatesCognition());
    try std.testing.expectEqual(bci_event.Trit.minus, batch.trit);
    try std.testing.expectEqual(@as(i32, -1), batch.gf3_sum);
    try std.testing.expectEqualStrings("#F50026", &batch.color_hex);
}

test "inactive high-quality DSI-24 sample batch remains plus" {
    const sample = dsi24.DSI24Sample{
        .timestamp_us = 0,
        .sample_counter = 12,
        .eeg_channels = [_]f32{0} ** dsi24.DSI24_NUM_EEG_CHANNELS,
        .aux_channels = [_]f32{0} ** dsi24.DSI24_NUM_AUX_CHANNELS,
        .trigger = 0,
        .battery_pct = 90,
        .impedance_flag = 0,
    };

    const batch = sampleBatchEvent(sample, 1_000, 12, 0.95, &.{}, &.{});

    try std.testing.expect(!batch.quality.gatesCognition());
    try std.testing.expectEqual(bci_event.Trit.plus, batch.trit);
    try std.testing.expectEqual(@as(i32, 1), batch.gf3_sum);
    try std.testing.expectEqualStrings("#00E1A9", &batch.color_hex);
}
