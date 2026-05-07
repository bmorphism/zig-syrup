#!/usr/bin/env julia
# fuzz_tempering.jl — Parallel tempering fuzzer for zig-syrup numeric core.
#
# Uses Pigeons.jl for parallel tempering exploration of the input space,
# pure Julia reference implementations for cross-validation, and
# Comrade.jl-style differentiable coherence for gradient-based probing.
#
# Usage:
#   julia --project=. -e 'using Pkg; Pkg.add(["Pigeons", "Random", "Printf"])'
#   julia fuzz_tempering.jl [path/to/libzig_fuzz.dylib]
#
# TRIT = -1 (verification/validation)

using Random
using Printf

# Pigeons.jl: top-level conditional import to avoid world-age barriers
const HAS_PIGEONS = try
    @eval using Pigeons
    true
catch
    false
end

# ============================================================================
# Locate shared library
# ============================================================================

const DEFAULT_LIB = joinpath(@__DIR__, "..", "zig-out", "lib", Sys.isapple() ? "libzig_fuzz.dylib" : "libzig_fuzz.so")

function find_lib()
    if length(ARGS) >= 1 && isfile(ARGS[1])
        return ARGS[1]
    elseif isfile(DEFAULT_LIB)
        return DEFAULT_LIB
    else
        error("Cannot find libzig_fuzz. Build with: zig build fuzz-lib\nOr pass path: julia fuzz_tempering.jl /path/to/libzig_fuzz.dylib")
    end
end

const LIBFUZZ = find_lib()
@info "Using library" LIBFUZZ

# ============================================================================
# C-ABI wrappers (ccall into Zig)
# ============================================================================

struct FuzzColorF64
    r::Float64
    g::Float64
    b::Float64
end

struct FuzzColorU8
    r::UInt8
    g::UInt8
    b::UInt8
    _pad::UInt8
end

zig_splitmix64(x::UInt64) = ccall((:fuzz_splitmix64, LIBFUZZ), UInt64, (UInt64,), x)
zig_mix_gamma(z::UInt64) = ccall((:fuzz_mix_gamma, LIBFUZZ), UInt64, (UInt64,), z)
zig_golden() = ccall((:fuzz_golden, LIBFUZZ), UInt64, ())
zig_color_from_u64(v::UInt64) = ccall((:fuzz_color_from_u64, LIBFUZZ), FuzzColorF64, (UInt64,), v)
zig_color_at_f64(idx::UInt64, seed::UInt64) = ccall((:fuzz_color_at_f64, LIBFUZZ), FuzzColorF64, (UInt64, UInt64), idx, seed)
zig_hsl_to_rgb(h, s, l) = ccall((:fuzz_hsl_to_rgb, LIBFUZZ), FuzzColorF64, (Float64, Float64, Float64), h, s, l)
zig_compute_hue(seed::UInt64, idx::UInt64) = ccall((:fuzz_compute_hue, LIBFUZZ), Float64, (UInt64, UInt64), seed, idx)
zig_compute_saturation(seed::UInt64, it::UInt64) = ccall((:fuzz_compute_saturation, LIBFUZZ), Float64, (UInt64, UInt64), seed, it)
zig_compute_lightness(seed::UInt64, d::UInt64) = ccall((:fuzz_compute_lightness, LIBFUZZ), Float64, (UInt64, UInt64), seed, d)
zig_color_id_trit(r, g, b) = ccall((:fuzz_color_id_trit, LIBFUZZ), Int8, (UInt8, UInt8, UInt8), r, g, b)
zig_color_id_pack(r, g, b) = ccall((:fuzz_color_id_pack, LIBFUZZ), UInt32, (UInt8, UInt8, UInt8), r, g, b)
zig_color_id_unpack(v::UInt32) = ccall((:fuzz_color_id_unpack, LIBFUZZ), FuzzColorU8, (UInt32,), v)
zig_sound_from_color(r, g, b) = ccall((:fuzz_sound_from_color, LIBFUZZ), Float64, (UInt8, UInt8, UInt8), r, g, b)
zig_sound_from_actor_id(aid::UInt32, seed::UInt64) = ccall((:fuzz_sound_from_actor_id, LIBFUZZ), Float64, (UInt32, UInt64), aid, seed)
zig_midi_note_from_hz(hz) = ccall((:fuzz_midi_note_from_hz, LIBFUZZ), UInt8, (Float64,), hz)
zig_midi_note_from_color(r, g, b) = ccall((:fuzz_midi_note_from_color, LIBFUZZ), UInt8, (UInt8, UInt8, UInt8), r, g, b)
zig_register_color(aid::UInt32, seed::UInt64) = ccall((:fuzz_register_color, LIBFUZZ), FuzzColorU8, (UInt32, UInt64), aid, seed)
zig_gf3_trit_from_sum(r, g, b) = ccall((:fuzz_gf3_trit_from_sum, LIBFUZZ), Int8, (UInt16, UInt16, UInt16), r, g, b)
zig_gf3_conserved_3(t1, t2, t3) = ccall((:fuzz_gf3_conserved_3, LIBFUZZ), Bool, (Int8, Int8, Int8), t1, t2, t3)
zig_rng_init(seed::UInt64) = ccall((:fuzz_rng_init, LIBFUZZ), Cvoid, (UInt64,), seed)
zig_rng_split() = ccall((:fuzz_rng_split, LIBFUZZ), UInt64, ())
zig_rng_next_color() = ccall((:fuzz_rng_next_color, LIBFUZZ), FuzzColorF64, ())
zig_rng_invocation() = ccall((:fuzz_rng_invocation, LIBFUZZ), UInt64, ())
zig_interval_semitones(a, b) = ccall((:fuzz_interval_semitones, LIBFUZZ), Float64, (Float64, Float64), a, b)
zig_musical_selector_ratio(s::UInt8) = ccall((:fuzz_musical_selector_ratio, LIBFUZZ), Float64, (UInt8,), s)

# ============================================================================
# Pure Julia reference implementations
# ============================================================================

const GOLDEN = 0x9e3779b97f4a7c15
const MIX1 = 0xbf58476d1ce4e5b9
const MIX2 = 0x94d049bb133111eb
const GAY_SEED = UInt64(1069)

function jl_splitmix64(input::UInt64)
    x = input + GOLDEN  # wrapping add via unsigned overflow
    x = xor(x, x >> 30) * MIX1
    x = xor(x, x >> 27) * MIX2
    return xor(x, x >> 31)
end

function jl_mix_gamma(z::UInt64)
    g = jl_splitmix64(z) | UInt64(1)
    if count_ones(xor(g, g >> 1)) < 24
        g = xor(g, 0xaaaaaaaaaaaaaaaa)
    end
    return g
end

function jl_color_from_u64(val::UInt64)
    mask21 = (UInt64(1) << 21) - 1
    r_raw = val & mask21
    g_raw = (val >> 21) & mask21
    b_raw = (val >> 42) & mask21
    scale = 1.0 / Float64(mask21)
    return (Float64(r_raw) * scale, Float64(g_raw) * scale, Float64(b_raw) * scale)
end

function jl_color_at_f64(index::UInt64, seed::UInt64)
    state = seed
    iterations = index + seed  # wrapping
    for _ in 1:iterations
        state = jl_splitmix64(state)
    end
    return jl_color_from_u64(state)
end

function jl_hue_to_rgb(p, q, t_in)
    t = t_in
    t < 0.0 && (t += 1.0)
    t > 1.0 && (t -= 1.0)
    t < 1/6 && return p + (q - p) * 6.0 * t
    t < 1/2 && return q
    t < 2/3 && return p + (q - p) * (2/3 - t) * 6.0
    return p
end

function jl_hsl_to_rgb(h, s, l)
    s == 0.0 && return (l, l, l)
    q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
    p = 2.0 * l - q
    h_norm = h / 360.0
    return (
        jl_hue_to_rgb(p, q, h_norm + 1/3),
        jl_hue_to_rgb(p, q, h_norm),
        jl_hue_to_rgb(p, q, h_norm - 1/3),
    )
end

function jl_compute_hue(seed::UInt64, index::UInt64)
    golden_angle = 137.50776405003785
    base = Float64(jl_splitmix64(seed) & 0xFFFF) / 65535.0 * 360.0
    offset = Float64(index) * golden_angle
    return mod(base + offset, 360.0)
end

function jl_color_id_trit(r::UInt8, g::UInt8, b::UInt8)
    s = UInt16(r) + UInt16(g) + UInt16(b)
    m = s % 3
    m == 0 && return Int8(0)
    m == 1 && return Int8(1)
    return Int8(-1)
end

function jl_color_id_pack(r::UInt8, g::UInt8, b::UInt8)
    return UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
end

function jl_color_id_unpack(v::UInt32)
    return (UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF))
end

function jl_sound_from_color(r::UInt8, g::UInt8, b::UInt8)
    raw = UInt64(r) << 16 | UInt64(g) << 8 | UInt64(b)
    norm = Float64(raw) / Float64(0xFFFFFF)
    return 80.0 * 100.0^norm
end

function jl_sound_from_actor_id(aid::UInt32, seed::UInt64)
    mixed = jl_splitmix64(UInt64(aid) ⊻ seed)
    norm = Float64(mixed & 0xFFFFFF) / Float64(0xFFFFFF)
    return 80.0 * 100.0^norm
end

function jl_midi_note(hz::Float64)
    raw = 69.0 + 12.0 * log2(hz / 440.0)
    return UInt8(clamp(round(Int, raw), 0, 127))
end

function jl_register_color(aid::UInt32, seed::UInt64)
    mixed = jl_splitmix64(UInt64(aid) ⊻ seed)
    return (UInt8((mixed >> 16) & 0xFF), UInt8((mixed >> 8) & 0xFF), UInt8(mixed & 0xFF))
end

function jl_gf3_conserved_3(t1::Int8, t2::Int8, t3::Int8)
    return mod(Int16(t1) + Int16(t2) + Int16(t3) + 300, 3) == 0
end

# ============================================================================
# Cross-validation: Zig vs Julia
# ============================================================================

mutable struct FuzzStats
    total::Int
    pass::Int
    fail::Int
    max_discrepancy::Float64
    worst_input::String
end
FuzzStats() = FuzzStats(0, 0, 0, 0.0, "")

function check!(stats::FuzzStats, name, zig_val, jl_val; tol=0.0, input="")
    stats.total += 1
    if tol > 0.0
        disc = abs(Float64(zig_val) - Float64(jl_val))
        if disc <= tol
            stats.pass += 1
        else
            stats.fail += 1
            if disc > stats.max_discrepancy
                stats.max_discrepancy = disc
                stats.worst_input = "$name($input): zig=$zig_val jl=$jl_val disc=$disc"
            end
        end
    else
        if zig_val == jl_val
            stats.pass += 1
        else
            stats.fail += 1
            stats.worst_input = "$name($input): zig=$zig_val jl=$jl_val"
        end
    end
end

function run_cross_validation(n_samples::Int=10_000)
    stats = FuzzStats()
    rng = MersenneTwister(1069)

    @info "Cross-validating $n_samples random inputs..."

    for i in 1:n_samples
        x = rand(rng, UInt64)

        # splitmix64 bijection
        check!(stats, "splitmix64", zig_splitmix64(x), jl_splitmix64(x); input="$x")

        # mixGamma
        check!(stats, "mixGamma", zig_mix_gamma(x), jl_mix_gamma(x); input="$x")

        # colorFromU64
        zc = zig_color_from_u64(x)
        jc = jl_color_from_u64(x)
        check!(stats, "colorFromU64.r", zc.r, jc[1]; tol=1e-12, input="$x")
        check!(stats, "colorFromU64.g", zc.g, jc[2]; tol=1e-12, input="$x")
        check!(stats, "colorFromU64.b", zc.b, jc[3]; tol=1e-12, input="$x")

        # ColorId trit
        r8, g8, b8 = rand(rng, UInt8), rand(rng, UInt8), rand(rng, UInt8)
        check!(stats, "trit", zig_color_id_trit(r8, g8, b8), jl_color_id_trit(r8, g8, b8); input="$r8,$g8,$b8")

        # pack/unpack round-trip
        packed = zig_color_id_pack(r8, g8, b8)
        jl_packed = jl_color_id_pack(r8, g8, b8)
        check!(stats, "pack", packed, jl_packed; input="$r8,$g8,$b8")
        unpacked = zig_color_id_unpack(packed)
        check!(stats, "unpack.r", unpacked.r, r8; input="$packed")
        check!(stats, "unpack.g", unpacked.g, g8; input="$packed")
        check!(stats, "unpack.b", unpacked.b, b8; input="$packed")

        # sound from color
        zhz = zig_sound_from_color(r8, g8, b8)
        jhz = jl_sound_from_color(r8, g8, b8)
        check!(stats, "sound_from_color", zhz, jhz; tol=0.01, input="$r8,$g8,$b8")

        # MIDI note
        zmidi = zig_midi_note_from_color(r8, g8, b8)
        jmidi = jl_midi_note(jhz)
        check!(stats, "midi_note", zmidi, jmidi; input="$r8,$g8,$b8")

        # registerFromNumeric color derivation
        aid = rand(rng, UInt32)
        seed = rand(rng, UInt64)
        zreg = zig_register_color(aid, seed)
        jreg = jl_register_color(aid, seed)
        check!(stats, "register.r", zreg.r, jreg[1]; input="$aid,$seed")
        check!(stats, "register.g", zreg.g, jreg[2]; input="$aid,$seed")
        check!(stats, "register.b", zreg.b, jreg[3]; input="$aid,$seed")

        # sound from actor id
        zhz2 = zig_sound_from_actor_id(aid, seed)
        jhz2 = jl_sound_from_actor_id(aid, seed)
        check!(stats, "sound_from_aid", zhz2, jhz2; tol=0.01, input="$aid,$seed")

        # GF(3) conservation check
        t1 = zig_color_id_trit(r8, g8, b8)
        t2 = zig_color_id_trit(rand(rng, UInt8), rand(rng, UInt8), rand(rng, UInt8))
        t3 = zig_color_id_trit(rand(rng, UInt8), rand(rng, UInt8), rand(rng, UInt8))
        zcons = zig_gf3_conserved_3(t1, t2, t3)
        jcons = jl_gf3_conserved_3(t1, t2, t3)
        check!(stats, "gf3_conserved", zcons, jcons; input="$t1,$t2,$t3")
    end

    # HSL conversion (smaller sample, more expensive)
    for i in 1:min(n_samples, 1000)
        h = rand(rng) * 360.0
        s = rand(rng)
        l = rand(rng)
        zc = zig_hsl_to_rgb(h, s, l)
        jc = jl_hsl_to_rgb(h, s, l)
        check!(stats, "hsl.r", zc.r, jc[1]; tol=1e-10, input=@sprintf("%.4f,%.4f,%.4f", h, s, l))
        check!(stats, "hsl.g", zc.g, jc[2]; tol=1e-10, input=@sprintf("%.4f,%.4f,%.4f", h, s, l))
        check!(stats, "hsl.b", zc.b, jc[3]; tol=1e-10, input=@sprintf("%.4f,%.4f,%.4f", h, s, l))
    end

    # Golden angle hue
    for i in 1:min(n_samples, 1000)
        seed = rand(rng, UInt64)
        idx = rand(rng, UInt64) & 0xFFFF  # keep iterations small
        zh = zig_compute_hue(seed, idx)
        jh = jl_compute_hue(seed, idx)
        check!(stats, "compute_hue", zh, jh; tol=1e-8, input="$seed,$idx")
    end

    # RNG sequence determinism
    zig_rng_init(UInt64(1069))
    vals_zig = [zig_rng_split() for _ in 1:100]
    zig_rng_init(UInt64(1069))
    vals_zig2 = [zig_rng_split() for _ in 1:100]
    for i in 1:100
        check!(stats, "rng_determinism", vals_zig[i], vals_zig2[i]; input="step_$i")
    end

    return stats
end

# ============================================================================
# Parallel tempering via Pigeons.jl (if available)
# ============================================================================

function discrepancy_at_point(x_raw::Vector{Float64})
    total_disc = 0.0

    u64_val = reinterpret(UInt64, [x_raw[1]])[1]
    r8 = UInt8(clamp(round(Int, abs(x_raw[2]) * 255) % 256, 0, 255))
    g8 = UInt8(clamp(round(Int, abs(x_raw[3]) * 255) % 256, 0, 255))
    b8 = UInt8(clamp(round(Int, abs(x_raw[4]) * 255) % 256, 0, 255))

    zs = zig_splitmix64(u64_val)
    js = jl_splitmix64(u64_val)
    total_disc += (zs != js) ? 1000.0 : 0.0

    zc = zig_color_from_u64(u64_val)
    jc = jl_color_from_u64(u64_val)
    total_disc += abs(zc.r - jc[1]) + abs(zc.g - jc[2]) + abs(zc.b - jc[3])

    zt = zig_color_id_trit(r8, g8, b8)
    jt = jl_color_id_trit(r8, g8, b8)
    total_disc += (zt != jt) ? 100.0 : 0.0

    zhz = zig_sound_from_color(r8, g8, b8)
    jhz = jl_sound_from_color(r8, g8, b8)
    total_disc += abs(zhz - jhz)

    aid = UInt32(clamp(round(Int, abs(x_raw[2]) * 1e6) % typemax(UInt32), 0, typemax(UInt32)))
    seed = reinterpret(UInt64, [abs(x_raw[1])])[1]
    zreg = zig_register_color(aid, seed)
    jreg = jl_register_color(aid, seed)
    total_disc += (zreg.r != jreg[1]) + (zreg.g != jreg[2]) + (zreg.b != jreg[3])

    return total_disc
end

function run_pigeons_tempering()
    if !HAS_PIGEONS
        @warn "Pigeons.jl not available, skipping parallel tempering"
        @info "Install with: using Pkg; Pkg.add(\"Pigeons\")"
        return nothing
    end

    @info "Running Pigeons.jl parallel tempering to explore discrepancy landscape..."

    # Use 4D MVN as the sampling distribution; evaluate discrepancy at each sample point.
    # Pigeons explores R^4 via tempering; we map samples to our input space.
    pt = pigeons(
        target = toy_mvn_target(4),
        n_rounds = 10,
        n_chains = 8,
        record = [Pigeons.traces; Pigeons.round_trip; Pigeons.log_sum_ratio],
    )

    round_trips = Pigeons.n_round_trips(pt)
    @info "Pigeons tempering complete" round_trips

    samples = Pigeons.get_sample(pt)
    n_samples = length(samples)
    @info "Evaluating discrepancy on $n_samples tempered samples..."

    max_disc = 0.0
    n_disc = 0
    worst_sample = Float64[]
    for s in samples
        d = discrepancy_at_point(s)
        if d > 0
            n_disc += 1
        end
        if d > max_disc
            max_disc = d
            worst_sample = copy(s)
        end
    end

    @info "Pigeons discrepancy scan" n_samples n_discrepant=n_disc max_discrepancy=max_disc
    if max_disc > 0
        @warn "Non-zero discrepancy found" worst_sample
    else
        @info "All tempered samples show zero Zig/Julia discrepancy"
    end

    return pt
end

# ============================================================================
# Differentiable coherence layer (Comrade.jl-style)
# ============================================================================

function run_differentiable_coherence(n_probes::Int=1000)
    @info "Running differentiable coherence probes ($n_probes)..."

    rng = MersenneTwister(42)
    max_grad = 0.0
    worst_probe = ""

    for i in 1:n_probes
        # Probe: small perturbation in input → measure output change ratio
        aid = rand(rng, UInt32)
        seed = rand(rng, UInt64)

        # Forward pass
        c1 = zig_register_color(aid, seed)
        hz1 = zig_sound_from_color(c1.r, c1.g, c1.b)

        # Perturbed pass (aid + 1)
        aid2 = aid + UInt32(1)
        c2 = zig_register_color(aid2, seed)
        hz2 = zig_sound_from_color(c2.r, c2.g, c2.b)

        # Finite difference "gradient"
        color_change = sqrt(Float64(c2.r - c1.r)^2 + Float64(c2.g - c1.g)^2 + Float64(c2.b - c1.b)^2)
        freq_change = abs(hz2 - hz1)

        if color_change > 0
            grad = freq_change / color_change
            if grad > max_grad
                max_grad = grad
                worst_probe = "aid=$aid seed=$seed color_Δ=$(@sprintf("%.2f", color_change)) freq_Δ=$(@sprintf("%.2f", freq_change))"
            end
        end

        # Coherence check: trit should be deterministic
        t1 = zig_color_id_trit(c1.r, c1.g, c1.b)
        jt1 = jl_color_id_trit(c1.r, c1.g, c1.b)
        if t1 != jt1
            @error "TRIT MISMATCH" aid seed c1 t1 jt1
        end
    end

    @info "Coherence probes complete" max_gradient=@sprintf("%.6f", max_grad) worst=worst_probe
    return max_grad
end

# ============================================================================
# Main
# ============================================================================

function main()
    println("=" ^ 72)
    println("  zig-syrup numeric fuzzer — Julia parallel tempering")
    println("  Library: $LIBFUZZ")
    println("=" ^ 72)

    # Verify library loads
    @info "Golden constant" zig=zig_golden() julia=GOLDEN match=(zig_golden() == GOLDEN)

    # Phase 1: Exhaustive cross-validation
    stats = run_cross_validation(10_000)
    println()
    println("=" ^ 72)
    @printf("  CROSS-VALIDATION: %d total, %d pass, %d fail\n", stats.total, stats.pass, stats.fail)
    if stats.fail > 0
        @printf("  MAX DISCREPANCY: %.15e\n", stats.max_discrepancy)
        println("  WORST: $(stats.worst_input)")
    end
    println("=" ^ 72)

    # Phase 2: Differentiable coherence
    max_grad = run_differentiable_coherence(1000)

    # Phase 3: Parallel tempering (optional, needs Pigeons.jl)
    run_pigeons_tempering()

    # Summary
    println()
    println("=" ^ 72)
    println("  FINAL SUMMARY")
    println("  Cross-validation: $(stats.pass)/$(stats.total) pass ($(stats.fail) fail)")
    println("  Max coherence gradient: $(@sprintf("%.6f", max_grad))")
    if stats.fail == 0
        println("  STATUS: ALL CLEAR — Zig and Julia implementations agree")
    else
        println("  STATUS: DISCREPANCIES FOUND — investigate worst input above")
    end
    println("=" ^ 72)

    return stats.fail == 0 ? 0 : 1
end

exit(main())
