# EEG WebTransport to Emacs Trit-Tick Relay

Date: 2026-05-06

## Objective

Explain the full causal chain for a Windows laptop on ZeroTier relaying EEG
from Cognionics HD-72 / CGX or OpenBCI into Emacs interaction buffers and
transients, with WebTransport-over-QUIC as the network session and zig-syrup
trit-ticks as the shared time base.

This is an architecture note, not a medical or diagnostic pipeline.

## Local Anchors

- `src/trit_tick.zig`: canonical tick base, multi-stream alignment, epoch
  escalation, exact sample-rate checks.
- `emacs/trit-tick-clock.el`: Emacs display clock and SplitMix64 color parity.
- `src/bci_receiver.zig`: normalized `BCIReading`, band powers, GF(3) trits,
  Syrup serialization, ring buffer.
- `src/eeg_bands.zig`: five EEG bands as the freed factor of 5.
- `src/message_frame.zig` and `src/tcp_transport.zig`: existing framed Syrup
  transport for TCP/OCapN paths.
- `docs/operations/BCI_CONTAINER_README.md`: existing LSL/TCP processing
  container sketch.
- `asi/skills/zig-syrup-bci/SKILL.md`: BCI atlas for DSI/OpenBCI-style
  acquisition, LSL, EDF, ERC, and GF(3) conservation.

No native WebTransport or QUIC module was found in `zig-syrup` during this
pass. The gap is a WebTransport adapter that feeds the same Syrup/BCIReading
surface already used by the TCP path.

## End-To-End Stack

```
EEG hardware
  -> Windows acquisition process
  -> normalized BCI sample batches
  -> trit-tick timestamping
  -> Syrup event records
  -> WebTransport session
  -> QUIC packets
  -> ZeroTier virtual Ethernet/IP overlay
  -> remote WebTransport receiver
  -> Emacs process/network filter
  -> interaction buffer + transient command surface
```

## Acquisition Boundary

### Cognionics HD-72 / CGX

Treat the HD-72 path as vendor software or LSL first:

1. CGX/Cognionics software acquires dry wireless EEG on Windows.
2. The process exposes samples through a vendor SDK, vendor app, or LSL outlet.
3. The relay reads an LSL stream or SDK callback and normalizes it.

Published HD-72 studies report 64 EEG channels, wireless acquisition, 500 Hz
sampling, and 24-bit ADC. LSL lists Cognionics dry/wireless systems among
supported biosignal integrations, so LSL is the least invasive bridge.

`src/dsi24_parser.zig` already models a packet-level impedance flag. Preserve
that flag as acquisition state; do not collapse it into the EEG sample vector.

### OpenBCI

Treat OpenBCI as BrainFlow first:

1. Cyton/Ganglion/Daisy connects to Windows through the OpenBCI GUI or a
   BrainFlow program.
2. The GUI can stream unfiltered data over a network through BrainFlow.
3. A relay process receives the BrainFlow stream or connects directly to the
   board with BrainFlow.

For Cyton, epoch 1 trit-ticks are exact:

```
250 Hz  -> 564480 trit-ticks/sample
500 Hz  -> 282240 trit-ticks/sample
300 Hz  -> 470400 trit-ticks/sample
512 Hz  -> 275625 trit-ticks/sample
1024 Hz -> epoch 2 required
```

Use device sample index for exact sample time. Use Windows monotonic time only
to place acquisition batches and human input into the same event log.

## Impedance Boundary

Impedance is a contact-quality stream, not EEG.

Keep four layers distinct:

1. `:eeg/sample-batch`: voltage samples and derived bands.
2. `:electrode/impedance`: measured or vendor-reported contact impedance.
3. `:signal/quality`: online quality score derived from impedance, flatline,
   saturation, SNR, dropped samples, and motion artifacts.
4. `:device/config`: settings that may affect acquisition, including entering
   or leaving impedance-check mode.

Impedance checks can inject test signals or switch device modes. While active,
mark affected EEG windows as quality-gated and keep them out of cognitive
classification unless the device explicitly supports concurrent impedance
measurement without contaminating EEG.

Example impedance event:

```clojure
{:kind          :electrode/impedance
 :source        :openbci/cyton | :cognionics/hd72
 :seq           u64
 :tick          i128
 :mode          :measured | :estimated | :flag-only
 :unit          :kohm
 :channels      [{:idx 0 :name "Fp1" :kohm 5.2 :status :good}
                 {:idx 1 :name "Fp2" :kohm 12.4 :status :fair}]
 :quality-trit  -1|0|1
 :parents       [event-id ...]}
```

Use `:flag-only` when the device exposes only "impedance check active" rather
than per-channel values. Use `:estimated` only for local heuristics; never
present estimates as measured electrode impedance.

## Cortical Source Prior

Treat pyramidal neurons in parietal cortex as a montage-level source prior, not
as direct spike observation.

Scalp EEG primarily reflects summed postsynaptic fields from aligned cortical
pyramidal populations. Parietal channel labels (`P7`, `P3`, `Pz`, `P4`, `P8`)
therefore project to `parietal / pyramidal_population / montage_prior` unless
a later source-localization stage upgrades the confidence.

Do not assign this prior to reference or auxiliary channels (`A1`, `A2`,
`AUX*`).

## Anesthesia EEG Prior

Anesthesia is an analysis/state prior layered over the cortical source prior.
It is not a medical depth monitor.

For online BCI, gate parietal pyramidal projections when an anesthesia regime is
active:

- `propofol_like_gabaergic` and `volatile_gabaergic`: expect slow/alpha
  synchrony and disrupted frontoparietal dynamics.
- `ketamine_like_nmda`: keep separate from propofol-like priors; expect a more
  dissociative/gamma-skewed prior.
- `burst_suppression`: treat suppression alternation as an analysis gate, not
  a source-localization claim.

Awake/no-anesthesia leaves the parietal pyramidal montage prior available for
production BCI.

## Trit-Tick Clock Rule

Epoch 1 uses:

```
TICKS_PER_SECOND = 141120000
GF3_QUANTUM      = 47040000
BAND_QUANTUM     = 28224000
```

Each sample event carries:

```clojure
{:kind        :eeg/sample-batch
 :source      :openbci/cyton | :cognionics/hd72
 :seq         u64
 :tick-start  i128
 :tick-stride u128
 :rate-hz     u32
 :channels    u16
 :samples     [[f32]]
 :bands       {:delta f32 :theta f32 :alpha f32 :beta f32 :gamma f32}
 :quality     {:overall f32 :impedance-active? boolean :bad-channels [u16]}
 :trit        -1|0|1
 :gf3-sum     i32
 :color       "#RRGGBB"
 :parents     [event-id ...]}
```

If all source rates divide epoch 1, `tick-start + n * tick-stride` is exact. If
any source rate fails epoch 1, call `Alignment.discover` and escalate to epoch
2, epoch 3, or factored unbounded time. Do not round mixed clocks into wall
time and then claim causality.

## WebTransport Boundary

Use WebTransport as a session API:

- bidirectional stream: control plane, config, calibration, acknowledgments;
- unidirectional stream: reliable raw or compressed sample batches;
- datagrams: lossy latest-state updates, cursor overlays, transient hints,
  quality beacons.

The WebTransport HTTP/3 binding establishes sessions using HTTP/3 extended
CONNECT. Once accepted, endpoints exchange WebTransport streams and datagrams
inside the HTTP/3/QUIC connection. QUIC provides stream multiplexing,
encryption via TLS 1.3, flow control, low-latency connection establishment, and
path migration.

BCI packets should not depend on datagram reliability. Datagram loss only drops
latest-state hints. Raw sample batches and control decisions go on streams with
sequence numbers and replay windows.

## ZeroTier Boundary

ZeroTier is below QUIC from the application perspective:

```
WebTransport payload
  -> HTTP/3 frame or datagram binding
  -> QUIC packet
  -> UDP datagram
  -> IP packet addressed to ZeroTier peer
  -> ZeroTier virtual adapter
  -> ZeroTier VL2 emulated Ethernet
  -> ZeroTier VL1 encrypted peer transport
  -> physical network direct UDP, or TCP relay fallback
```

Direct UDP peer paths are the healthy case. Relay paths are functionally valid
but add latency and jitter; that matters for closed-loop interaction. The relay
must record ZeroTier path status beside EEG events:

```clojure
{:kind :net/path
 :tick i128
 :zt-peer "...10-digit..."
 :mode :direct-udp | :tcp-relay | :unknown
 :rtt-ms f32
 :jitter-ms f32}
```

Do not let ZeroTier's virtual LAN shape hide transport truth. The observable
state is the QUIC/WebTransport receiver sequence, not merely "peer online."

## Emacs Boundary

Emacs receives relay data through an asynchronous process or network process.
Process output may arrive while Emacs is waiting for input, sleeping, accepting
process output, or sending process data. Therefore filters must be small:

1. Accumulate bytes into complete Syrup or NDJSON messages.
2. Parse into event records.
3. Append to an in-memory queue.
4. Schedule display/update work on a timer or command hook.

Buffers are projections of the event log:

- `*bci-events*`: append-only event stream.
- `*bci-state*`: latest channel/band/trit summary.
- `*bci-collisions*`: contested human/agent/packet regions.
- transient prefix: control surface for source select, pause/resume, baseline,
  stream mode, and replay window.

Transient commands are ordinary Emacs commands with a temporary keymap. Treat
each infix/suffix invocation as a human command transaction with its own
event id, pre-state hash, and post-state hash.

## Collision Model

There are three live writers:

- human input: Windows keyboard/mouse/Raw Input and Emacs commands;
- agent operations: edits, control requests, buffer transforms;
- packet arrivals: EEG data, network beacons, remote control messages.

A collision is any pair of events whose critical regions overlap and whose
trit-tick intervals intersect:

```clojure
overlap(e1,e2) =
  intervals-intersect?([e1.tick0,e1.tick1], [e2.tick0,e2.tick1])
  and not disjoint?(e1.region, e2.region)
```

Critical regions:

- `buffer:<name>:append`: append-only telemetry.
- `buffer:<name>:point`: cursor and selection.
- `transient:<prefix>:state`: active transient infixes/suffixes.
- `device:<id>:config`: acquisition settings.
- `device:<id>:impedance`: impedance-check state and electrode-quality report.
- `agent:<id>:lease`: agent-owned operation window.

Resolution order:

1. Human point/selection and active transient suffixes win over packets and
   agents in the same region.
2. Packets always win append-only telemetry regions; no human or agent may
   rewrite raw packet history.
3. Agent operations require a lease. If a human event touches the same region
   within one command transaction, the lease is suspended and the agent emits
   a new intent against the updated state.
4. Remote control packets mutate device config only after a local transient
   acknowledgment or an explicit lease grant.
5. Impedance-check commands require an explicit local acknowledgment when they
   can perturb EEG acquisition.
6. Display updates are replaceable projections. Raw events are not.

Every resolved collision emits:

```clojure
{:kind        :collision/resolved
 :tick        i128
 :region      "transient:bci-control:state"
 :contenders  [event-id event-id]
 :winner      event-id
 :policy      :human-precedence | :append-only-packet | :lease-suspend
 :pre-hash    "..."
 :post-hash   "..."}
```

## Causal Chains

### Sensor Sample to Emacs Buffer

1. Electrode/ADC produces sample at device sample index `n`.
2. Acquisition library emits channel vector.
3. Relay reads concurrent quality state: impedance flag/value, saturation,
   flatline, dropped samples, motion hints.
4. Relay assigns `tick = tick_start + n * tick_stride`.
5. Relay computes bands/trit or marks raw-only.
6. Relay quality-gates classification if impedance check is active or quality
   is below threshold.
7. Relay serializes Syrup `:eeg/sample-batch`.
8. WebTransport stream writer queues bytes.
9. QUIC frames bytes, encrypts, congestion-controls, and emits UDP datagrams.
10. ZeroTier transports the IP packet direct or relayed.
11. Receiver QUIC stack decrypts and reassembles stream data.
12. Syrup decoder reconstructs event record.
13. Emacs filter queues event.
14. Timer/command hook appends to `*bci-events*` and updates projection buffers.

### Impedance Check to Quality Projection

1. Human/transient or acquisition policy requests impedance check.
2. Local relay emits `:device/config` intent and marks
   `device:<id>:impedance` as active.
3. Device/vendor SDK reports impedance values or an impedance-active flag.
4. Relay stamps the report with trit-ticks and emits `:electrode/impedance`.
5. Quality logic emits `:signal/quality` with bad-channel set and
   `quality-trit`.
6. EEG batches whose windows overlap active impedance mode carry
   `:impedance-active? true`.
7. Emacs updates `*bci-state*` and any transient quality indicators without
   rewriting raw EEG history.

### Human Input to Collision Arbiter

1. Windows Raw Input or Emacs command loop observes key/mouse event.
2. Event is stamped with monotonic time and converted to trit-ticks.
3. Emacs `pre-command-hook` records region and pre-hash.
4. Command/transient suffix runs.
5. `post-command-hook` records post-hash.
6. Arbiter compares the command interval against queued packet and agent events.
7. Any overlap emits `:collision/resolved`.

### Agent Operation to Collision Arbiter

1. Agent requests a region lease with intended pre-hash.
2. Arbiter grants if no active human transaction owns that region.
3. Agent applies operation.
4. Arbiter validates post-hash and event parents.
5. If packets arrived, append-only telemetry remains; display projection may be
   recomputed.
6. If human input touched the same region, the lease is suspended.

### Packet Loss or Reorder

1. Receiver observes sequence gap or reordered sequence.
2. Datagram gaps are marked but not retransmitted.
3. Stream gaps are handled by QUIC; the application sees ordered bytes.
4. If an event batch is missing beyond a replay window, receiver asks the
   reliable control stream for replay by `seq` range.
5. Emacs projection marks uncertainty until replay closes the gap.

## Minimal Adapter Set

Windows edge:

- BrainFlow/OpenBCI or Cognionics/LSL inlet.
- Impedance checker or impedance-state adapter.
- Trit-tick timestamp mapper.
- Syrup encoder.
- WebTransport client.
- ZeroTier path sampler.

Remote receiver:

- WebTransport server.
- Syrup decoder.
- append-only event log.
- Emacs bridge process or network process.
- transient UI and collision arbiter.

zig-syrup additions:

- `src/webtransport_adapter.zig`: adapter interface, even if implemented by
  MsQuic/quiche/ngtcp2 through C ABI.
- `src/bci_event.zig`: transport-neutral event schema for EEG, human, agent,
  impedance, quality, network, and collision records.
- `src/cortical_source.zig`: montage-level cortical source priors, including
  parietal pyramidal population labels.
- `src/anesthesia_eeg_prior.zig`: anesthesia-state EEG priors layered over
  cortical source priors.
- `src/cyton_bci_event.zig`: OpenBCI Cyton sample-batch projection plus
  measured impedance and signal-quality snapshot projection.
- `src/dsi24_bci_event.zig`: DSI-24 `impedance_flag` to flag-only impedance,
  signal-quality, and gated EEG sample-batch event projection.
- `emacs/bci-relay.el`: process filter, buffers, transient prefix, and
  collision projection.

Current verification hooks:

- `zig build test-bci-event`
- `zig build test-anesthesia-eeg-prior`
- `zig build test-cortical-source`
- `zig build test-cyton-bci-event`
- `zig build test-dsi24-bci-event`

## Left-Cut Gate

First principles:

- Primitive objects: samples, impedance reports, quality scores, human
  commands, agent intents, packets, buffers, leases, ticks, hashes.
- Interfaces: acquisition callback, WebTransport stream/datagram, ZeroTier
  virtual IP, Emacs process filter, transient commands.
- Invariants: raw events are append-only; display buffers are projections;
  impedance and signal quality are not EEG samples; sample time is exact when
  the rate divides the active epoch; GF(3) sums are observable; human command
  transactions own point/selection.

Delta:

- This note adds no runtime behavior. It specifies the relay boundary and names
  the future WebTransport, event schema, and Emacs bridge modules.

Inference chain:

```
World:
  local zig-syrup has trit_tick, BCIReading/Syrup, TCP framing, Emacs clock
Delta:
  define the missing WebTransport and collision architecture
World':
  implementers have a causal map from EEG device to Emacs transient state
```

Projection:

- Last observable affected by this note is documentation: this file.
- Future runtime observables are `*bci-events*`, `*bci-collisions*`, transient
  state, and ordered event log hashes.

Verification:

- Check this file exists and covers acquisition, time, WebTransport/QUIC,
  ZeroTier, Emacs, collision policy, causal chains, and local gaps.

## References

- ZeroTier protocol docs: VL1 peer transport and VL2 emulated Ethernet:
  <https://docs.zerotier.com/protocol/>
- ZeroTier relay docs: direct UDP preferred, TCP relay fallback:
  <https://docs.zerotier.com/relay/>
- RFC 9000: QUIC core transport:
  <https://www.rfc-editor.org/rfc/rfc9000>
- RFC 9297: HTTP Datagrams and Capsule Protocol:
  <https://www.ietf.org/rfc/rfc9297.html>
- W3C WebTransport Working Draft, 25 March 2026:
  <https://www.w3.org/TR/webtransport/>
- IETF `draft-ietf-webtrans-http3-15`, WebTransport over HTTP/3:
  <https://www.ietf.org/archive/id/draft-ietf-webtrans-http3-15.html>
- OpenBCI GUI docs: BrainFlow network streaming and external process paths:
  <https://docs.openbci.com/Software/OpenBCISoftware/GUIDocs/>
- BrainFlow docs: board-agnostic EEG/EMG/ECG acquisition API:
  <https://brainflow.readthedocs.io/en/stable/index.html>
- LSL supported devices: Cognionics dry/wireless support path:
  <https://labstreaminglayer.readthedocs.io/info/supported_devices.html>
- HD-72 published acquisition parameters:
  <https://www.frontiersin.org/journals/human-neuroscience/articles/10.3389/fnhum.2019.00435/full>
- GNU Emacs Lisp Reference: asynchronous processes and process filters:
  <https://www.gnu.org/software/emacs/manual/html_node/elisp/Processes.html>
  and <https://www.gnu.org/software/emacs/manual/html_node/elisp/Filter-Functions.html>
- GNU Transient manual: transient prefixes, infixes, suffixes, temporary keymap:
  <https://www.gnu.org/software/emacs/manual/html_mono/transient.html>
- Microsoft RAWINPUT docs: keyboard, mouse, HID raw input union:
  <https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-rawinput>
