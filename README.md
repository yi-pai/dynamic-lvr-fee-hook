# Dynamic LVR Fee Hook

Uniswap v4 hook that overrides the LP fee on every swap using three on-chain signals: an EWMA of squared tick returns, same-block directional flow pressure, and EIP-1153 intra-transaction repeat detection.

The hook is a fee overlay. It does not change the constant-product curve, take swap deltas, or custody tokens. It is research software and has not been audited.

## Executive summary

Passive concentrated liquidity pays a volatility tax to arbitrageurs (loss-versus-rebalancing, LVR). This hook raises the LP fee after it observes realized volatility or toxic same-block flow, widening the no-arbitrage band for subsequent swaps.

On each swap:

1. `beforeInitialize` rejects any pool that is not marked with Uniswap's dynamic-fee flag.
2. `beforeSwap` reads one packed storage slot, prices the fee, sets a transaction-scoped repeat flag, and returns `fee | OVERRIDE_FEE_FLAG`.
3. `afterSwap` writes the realized tick, updated EWMA, block number, direction, and directional volume back into that same slot.

`beforeSwap` does not write persistent storage. The hot path emits `FeeComputed` instead of debug `SSTORE`s.

## Architecture

```mermaid
sequenceDiagram
    participant Swapper
    participant PoolManager
    participant Hook as DynamicLvrFeeHook
    participant Slot as Packed pool slot
    participant Transient as EIP-1153 transient storage

    Swapper->>PoolManager: swap(poolKey, params)
    PoolManager->>Hook: beforeSwap(...)
    Hook->>Slot: SLOAD packed observation
    Hook->>Transient: TLOAD repeat flag
    Hook->>Hook: computeFee(EWMA, flow, repeat)
    Hook->>Transient: TSTORE repeat = 1
    Hook-->>PoolManager: fee | OVERRIDE_FEE_FLAG
    PoolManager->>PoolManager: execute swap at overridden LP fee
    PoolManager->>Hook: afterSwap(...)
    Hook->>PoolManager: extsload slot0 tick
    Hook->>Slot: SSTORE updated packed observation
    PoolManager-->>Swapper: BalanceDelta
```

Permission bits encoded in the hook address: `beforeInitialize | beforeSwap | afterSwap`.

## Packed state layout

Each pool occupies one `uint256` slot. Fields are packed from the least-significant bit.

| Field | Bits | Width | Type | Role |
| --- | --- | ---: | --- | --- |
| `lastBlockNumber` | `[0, 40)` | 40 | `uint40` | Persistent same-block tracker across transactions |
| `lastTick` | `[40, 64)` | 24 | `int24` | Last observed pool tick |
| `ewmaVar` | `[64, 128)` | 64 | `uint64` | EWMA of squared tick returns |
| `blockDirectionalVolume` | `[128, 248)` | 120 | `uint120` | Same-block same-direction specified volume |
| `lastDirection` | `[248, 256)` | 8 | `uint8` | `0` unset, `1` zeroForOne, `2` oneForZero |

## Transient storage versus persistent block tracking

These two memories answer different questions.

| Mechanism | Lifetime | Question it answers |
| --- | --- | --- |
| EIP-1153 `TSTORE` / `TLOAD` | Current transaction only | Has this pool already been swapped earlier in this transaction? |
| `lastBlockNumber` in the packed slot | Until the next `afterSwap` | Did the previous observation land in the current block, possibly in an earlier transaction? |

A second swap in the same transaction pays the repeat premium because the transient flag is still set. A later transaction in the same block sees a cleared transient flag, but still sees `lastBlockNumber == block.number`, so continued directional flow can still raise the fee. Transient storage cannot replace `lastBlockNumber`: it disappears when the transaction ends.

## Fee rule

```
if first swap of the pool:
    fee = BASE_FEE                                          # 3_000 = 30 bps
else:
    fee = BASE_FEE
        + VOL_SLOPE * sqrtUp(ewmaVar)                       # 10 fee units per RMS tick
        + same-block same-direction flow premium            # capped at 15_000
        + REPEAT_PREMIUM if the transient flag is set       # 1_500 = 15 bps
    fee = clamp(fee, MIN_FEE, MAX_FEE)                      # [500, 100_000]
```

Rounding is LP-protective: EWMA division, square root, and flow-step division all round up. Full formulas, parameter rationale, and the state-transition table are in [`docs/SPEC.md`](docs/SPEC.md).

## Gas overhead

Measured with Foundry 1.11.0, solc 0.8.26, optimizer on (`optimizer_runs = 800`), `evm_version = "cancun"`. Each figure is an isolated `gasleft()` measurement of the swap itself, after any required warm-up swap. Baseline is a vanilla v4 pool with a static 30 bps fee and no hook. Both pools use tick spacing 60, `sqrtPrice = 1`, and `1_000e18` full-range liquidity. Swap size is `1 ether` exact-input, `zeroForOne`.

| Scenario | Baseline pool | DynamicLvrFeeHook | Overhead |
| --- | ---: | ---: | ---: |
| First swap | 150,025 | 191,062 | +41,037 |
| Same-block consecutive swap | 122,388 | 148,686 | +26,298 |
| New-block first swap | 122,388 | 148,357 | +25,969 |
| Intra-transaction repeated swap (two legs) | 260,378 | 320,265 | +59,887 |

The first hooked swap is the most expensive because it cold-writes the packed slot. Later swaps pay a warm `SSTORE` in `afterSwap`. Reproduce with:

```bash
forge test --match-path test/gas/GasBenchmark.t.sol -vv
forge test --gas-report --match-path test/gas/GasBenchmark.t.sol
forge snapshot
```

Committed snapshot: [`.gas-snapshot`](.gas-snapshot).

## Verification summary

Local results on this repository:

| Suite | Result |
| --- | --- |
| `forge fmt --check` | Passed |
| `forge build` | Passed, solc 0.8.26, Cancun |
| Unit and stateless fuzz (`test/unit/DynamicLvrFeeHook.t.sol`) | 18 passed, 0 failed; fuzz runs = 512 |
| Stateful invariants (`test/invariant/DynamicLvrFeeHook.invariant.t.sol`) | `invariant_feeAlwaysWithinBounds` and `invariant_swapNeverDoSedByHook` passed; `runs = 128`, `depth = 64`, 8,192 calls, 0 reverts |
| Handler call distribution | `swapZeroForOne`, `swapOneForZero`, and `rollBlock` each received thousands of calls |

Covered unit cases include permission flags, static-fee pool rejection, first-swap base fee, same-block directional escalation, next-block flow reset, intra-transaction transient repeat premium, extreme tick moves, and bit-packing round-trip fuzzing.

### Halmos

Halmos 0.3.3 was installed and run against `test/formal/VolatilityMath.halmos.sol` with a 60-second wall-clock cap and `--solver-timeout-assertion 15000`.

| Check | Result |
| --- | --- |
| `check_ewmaBounded` | **Passed** (8 paths, 0.18s) |
| `check_ewmaRoundsUp` | **Timed out** (solver timeout after 15.62s) |
| `check_feeAlwaysWithinBounds` | **Not completed** — the 60-second process cap expired after the timeout above |
| `check_feeMonotonicInVolatility` | **Not completed** — same wall-clock cap |
| `check_packRoundTrip` | **Not completed** — same wall-clock cap |

The fee-bound, monotonicity, EWMA rounding, and packing properties are covered by Foundry fuzz tests (`512` runs each). Those fuzz tests passed. They are not a substitute for a completed Halmos proof of the timed-out or unfinished symbolic checks.

Reproduce the bounded Halmos run with:

```bash
pip install halmos
forge build --ast
timeout 60s halmos --contract VolatilityMathHalmos --function check_ --solver-timeout-assertion 15000
```

## Threat model highlights

- The EWMA is updated after the swap, so the first informed jump still pays the pre-update fee. See [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md).
- JIT liquidity is not taxed. A JIT provider can dilute the elevated fee.
- Tick and specified-volume observations are manipulable on thin pools. Caps bound the stored state and the fee; they do not create a manipulation-resistant oracle.
- The swap path uses one packed slot, a fixed square-root schedule, and no unbounded loops.
- Non-goals: external volatility oracles, custom curves, fee governance, and any claim that the hook beats a well-tuned static fee in every regime.

## Quickstart

```bash
# Dependencies are git submodules.
git submodule update --init --recursive

forge build
forge test
forge fmt --check
```

Deploy to Sepolia or Unichain Sepolia:

```bash
cp .env.example .env
# Set PRIVATE_KEY, POOL_MANAGER, and the matching RPC URL.

# Sepolia PoolManager:          0xE03A1074c86CFeDd5C142C4F04F1a1536e203543
# Unichain Sepolia PoolManager: 0x00b036b58a818b1bc34d502d3fe730db729e62ac

forge script script/DeployHook.s.sol:DeployHook \
  --rpc-url "$SEPOLIA_RPC_URL" \
  --broadcast
```

`script/DeployHook.s.sol` mines a CREATE2 salt with `HookMiner` and deploys through the canonical CREATE2 Deployer Proxy `0x4e59b44847b379578588920cA78FbF26c0B4956C`.

## Repository layout

```
src/DynamicLvrFeeHook.sol          Hook callbacks and packed storage
src/libraries/PoolStateLib.sol     1-slot pack / unpack
src/libraries/VolatilityMath.sol   EWMA, rounding, fee composition
test/unit/                         Unit and stateless fuzz tests
test/invariant/                    Handler-based invariant tests
test/formal/                       Halmos symbolic checks
test/gas/                          Baseline versus hook gas comparison
script/DeployHook.s.sol            CREATE2 deployment script
docs/SPEC.md                       Mathematical specification
docs/THREAT_MODEL.md               Threat model and non-goals
```

Pinned dependencies:

- `Uniswap/v4-core` tag `v4.0.0` (`e50237c43811bd9b526eff40f26772152a42daba`)
- `Uniswap/v4-periphery` commit `363226d9e1e2180b67bf6857023dbaad751010c5`
- `foundry-rs/forge-std` tag `v1.18.0`

## Disclaimer

This repository is unaudited research code. It is not production-ready, not endorsed by Uniswap, and not a claim that dynamic fees improve LP outcomes in live markets. Do not deploy it with real funds without an independent audit, parameter review, and chain-specific testing. Use at your own risk.
