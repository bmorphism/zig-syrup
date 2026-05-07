//! EEG source priors under anesthesia.
//!
//! This module is for labeling and analysis gates. It is not a medical monitor
//! and does not infer anesthetic depth from EEG by itself.

const std = @import("std");
const cortical_source = @import("cortical_source");

pub const AnesthesiaRegime = enum {
    none,
    propofol_like_gabaergic,
    volatile_gabaergic,
    ketamine_like_nmda,
    burst_suppression,
    unknown,
};

pub const SpectralPrior = enum {
    baseline,
    slow_alpha_synchrony,
    gamma_dissociation,
    suppression_alternation,
    unknown,
};

pub const PyramidalPopulationEffect = enum {
    baseline,
    synchronized_population_fields,
    dissociated_excitation_switch,
    suppressed_synaptic_activity,
    unknown,
};

pub const AnesthesiaEegPrior = struct {
    regime: AnesthesiaRegime,
    spectral_prior: SpectralPrior,
    pyramidal_effect: PyramidalPopulationEffect,
    frontoparietal_connectivity_disruption: bool,
    gates_online_bci: bool,

    pub fn isProductionClean(self: AnesthesiaEegPrior) bool {
        return self.regime == .none and !self.gates_online_bci;
    }
};

pub fn priorForRegime(regime: AnesthesiaRegime) AnesthesiaEegPrior {
    return switch (regime) {
        .none => .{
            .regime = .none,
            .spectral_prior = .baseline,
            .pyramidal_effect = .baseline,
            .frontoparietal_connectivity_disruption = false,
            .gates_online_bci = false,
        },
        .propofol_like_gabaergic,
        .volatile_gabaergic,
        => .{
            .regime = regime,
            .spectral_prior = .slow_alpha_synchrony,
            .pyramidal_effect = .synchronized_population_fields,
            .frontoparietal_connectivity_disruption = true,
            .gates_online_bci = true,
        },
        .ketamine_like_nmda => .{
            .regime = .ketamine_like_nmda,
            .spectral_prior = .gamma_dissociation,
            .pyramidal_effect = .dissociated_excitation_switch,
            .frontoparietal_connectivity_disruption = true,
            .gates_online_bci = true,
        },
        .burst_suppression => .{
            .regime = .burst_suppression,
            .spectral_prior = .suppression_alternation,
            .pyramidal_effect = .suppressed_synaptic_activity,
            .frontoparietal_connectivity_disruption = true,
            .gates_online_bci = true,
        },
        .unknown => .{
            .regime = .unknown,
            .spectral_prior = .unknown,
            .pyramidal_effect = .unknown,
            .frontoparietal_connectivity_disruption = true,
            .gates_online_bci = true,
        },
    };
}

pub fn gatesParietalPyramidalBci(
    regime: AnesthesiaRegime,
    source: cortical_source.CorticalSourcePrior,
) bool {
    return source.isParietalPyramidal() and priorForRegime(regime).gates_online_bci;
}

test "awake parietal pyramidal prior remains production clean" {
    const source = cortical_source.priorForChannel("Pz");
    const prior = priorForRegime(.none);

    try std.testing.expect(source.isParietalPyramidal());
    try std.testing.expect(prior.isProductionClean());
    try std.testing.expect(!gatesParietalPyramidalBci(.none, source));
}

test "propofol-like anesthesia gates parietal pyramidal online BCI" {
    const source = cortical_source.priorForChannel("P4");
    const prior = priorForRegime(.propofol_like_gabaergic);

    try std.testing.expectEqual(SpectralPrior.slow_alpha_synchrony, prior.spectral_prior);
    try std.testing.expectEqual(PyramidalPopulationEffect.synchronized_population_fields, prior.pyramidal_effect);
    try std.testing.expect(prior.frontoparietal_connectivity_disruption);
    try std.testing.expect(gatesParietalPyramidalBci(.propofol_like_gabaergic, source));
}

test "ketamine-like anesthesia is not folded into propofol spectral prior" {
    const prior = priorForRegime(.ketamine_like_nmda);

    try std.testing.expectEqual(SpectralPrior.gamma_dissociation, prior.spectral_prior);
    try std.testing.expectEqual(PyramidalPopulationEffect.dissociated_excitation_switch, prior.pyramidal_effect);
    try std.testing.expect(prior.gates_online_bci);
}

test "burst suppression is an analysis gate, not a source localization claim" {
    const aux = cortical_source.priorForChannel("A1");
    const prior = priorForRegime(.burst_suppression);

    try std.testing.expectEqual(SpectralPrior.suppression_alternation, prior.spectral_prior);
    try std.testing.expectEqual(PyramidalPopulationEffect.suppressed_synaptic_activity, prior.pyramidal_effect);
    try std.testing.expect(prior.gates_online_bci);
    try std.testing.expect(!gatesParietalPyramidalBci(.burst_suppression, aux));
}
