//! Cortical source priors for scalp EEG event projections.
//!
//! This is a source model, not a measurement claim: scalp EEG reflects
//! population-level postsynaptic fields, not individual pyramidal neuron spikes.

const std = @import("std");

pub const CorticalRegion = enum {
    prefrontal,
    frontal,
    central_sensorimotor,
    temporal,
    parietal,
    occipital,
    reference_or_aux,
    unknown,
};

pub const NeuronPopulation = enum {
    pyramidal_population,
    mixed_cortical_population,
    reference_or_aux,
    unknown,
};

pub const SourceConfidence = enum {
    montage_prior,
    source_localized,
};

pub const CorticalSourcePrior = struct {
    channel_label: []const u8,
    region: CorticalRegion,
    population: NeuronPopulation,
    confidence: SourceConfidence = .montage_prior,

    pub fn isParietalPyramidal(self: CorticalSourcePrior) bool {
        return self.region == .parietal and self.population == .pyramidal_population;
    }
};

pub fn priorForChannel(label: []const u8) CorticalSourcePrior {
    return .{
        .channel_label = label,
        .region = regionForChannel(label),
        .population = populationForRegion(regionForChannel(label)),
    };
}

pub fn regionForChannel(label: []const u8) CorticalRegion {
    if (oneOf(label, &.{ "Fp1", "Fp2" })) return .prefrontal;
    if (oneOf(label, &.{ "F7", "F3", "Fz", "F4", "F8" })) return .frontal;
    if (oneOf(label, &.{ "C3", "Cz", "C4" })) return .central_sensorimotor;
    if (oneOf(label, &.{ "T7", "T8" })) return .temporal;
    if (oneOf(label, &.{ "P7", "P3", "Pz", "P4", "P8" })) return .parietal;
    if (oneOf(label, &.{ "O1", "O2" })) return .occipital;
    if (oneOf(label, &.{ "A1", "A2", "AUX1", "AUX2", "AUX3" })) return .reference_or_aux;
    return .unknown;
}

pub fn populationForRegion(region: CorticalRegion) NeuronPopulation {
    return switch (region) {
        .prefrontal,
        .frontal,
        .central_sensorimotor,
        .temporal,
        .parietal,
        .occipital,
        => .pyramidal_population,
        .reference_or_aux => .reference_or_aux,
        .unknown => .unknown,
    };
}

pub fn countParietalPyramidal(labels: []const []const u8) usize {
    var count: usize = 0;
    for (labels) |label| {
        if (priorForChannel(label).isParietalPyramidal()) count += 1;
    }
    return count;
}

fn oneOf(label: []const u8, labels: []const []const u8) bool {
    for (labels) |candidate| {
        if (std.mem.eql(u8, label, candidate)) return true;
    }
    return false;
}

test "parietal scalp channels map to pyramidal population prior" {
    inline for (.{ "P7", "P3", "Pz", "P4", "P8" }) |label| {
        const prior = priorForChannel(label);
        try std.testing.expectEqual(CorticalRegion.parietal, prior.region);
        try std.testing.expectEqual(NeuronPopulation.pyramidal_population, prior.population);
        try std.testing.expect(prior.isParietalPyramidal());
    }
}

test "reference and aux channels do not claim cortical pyramidal source" {
    inline for (.{ "A1", "A2", "AUX1" }) |label| {
        const prior = priorForChannel(label);
        try std.testing.expectEqual(CorticalRegion.reference_or_aux, prior.region);
        try std.testing.expectEqual(NeuronPopulation.reference_or_aux, prior.population);
        try std.testing.expect(!prior.isParietalPyramidal());
    }
}

test "Cyton montage exposes two parietal pyramidal priors" {
    const cyton_labels = [_][]const u8{ "Fp1", "Fp2", "C3", "C4", "P3", "P4", "O1", "O2" };
    try std.testing.expectEqual(@as(usize, 2), countParietalPyramidal(&cyton_labels));
}

test "DSI-24 montage exposes five parietal pyramidal priors" {
    const dsi24_labels = [_][]const u8{
        "Fp1", "Fp2", "F7", "F3", "Fz", "F4", "F8",
        "T7",  "C3",  "Cz", "C4", "T8", "P7", "P3",
        "Pz",  "P4",  "P8", "O1", "O2", "A1", "A2",
    };
    try std.testing.expectEqual(@as(usize, 5), countParietalPyramidal(&dsi24_labels));
}
