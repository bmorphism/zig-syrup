# Gay.jl Functorial Control: Persistent Homology of Capabilities via NeurIPS 2025

> Seed 1069 · 19-color deterministic palette · GF(3)-balanced quad: persistent-homology(+) active-inference(+) gay-mcp(−) sheaf-cohomology(−)

## Core Thesis

Gay.jl's deterministic coloring creates a **functorial bridge** between three domains:

```
Control Space ──F──→ Color Space ──G──→ Persistence Space
  (token selection)    (Gay.jl palette)   (Betti barcodes)
```

The functor F maps rollout trajectories to deterministic colors. The functor G maps color sequences to persistent homology barcodes. The composition G∘F makes **capability liveness** — the birth and death of model capabilities during inference — directly visible as topological features.

**Thinking tokens** are the generators of homological features (they create new Betti numbers). **Response tokens** are the boundary maps (they collapse features into output). The dynamic selection between them is the **filtration parameter** that drives the persistence diagram.

## Paper Constellation (seed=1069)

### Tier 1: Direct Mechanism Papers

| # | Color | Paper ID | Title | Role |
|---|-------|----------|-------|------|
| 1 | `#E67F86` | E1FrjgaG1J | Thinking Tokens are Information Peaks in LLM Reasoning | **Filtration oracle**: proves thinking tokens = local maxima of mutual information. These are exactly the birth events in our persistence diagram. |
| 2 | `#D06546` | 7ZVRlBFuEv | d1: Scaling Reasoning in dLLMs via RL | **Control mechanism**: GRPO applied to discrete diffusion LLMs. The RL signal is the control input that modulates the filtration. |
| 3 | `#1316BB` | rXFzVRZsbt | Fine-Tuning Discrete Diffusion with Policy Gradient | **Gradient bridge**: policy gradient on discrete tokens = continuous control over a discrete filtration. Gay.jl colors each gradient step. |
| 4 | `#BA2645` | ZTfqehfcEJ | MRO: Multi-Reward Optimization for dLLMs | **Multi-reward = multi-filtration**: each reward function induces a different persistence diagram. MRO finds the Pareto front across filtrations. |
| 5 | `#49EE54` | aDTcN3yZGE | Reinforcing the Diffusion Chain of Lateral Thought | **Lateral homology**: lateral thought = non-trivial 1-cycles (loops in reasoning). This paper shows RL can reinforce the persistence of these loops. |

### Tier 2: Topological Machinery Papers

| # | Color | Paper ID | Title | Role |
|---|-------|----------|-------|------|
| 6 | `#11C710` | sye27MizdM | Topology-aware Graph Diffusion with Persistent Homology | **Direct PH + diffusion**: explicit computation of persistent homology during diffusion. The filtration IS the diffusion timestep. |
| 7 | `#76B0F0` | tT3EQdFHtX | Flood Complex: Large-Scale PH on Millions of Points | **Scalability**: how to compute PH at token-sequence scale (~4K tokens × rollout batches). |
| 8 | `#E59798` | wU8IKGLpbi | Graph Persistence goes Spectral | **Spectral gap ↔ persistence**: connects Laplacian eigenvalues to persistence barcodes. Gay.jl's spectral-gap-analyzer maps to this directly. |
| 9 | `#5333D9` | 3G56xClPYg | Copresheaf Topological Neural Networks | **Copresheaf = covariant functor**: copresheaf TNNs generalize GNNs via categorical topology. The copresheaf on the rollout graph IS the Gay.jl coloring viewed categorically. |

### Tier 3: Categorical/Structural Papers

| # | Color | Paper ID | Title | Role |
|---|-------|----------|-------|------|
| 10 | `#7E90EB` | TOhpnECT10 | Universal Causal Inference in a Topos | **Topos-theoretic foundation**: causal inference as morphism in a topos. The functoriality of control is literally a functor in the causal topos. |
| 11 | `#1D9E7E` | zhOUfuOIzA | Categorical: High-Capacity Value Functions as Multi-Task Learners | **Categorical distributional RL**: value functions as categorical distributions. Each atom = a color in Gay.jl's GF(3) trit. |
| 12 | `#DD7CB0` | sORaSF9Uxo | Categorical Distributional Loss: Uncertainty-aware RL | **Uncertainty via categories**: the uncertainty in capability liveness maps to width of persistence bars. Categorical loss preserves this topological structure. |

### Tier 4: Rollout/Allocation Papers

| # | Color | Paper ID | Title | Role |
|---|-------|----------|-------|------|
| 13 | `#54E626` | x5lITYXmW2 | Act Only When It Pays: Selective Rollouts | **Selective filtration**: only extend the filtration (think more) when the persistence diagram predicts new features will be born. |
| 14 | `#E590B7` | NUDaln2vCe | BREAD: Branched Rollouts from Expert Anchors | **Branching filtration**: branches = different paths through the persistence landscape. Gay.jl colors each branch deterministically. |
| 15 | `#F068F0` | xSHqNf5Pdc | Every Rollout Counts: Optimal Resource Allocation | **Resource = filtration budget**: allocating rollouts = choosing how deep to push the filtration. PH tells you when to stop (no new features born). |
| 16 | `#D1E689` | qPQUrjiA0q | Rollout Roulette: Particle Monte Carlo for LLMs | **Particle PH**: each particle maintains its own persistence diagram. Resampling = selecting for topologically rich trajectories. |
| 17 | `#62DB72` | LOVuux2kvs | Don't Let It Fade: Token Timestep Allocation in dLLMs | **Timestep = filtration level**: explicit allocation of diffusion timesteps to tokens. More timesteps for a token = deeper filtration = more persistent features at that position. |
| 18 | `#D6F20D` | QuqsEIVWIG | Mixture-of-Recursions: Dynamic Recursive Depths | **Adaptive filtration depth**: different tokens get different recursion depths. The recursion depth IS the filtration parameter for that token's capability. |
| 19 | `#22BF25` | WBcBhT1NKO | Entropy Bounded Unmasking for dLLMs | **Entropy bound = death threshold**: unmask a token only when entropy drops below threshold. This is a persistence death criterion — the feature is stable enough to commit. |

## The Functorial Bridge: Gay.jl → PH → Capability Liveness

### Construction

```
Rollout r = (t₁, t₂, ..., tₙ)    -- token sequence
         ↓ F (Gay.jl coloring)
Color c = (color(t₁), ..., color(tₙ))  -- deterministic by seed
         ↓ G (Rips/Vietoris-Rips on color distance)
PH(r) = {(bᵢ, dᵢ)}               -- persistence barcode
```

**F is functorial**: composition of rollouts maps to composition of color sequences.
If rollout r₁ then r₂, then color(r₁;r₂) = color(r₁);color(r₂) by SplitMix64 determinism.

**G is functorial**: inclusions of subsequences induce maps between persistence modules.
The inclusion of thinking tokens into the full sequence gives a morphism PH(thinking) → PH(full).

### Capability Liveness as Persistent Features

A **capability** is a persistent homological feature: a Betti number that persists across a range of filtration values.

- **Birth**: a thinking token introduces a new H₀ component (new concept) or H₁ cycle (new reasoning loop)
- **Death**: a response token collapses the feature (the concept is committed to output, the loop is resolved)
- **Persistence** = death − birth = how stable/robust the capability is
- **Liveness** = the capability exists at the current filtration level (hasn't died yet)

### Thinking vs Response Token Dynamic

From E1FrjgaG1J: thinking tokens are **information peaks** — local maxima of pointwise mutual information between adjacent tokens. In PH terms:

- **Thinking token at position i**: PMI(tᵢ, tᵢ₊₁) is a local maximum → this is where new homological features are BORN (capability genesis)
- **Response token at position j**: PMI(tⱼ, tⱼ₊₁) is in a trough → this is where features DIE (capability realization into output)

The **dynamic selection** between thinking and response tokens is therefore the **control of the filtration**:
- More thinking tokens → push filtration deeper → more features born → richer capability landscape
- More response tokens → collapse features → convert capabilities to output
- The RL reward (from d1, MRO, policy gradient) optimizes this **birth-death tradeoff**

### Gay.jl Makes This Visible

Each rollout gets a deterministic color sequence from Gay.jl (seed 1069). The color distance between adjacent tokens in the sequence encodes the information structure:

- **Large color distance** between adjacent tokens → high PMI → thinking token → PH birth
- **Small color distance** → low PMI → response token → PH death
- **Color periodicity** → reasoning loops → H₁ features
- **Color convergence** → concept crystallization → H₀ merger

The GF(3) trit of each color encodes the token's role:
- **PLUS (+1)**: generative/thinking tokens (create new features)
- **ERGODIC (0)**: transition tokens (maintain features)
- **MINUS (−1)**: convergent/response tokens (collapse features)

Conservation: sum of trits across a balanced rollout ≡ 0 (mod 3). This is the **topological conservation law**: total births must balance total deaths in a complete inference.

## Concrete Implementation Path (zig-syrup)

### 1. Color-Annotated Rollout Buffer
```zig
const RolloutEntry = struct {
    token_id: u32,
    is_thinking: bool,
    gay_color: [3]f32,     // RGB from Gay.jl palette
    gay_trit: i2,          // GF(3): -1, 0, +1
    pmi_score: f32,        // mutual information with next token
    filtration_level: f32, // derived from cumulative color distance
};
```

### 2. Streaming PH via Color Distance
Use the color distance between consecutive Gay.jl assignments as the filtration parameter for a sliding-window Rips complex. This gives O(n·w²) PH computation where w is the window size, matching the Flood Complex paper's scalability approach.

### 3. Capability Liveness Monitor
Track active Betti numbers in real-time. When β₀ increases → new concept born (log as PLUS). When β₁ increases → new reasoning loop opened (log as ERGODIC). When any β decreases → feature died (log as MINUS). GF(3) conservation guarantees balanced inference.

### 4. RL Reward from PH
The reward signal for REINFORCE integrates three terms:
- **Persistence reward**: longer bars = more robust capabilities → higher reward
- **Efficiency penalty**: more thinking tokens than necessary → wasteful filtration
- **Conservation reward**: GF(3) trit sum closer to 0 → topologically balanced inference

This maps directly to the existing `llamafile_reward.zig` → `color_policy.zig` pipeline, replacing the current LLM-as-judge with a topologically-grounded signal.

## Connections to Existing zig-syrup Components

| Component | PH/Gay.jl Role |
|-----------|----------------|
| `color_policy.zig` | Generates rollouts, applies REINFORCE. Add PH reward term. |
| `llamafile_reward.zig` | LLM judge. Use PH as secondary/validation reward. |
| `self_play_color.zig` | Self-play generates diverse rollouts. PH measures diversity as total persistent Betti numbers. |
| `set_game.zig` | SET game = combinatorial structure. PH of SET card space = capability landscape of pattern recognition. |
| Gay.jl palette | Deterministic coloring = reproducible filtration. Same seed → same PH diagram → verifiable capabilities. |

## Key Insight

The user's formulation — "functoriality of control as maintainability of the liveness of persistent homology of capabilities" — is literally correct:

1. **Functoriality**: F: Control → Color and G: Color → PH are functors (preserve composition)
2. **Control**: the RL policy's action space is {think, respond} at each position
3. **Maintainability**: the policy can maintain (not kill) specific Betti numbers by choosing to think
4. **Liveness**: a capability is live iff its corresponding homological feature hasn't died yet
5. **Persistent homology of capabilities**: the barcode diagram of model capabilities during inference
6. **Dynamic selection of response vs thinking tokens**: = control of the filtration parameter

Gay.jl's deterministic coloring makes this entire structure **observable** and **reproducible**. Same seed, same rollout → same colors → same PH → same capability assessment. The GF(3) conservation law ensures the system is **self-balancing**: you cannot generate without eventually converging, and you cannot converge without having generated.
