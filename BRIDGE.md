# zig-syrup bridge: 112-variety ↔ Gay.jl ↔ GeoACSets

## Status

Our `src/syrup.zig` is a clean-room 550-line encoder/decoder with 22 passing tests.
zubyul/zig-syrup is a 52-module system with CapTP, BCI, terminal rendering, 1000+ tests.

## Decision

1. **Upstream**: Offer our clean core as a reference/alternative decoder to zubyul/zig-syrup
2. **Bridge**: Connect the 112-variety Toki Pona Heyting algebra (tokipona_heyting.edn)
   to Gay.jl's SPI color generation and GeoACSets.jl's spatial capabilities
3. **Wire format**: Use Syrup records to serialize the 112-variety as capability-secure
   messages between Gay.jl color vats and GeoACSets spatial vats

## The 112-variety as Syrup records

Each Toki Pona content word becomes a Syrup record:

```
<5'word  4"nimi  +0  7'ergodic  5'check  192.9D  0.0D>
         name   pol  gf3       bidir    azimuth elevation
```

The derangement σ is a Syrup dict mapping word → word:

```
{4"nimi4"kili  4"toki4"moku  ...}
```

The Heyting algebra operations (meet, join, implies) are Syrup-serializable
functions between sets of words, transmitted over CapTP between vats.

## Gay.jl integration

Each of the 112 words gets a deterministic color via Gay.jl's SPI:
- Seed from the word's position in the canonical ordering
- GF(3) polarity maps to HSL lightness band (minus=dark, ergodic=mid, plus=bright)
- Azimuth maps to hue (0°=red, 120°=green, 240°=blue)

## GeoACSets.jl integration

The 112 words placed at (azimuth, elevation) become a GeoACSet:
- Vertices = words (with color, polarity, bidirectional mode attributes)
- Edges = derangement mappings (word → word, no fixed points)
- Spatial embedding = ACSS azimuth/elevation → lat/lon projection

## Bidirectional typing (Mihejevs-Hedges)

The Syrup wire format is itself bidirectionally typed:
- Encoding = checking (expression → wire bytes, checkable)
- Decoding = synthesis (wire bytes → value, synthesisable)
- The CapTP handshake = cut ⟨encode(msg) | decode(pattern)⟩ : session

## Next steps

- [ ] PR to zubyul/zig-syrup with our clean decoder as `src/core/syrup_lite.zig`
- [ ] Julia FFI bridge: Gay.jl calls zig-syrup for serialization
- [ ] Babashka script: generate Syrup-encoded 112-variety from tokipona_heyting.edn
- [ ] GeoACSets schema for the word-variety with derangement edges
