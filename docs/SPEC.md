# Dynamic LVR Fee Hook — Mathematical Specification

This document specifies the fee rule, estimator, rounding policy, packed state layout, and swap-path state transitions implemented by `DynamicLvrFeeHook`.

## 1. Scope

The hook attaches to a Uniswap v4 dynamic-fee pool and returns a per-swap LP fee override. It does not custody tokens, modify swap deltas, or replace the constant-product curve. The fee is a backward-looking function of:

1. An exponentially weighted moving average (EWMA) of squared tick returns.
2. Same-block directional flow already observed by the hook.
3. A transaction-scoped repeat flag stored with EIP-1153 transient storage.

All fee units are Uniswap hundredths of a bip, where `1_000_000 = 100%`.

## 2. Parameters

| Symbol | Value | Meaning |
| --- | ---: | --- |
| `MIN_FEE` | 500 | Floor fee, 5 bps |
| `BASE_FEE` | 3,000 | First-swap and intercept fee, 30 bps |
| `MAX_FEE` | 100,000 | Cap fee, 10% |
| `ALPHA` | `0.20e18` | EWMA innovation weight |
| `WAD` | `1e18` | Fixed-point scale |
| `VOL_SLOPE` | 10 | Fee units per tick of RMS volatility |
| `VOLUME_STEP` | `1e18` | Absolute specified volume per flow step |
| `FLOW_FEE_PER_STEP` | 25 | Fee units per completed flow step |
| `MAX_FLOW_PREMIUM` | 15,000 | Cap on the same-block flow premium, 1.50% |
| `REPEAT_PREMIUM` | 1,500 | Intra-transaction repeat premium, 15 bps |
| `MAX_SAMPLE` | 3,148,711,567,936 | Cap on one squared tick return, `(2 * 887272)^2` |
| `MAX_EWMA` | 3,148,711,567,936 | Cap on stored EWMA variance |

### Parameter rationale

- `BASE_FEE = 30` bps matches the canonical Uniswap v3/v4 0.30% tier, so the first swap of a new pool is priced like a standard volatile pair.
- `MIN_FEE = 5` bps prevents a quiet pool from quoting a zero fee after clamping.
- `MAX_FEE = 10%` is high enough to widen the no-arbitrage band during violent tick moves and still far below Uniswap's `MAX_LP_FEE` of 100%.
- `ALPHA = 0.20` gives the estimator a short memory: a shock remains visible for several swaps, then decays.
- Tick returns are used instead of log-price returns because the tick is already an integer log-price in base `1.0001`. One tick is approximately one basis point of price.
- The flow premium applies only to continued same-direction flow inside one block. Opposite-direction flow is treated as inventory-reducing and does not receive this premium.
- `REPEAT_PREMIUM` prices the extra adverse-selection risk of multiple same-pool swaps inside one transaction, which is the usual shape of a sandwich or a split informed order.

## 3. Packed pool state

Each pool occupies one `uint256` storage slot. Fields are packed from the least-significant bit:

| Field | Bits | Width | Type |
| --- | --- | ---: | --- |
| `lastBlockNumber` | `[0, 40)` | 40 | `uint40` |
| `lastTick` | `[40, 64)` | 24 | `int24` stored as `uint24` |
| `ewmaVar` | `[64, 128)` | 64 | `uint64` |
| `blockDirectionalVolume` | `[128, 248)` | 120 | `uint120` |
| `lastDirection` | `[248, 256)` | 8 | `uint8` |

`lastDirection` encoding:

| Value | Meaning |
| ---: | --- |
| 0 | Unset; the pool has not been swapped since initialization |
| 1 | Previous swap was `zeroForOne` |
| 2 | Previous swap was `oneForZero` |

`blockDirectionalVolume` saturates at `type(uint120).max`.

## 4. Estimator

Let `tick_t` be the pool tick after swap `t`, and `tick_{t-1}` the stored `lastTick`.

```
delta_t  = |tick_t - tick_{t-1}|
sample_t = min(delta_t^2, MAX_SAMPLE)
```

On the first post-initialize swap the estimator is seeded with the realized sample:

```
ewma_1 = sample_1
```

Thereafter the update is

```
ewma_t = min(MAX_EWMA, ceil( (ALPHA * sample_t + (WAD - ALPHA) * ewma_{t-1}) / WAD ))
```

`ceilDiv(n, d) = 0` if `n = 0`, otherwise `floor((n - 1) / d) + 1`.

The square root used by the fee rule is the ceiling root:

```
sqrtUp(x) = min { z in N | z^2 >= x }
```

## 5. Fee rule

Let `firstSwap` be true when `lastDirection == 0`.

If `firstSwap`, the hook returns `BASE_FEE`.

Otherwise:

```
volFee    = VOL_SLOPE * sqrtUp(ewmaVar)
flowFee   = 0
if block.number == lastBlockNumber
   and incoming direction == lastDirection
   and blockDirectionalVolume > 0:
       steps   = ceilDiv(blockDirectionalVolume, VOLUME_STEP)
       flowFee = min(MAX_FLOW_PREMIUM, steps * FLOW_FEE_PER_STEP)

repeatFee = REPEAT_PREMIUM  if the pool was already swapped earlier in this transaction
          = 0               otherwise

fee = clamp(BASE_FEE + volFee + flowFee + repeatFee, MIN_FEE, MAX_FEE)
```

`beforeSwap` returns `fee | LPFeeLibrary.OVERRIDE_FEE_FLAG` (`0x400000`).

## 6. Rounding rules

Every inexact operation that can affect the LP fee rounds in the LP-protective direction:

| Operation | Rounding | Reason |
| --- | --- | --- |
| EWMA division by `WAD` | Up | Never understate variance |
| `sqrtUp` | Up | Never understate RMS volatility |
| Flow `ceilDiv` by `VOLUME_STEP` | Up | A partial step still counts as flow pressure |
| Final clamp | Into `[MIN_FEE, MAX_FEE]` | Keep the override inside the hook's published band |

The hook never rounds a computed fee down.

## 7. Storage domains

Two independent memories drive the fee:

| Mechanism | Opcode / location | Lifetime | Role |
| --- | --- | --- | --- |
| Repeat flag | EIP-1153 `TSTORE` / `TLOAD` | Current transaction only | Detects a second swap of the same pool inside one transaction |
| `lastBlockNumber` | Persistent storage in the packed slot | Until overwritten | Detects same-block activity across distinct transactions |

Transient storage is cleared when the transaction ends. A later transaction in the same block therefore sees `intraTxRepeat = false`, but still sees `lastBlockNumber == block.number` and can still pay the directional flow premium.

## 8. State transition table

| Phase | Persistent slot | Transient flag | Fee returned |
| --- | --- | --- | --- |
| `beforeInitialize` | Seed `lastTick` from `sqrtPriceX96`; other fields zero | Unchanged | n/a |
| First `beforeSwap` | Read only | `TLOAD == 0` | `BASE_FEE` |
| First `afterSwap` | Write tick, seed EWMA, set block, direction, volume | Already set in `beforeSwap` | n/a |
| Later `beforeSwap`, new block | Read only | Usually clear | `BASE_FEE + volFee` (+ repeat if applicable) |
| Later `beforeSwap`, same block, same direction | Read only | Maybe set | Adds `flowFee` |
| Later `beforeSwap`, same block, opposite direction | Read only | Maybe set | No `flowFee` |
| Later `afterSwap`, same block, same direction | Accumulate volume, update EWMA and tick | Unchanged | n/a |
| Later `afterSwap`, new block or reversed direction | Reset volume to this swap's absolute specified amount | Unchanged | n/a |
| Transaction end | Unchanged | Cleared by the protocol | n/a |

`beforeSwap` does not write persistent storage. The only `beforeSwap` side effects are a `TSTORE` of the repeat flag and a `FeeComputed` event.

## 9. Access control and pool admission

- Every implemented callback is guarded by `onlyPoolManager`.
- `beforeInitialize` reverts with `StaticFeePoolRejected` unless `key.fee == DYNAMIC_FEE_FLAG` (`0x800000`).
- The deployed address must encode `beforeInitialize | beforeSwap | afterSwap`.
- Unimplemented `IHooks` callbacks revert with `HookNotImplemented`. PoolManager never calls them because the corresponding address flags are unset.

## 10. Worked numerical example

Assume a pool has already swapped, `ewmaVar = 10_000` (RMS = 100 ticks), the current block equals `lastBlockNumber`, the incoming swap continues the previous direction, `blockDirectionalVolume = 2e18`, and the swap is not an intra-transaction repeat.

```
volFee  = 10 * sqrtUp(10000) = 10 * 100 = 1_000
flowFee = ceil(2e18 / 1e18) * 25 = 50
fee     = clamp(3000 + 1000 + 50, 500, 100000) = 4_050
```

If the same inputs occur on the second swap of one transaction, add `REPEAT_PREMIUM`:

```
fee = 4_050 + 1_500 = 5_550
```
