# OCapN Stack Contract

Goal: complete the path from Zig Syrup transport through Goblins vats to
Hoot/WASM browser execution, while preserving one invariant:

Every capability reference has:

- deterministic color: Gay.jl / leprechauns color identity
- secure name: magenc content-addressed name
- vat placement: shepherd-managed service or browser vat

## Repos

| Layer | Active path | Role |
| --- | --- | --- |
| Zig wire | `/Users/bob/i/zig-syrup` | Syrup, CapTP descriptors, framed Zig transport, OCapN-compatible streaming transport |
| Service lifecycle | `/Users/bob/i/spritely/shepherd` | Process/service supervision for vat runtimes |
| Browser Scheme | `/Users/bob/i/spritely/hoot` | Scheme to WASM compiler/runtime |
| End-to-end demo | `/Users/bob/i/spritely/goblinshare` | P2P filesharing proof of stack |
| Secure names | `/Users/bob/i/spritely/magenc` | Magnet/content-addressed permanence |
| Visual identity | `/Users/bob/i/spritely/leprechauns` | Semantic colors and Goblins-facing visualization |
| Message topology | backup only | `clopen-hypergraphs` was found under warehouse backups, not as an active checkout |

## Wire Contract

`zig-syrup` intentionally exposes two TCP wire shapes:

1. Framed Zig transport:
   `[u32 big-endian payload_length][Syrup payload]`
   implemented by `src/message_frame.zig` and `src/tcp_transport.zig`.
   This is the high-performance Zig-to-Zig and bridge-internal wire.

2. OCapN peer transport:
   back-to-back self-delimiting Syrup values with no length prefix,
   implemented by `src/ocapn_transport.zig`.
   This remains necessary for Guile/Racket Goblins netlayer compatibility.

Do not collapse these two layers. Bridges must declare which wire shape they
speak at their boundary.

## Capability Reference Record

Every exported capability should be representable as:

```scheme
(cap-ref
  (wire <captp-desc-or-sturdyref>)
  (secure-name <magenc-uri-or-cid>)
  (color <deterministic-color-record>)
  (vat <shepherd-service-or-browser-vat-id>))
```

Minimal cross-language fields:

| Field | Producer | Consumer |
| --- | --- | --- |
| `wire` | zig-syrup CapTP descriptor / Goblins sturdyref | Goblins, Zig bridge, Hoot vat |
| `secure-name` | magenc | Goblinshare persistence, browser restore |
| `color` | Gay.jl/leprechauns deterministic palette | UI, trace logs, clopen topology |
| `vat` | shepherd or Hoot browser runtime | lifecycle manager, debugger, handoff |

## Current Verified Spine

- `zig build test-tcp-transport`: verifies 4-byte big-endian framed payload transport.
- `zig build test-ocapn-transport`: verifies unframed streaming Syrup transport.
- `zig build test-cap-ref`: verifies the cross-stack capability reference record.
- `zig test src/message_frame.zig -I src`: verifies raw frame encode/decode and accumulation.

## Next Bridges

1. Add a tiny Goblins echo vat that accepts a `cap-ref`, returns its color/name/vat tuple.
2. Supervise that vat with Shepherd.
3. Compile the echo vat or an equivalent Hoot fixture to WASM.
4. Extend Goblinshare to store the secure name and show the deterministic color for each shared object.
5. Rehydrate `clopen-hypergraphs` from backup or replace it with a small active message-graph fixture.

## Acceptance

The stack is minimally complete when one object can be:

1. serialized by Zig as Syrup,
2. sent over the declared transport,
3. received by a Goblins vat,
4. supervised by Shepherd,
5. named by magenc,
6. colored deterministically,
7. rendered or invoked from Hoot/WASM in a browser,
8. exercised by Goblinshare end to end.
