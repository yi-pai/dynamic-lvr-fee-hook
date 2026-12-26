# Dynamic LVR Fee Hook — Threat Model

This note records the threats the hook is designed to price, the residual risks it does not remove, and the assumptions a reviewer should treat as in-scope. The contracts in this repository are research code. They have not been audited.

## 1. Assets and adversaries

Protected asset: LP fee income and, indirectly, LP inventory versus a rebalancing benchmark. The hook cannot stop informed flow from moving the pool price. It can only raise the fee charged on that flow after the hook has observed a signal.

Relevant adversaries:

- Informed arbitrageurs who trade against a stale pool price.
- Searchers who sandwich or split orders inside one transaction or one block.
- Liquidity providers who add and remove inventory around a known fee change (JIT liquidity).
- Any caller who tries to invoke hook callbacks directly.
- A pool creator who attempts to attach the hook to a static-fee pool.

The PoolManager is trusted to be the canonical Uniswap v4 singleton and to invoke callbacks only for pools that name this hook.

## 2. What the hook actually does

`beforeSwap` reads one packed slot, optionally reads a transient repeat flag, computes a clamped fee, writes the transient flag, and emits `FeeComputed`. `afterSwap` writes the realized tick, EWMA, block number, direction, and directional volume back into the same slot.

The fee is therefore a reaction to already-observed state. It is not a forecast of the current swap's price impact.

## 3. JIT liquidity

Just-in-time liquidity can still be added immediately before a swap and removed immediately after it. This hook does not implement a JIT tax, a liquidity lock, or a minimum residence time.

Consequences:

- A JIT provider can capture the elevated fee on a toxic swap without bearing inventory risk across the subsequent unwind.
- Passive LPs still receive the higher fee on the toxic swap, but their share of that fee is diluted by the JIT inventory.
- Because the hook never takes a swap delta, it cannot redirect JIT fees to a hook-owned reserve.

This is an explicit non-goal. Mitigating JIT requires a different hook surface (`beforeAddLiquidity` / `afterRemoveLiquidity`) and a separate economic design.

## 4. Multi-block manipulation and first-swap reaction lag

The EWMA is updated in `afterSwap` from the tick realized by the swap that just executed. The next swap is the first one that can pay a higher volatility fee.

Implications:

- The first informed swap after a quiet period pays approximately `BASE_FEE` plus any same-block flow or repeat premium already stored. The volatility surcharge arrives one observation later.
- A manipulator can push the tick in block `N` and, if the next victim swap lands in block `N+1` before the EWMA decays, that victim pays the elevated fee. The manipulator paid the pre-update fee on the pushing swap.
- Cross-block CEX-DEX arbitrage, the largest slice of LVR on liquid pairs, is only partially addressed. The hook can make the second and later swaps in a volatile episode more expensive. It cannot make the first jump pay the post-jump fee.

Same-block directional flow and the intra-transaction repeat premium exist specifically to close part of this lag inside a single block or transaction. They do not close the lag across blocks.

A backward-looking on-chain estimator also cannot observe off-chain volatility that has not yet printed on this pool.

## 5. Gas griefing and denial-of-service resistance

The swap path is intentionally bounded:

- One packed `SLOAD` in `beforeSwap` and one packed `SSTORE` in `afterSwap`.
- No unbounded loops on the swap path. `sqrtFloor` uses a fixed Newton schedule.
- No external calls other than the PoolManager `extsload` used to read slot0 in `afterSwap`.
- Fee computation is pure arithmetic plus a clamp. It cannot revert for ordinary pool ticks.
- `beforeSwap` does not write persistent storage, so a failed later settlement cannot leave a half-updated fee observation; the whole transaction reverts, including the transient flag.

Residual gas notes:

- The first swap of a pool pays a cold `SSTORE` to populate the packed slot. Later swaps pay a warm `SSTORE`.
- `afterSwap` reads slot0 through `extsload`. That cost is required to observe the realized tick.
- A caller cannot force the hook into an expensive storage expansion loop. Each pool uses one slot.

The hook can still be griefed at the pool level by ordinary Uniswap mechanics: thin liquidity, extreme price limits, or token callbacks. Those failures are not hook-induced. The invariant suite tracks `hookInducedReverts` and requires that count to stay at zero.

Direct calls to hook callbacks from any address other than the PoolManager revert with `NotPoolManager`.

## 6. Oracle and observation integrity

The estimator uses the pool's own tick. That tick is manipulable by trading. Caps exist so a single manipulated print cannot explode the stored state:

- `sample` is capped at `MAX_SAMPLE`.
- `ewmaVar` is capped at `MAX_EWMA`.
- The fee is capped at `MAX_FEE`.

These caps bound damage. They do not make the tick a manipulation-resistant oracle. A well-capitalized trader can still move a thin pool, lift the EWMA, and impose a higher fee on subsequent flow.

`amountSpecified` is a noisy volume proxy. It is denominated in the specified token, not in a common numeraire, and exact-output versus exact-input amounts are not comparable across tokens with different decimals. The flow premium is therefore a coarse same-block pressure signal, not a USD volume oracle.

## 7. Transient storage assumptions

EIP-1153 transient storage is transaction-scoped on Cancun and later EVM versions. The hook requires `evm_version = "cancun"` and solc `0.8.26`.

Assumptions:

- The target chain supports `TSTORE` / `TLOAD`.
- Transient storage is cleared at the end of the transaction, including reverted transactions.
- No other contract can write this hook's transient slots.

If a chain did not implement EIP-1153, the repeat premium would be unavailable and the hook would be undeployable as written.

## 8. Initialization and configuration

The hook is immutable after deployment. There is no owner, no fee admin, and no per-pool parameter setter. That removes governance and key-compromise risk, and it also means a mis-chosen constant cannot be patched without deploying a new hook and migrating pools.

`beforeInitialize` rejects static-fee pools. A dynamic-fee pool that names this hook but is initialized through a malicious PoolManager is out of scope; the constructor stores the PoolManager address supplied by the deployer.

CREATE2 deployment must mine an address whose low 14 bits equal `beforeInitialize | beforeSwap | afterSwap`. A wrongly mined address fails constructor validation.

## 9. Explicit non-goals

The hook does not:

- Eliminate LVR or match a frequent batch auction.
- Observe centralized-exchange prices or external volatility oracles.
- Charge asymmetric fees by direction beyond the same-block continuation premium.
- Penalize JIT liquidity.
- Handle hook-owned liquidity, custom curves, or donations.
- Support static-fee pools.
- Provide upgradeability, pausing, or fee governance.
- Claim to beat a well-tuned static fee in every volatility regime.

## 10. Trust assumptions

- Uniswap v4-core `PoolManager` behaves as specified for dynamic-fee overrides.
- `OVERRIDE_FEE_FLAG` is honored only for dynamic-fee pools.
- Token contracts used by a pool do not reenter the PoolManager in a way that breaks v4's unlock invariants. The hook itself takes no tokens and makes no token calls.
- Block numbers fit in `uint40`. This is true for Ethereum and Unichain for any practical horizon.
- Deployers pin the published v4-core tag `v4.0.0` and the recorded v4-periphery commit.

## 11. Residual risk summary

| Risk | Status |
| --- | --- |
| First-swap reaction lag | Accepted; documented |
| JIT fee dilution | Out of scope |
| Tick manipulation on thin pools | Bounded by caps, not prevented |
| Volume units differ by token decimals | Accepted coarse signal |
| Unaudited research code | Explicit disclaimer |
| Chain without Cancun transient storage | Unsupported |
