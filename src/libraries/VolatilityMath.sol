// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title VolatilityMath
/// @notice Fixed-point EWMA variance estimator and LP-fee calculator for the Dynamic LVR Fee Hook.
/// @dev All fee values use Uniswap hundredths of a bip (`1e6` = 100%). Rounding is LP-protective:
///      divisions and square roots round up so the hook never understates volatility or the fee.
library VolatilityMath {
    /// @notice Fixed-point scale used by the EWMA weights (`1e18` = 1.0).
    uint256 internal constant WAD = 1e18;

    /// @notice Weight applied to the newest squared tick return. `0.20e18` means a 20% innovation weight.
    uint256 internal constant ALPHA = 0.2e18;

    /// @notice Floor LP fee: 5 bps.
    uint24 internal constant MIN_FEE = 500;

    /// @notice Fee charged on the first swap of a newly initialized pool: 30 bps.
    uint24 internal constant BASE_FEE = 3000;

    /// @notice Cap LP fee: 10%. Strictly below Uniswap's `MAX_LP_FEE` of 100%.
    uint24 internal constant MAX_FEE = 100_000;

    /// @notice Fee units added per tick of RMS realized volatility.
    uint256 internal constant VOL_SLOPE = 10;

    /// @notice Absolute specified volume that constitutes one flow step (1e18 raw units).
    uint256 internal constant VOLUME_STEP = 1e18;

    /// @notice Fee units added per completed same-block same-direction volume step.
    uint256 internal constant FLOW_FEE_PER_STEP = 25;

    /// @notice Maximum fee premium attributed to same-block directional flow: 1.50%.
    uint24 internal constant MAX_FLOW_PREMIUM = 15_000;

    /// @notice Extra fee charged when the same pool is swapped again inside one transaction: 15 bps.
    uint24 internal constant REPEAT_PREMIUM = 1500;

    /// @notice Upper bound on a single squared tick return. Equals `(2 * 887272)^2`.
    uint256 internal constant MAX_SAMPLE = 3_148_711_567_936;

    /// @notice Upper bound on the stored EWMA variance, matching `MAX_SAMPLE` so the estimator cannot overflow `uint64`.
    uint64 internal constant MAX_EWMA = 3_148_711_567_936;

    /// @notice Integer division rounded toward positive infinity.
    /// @param numerator Dividend.
    /// @param denominator Divisor. Must be non-zero.
    /// @return result `ceil(numerator / denominator)`.
    function ceilDiv(uint256 numerator, uint256 denominator) internal pure returns (uint256 result) {
        if (numerator == 0) return 0;
        unchecked {
            result = (numerator - 1) / denominator + 1;
        }
    }

    /// @notice Integer square root rounded toward positive infinity.
    /// @param x Radicand.
    /// @return z Smallest integer such that `z * z >= x`.
    function sqrtUp(uint256 x) internal pure returns (uint256 z) {
        z = sqrtFloor(x);
        // Compare without multiplying, so a 128-bit root cannot overflow.
        if (z == 0) return x == 0 ? 0 : 1;
        if (x / z > z || (x / z == z && x % z != 0)) {
            unchecked {
                z += 1;
            }
        }
    }

    /// @notice Floor integer square root.
    /// @dev Loop-free Newton iteration after a bit-length seed. The unrolled form keeps the
    ///      swap path gas-stable and makes symbolic execution of `computeFee` tractable.
    /// @param x Radicand.
    /// @return y `floor(sqrt(x))`.
    function sqrtFloor(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;

        uint256 xx = x;
        uint256 r = 1;
        if (xx >= 0x100000000000000000000000000000000) {
            xx >>= 128;
            r <<= 64;
        }
        if (xx >= 0x10000000000000000) {
            xx >>= 64;
            r <<= 32;
        }
        if (xx >= 0x100000000) {
            xx >>= 32;
            r <<= 16;
        }
        if (xx >= 0x10000) {
            xx >>= 16;
            r <<= 8;
        }
        if (xx >= 0x100) {
            xx >>= 8;
            r <<= 4;
        }
        if (xx >= 0x10) {
            xx >>= 4;
            r <<= 2;
        }
        if (xx >= 0x8) {
            r <<= 1;
        }

        unchecked {
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
            r = (r + x / r) >> 1;
        }

        // Newton can overshoot by one; correct back to the floor root.
        if (r > x / r) {
            unchecked {
                r -= 1;
            }
        }
        y = r;
    }

    /// @notice Absolute tick displacement, saturating at the Uniswap tick diameter.
    /// @param tick Current pool tick.
    /// @param lastTick Previously observed pool tick.
    /// @return delta `|tick - lastTick|`.
    function absTickDelta(int24 tick, int24 lastTick) internal pure returns (uint256 delta) {
        int256 diff = int256(tick) - int256(lastTick);
        delta = uint256(diff >= 0 ? diff : -diff);
    }

    /// @notice Squared tick return used as the EWMA sample, capped at `MAX_SAMPLE`.
    /// @param tick Current pool tick.
    /// @param lastTick Previously observed pool tick.
    /// @return sample `min((tick - lastTick)^2, MAX_SAMPLE)`.
    function sampleVariance(int24 tick, int24 lastTick) internal pure returns (uint256 sample) {
        uint256 delta = absTickDelta(tick, lastTick);
        sample = delta * delta;
        if (sample > MAX_SAMPLE) sample = MAX_SAMPLE;
    }

    /// @notice Update the EWMA variance with LP-protective rounding.
    /// @dev `ewma' = ceil( (ALPHA * sample + (WAD - ALPHA) * ewma) / WAD )`, then clamped to `MAX_EWMA`.
    ///      The first observation (`previous == 0` and no history) still uses the same recurrence, so a
    ///      zero prior simply seeds the estimator with `ceil(ALPHA * sample / WAD)` only if we special-cased
    ///      it. This library instead seeds the first realized sample in full: see `seedOrUpdate`.
    /// @param previous Prior EWMA variance.
    /// @param sample Newest squared tick return.
    /// @return next Updated EWMA variance.
    function ewmaUpdate(uint64 previous, uint256 sample) internal pure returns (uint64 next) {
        if (sample > MAX_SAMPLE) sample = MAX_SAMPLE;
        uint256 blended = ALPHA * sample + (WAD - ALPHA) * uint256(previous);
        uint256 rounded = ceilDiv(blended, WAD);
        if (rounded > MAX_EWMA) rounded = MAX_EWMA;
        next = uint64(rounded);
    }

    /// @notice Seed the estimator with the first realized sample, otherwise run a standard EWMA update.
    /// @param previous Prior EWMA variance.
    /// @param sample Newest squared tick return.
    /// @param seeded True once at least one post-initialize observation has been written.
    /// @return next Updated EWMA variance.
    function seedOrUpdate(uint64 previous, uint256 sample, bool seeded) internal pure returns (uint64 next) {
        if (!seeded) {
            if (sample > MAX_EWMA) sample = MAX_EWMA;
            return uint64(sample);
        }
        return ewmaUpdate(previous, sample);
    }

    /// @notice Clamp a raw fee into `[MIN_FEE, MAX_FEE]`.
    /// @param fee Unbounded fee candidate in hundredths of a bip.
    /// @return clamped Fee inside the protocol bounds.
    function clampFee(uint256 fee) internal pure returns (uint24 clamped) {
        if (fee < MIN_FEE) return MIN_FEE;
        if (fee > MAX_FEE) return MAX_FEE;
        return uint24(fee);
    }

    /// @notice Convert stored EWMA variance into the volatility fee component.
    /// @param ewmaVar Current EWMA of squared tick returns.
    /// @return volFee `VOL_SLOPE * sqrtUp(ewmaVar)`.
    function volatilityFee(uint64 ewmaVar) internal pure returns (uint256 volFee) {
        volFee = VOL_SLOPE * sqrtUp(ewmaVar);
    }

    /// @notice Same-block directional flow premium.
    /// @dev Applied only when the incoming swap continues the previous swap's direction inside the same block.
    ///      Opposite-direction flow is treated as inventory-reducing and is not penalized by this term.
    /// @param sameBlock True when `block.number == lastBlockNumber`.
    /// @param sameDirection True when the incoming swap matches `lastDirection`.
    /// @param directionalVolume Volume already accumulated in the active block.
    /// @return flowFee Premium in hundredths of a bip, capped at `MAX_FLOW_PREMIUM`.
    function flowPremium(bool sameBlock, bool sameDirection, uint120 directionalVolume)
        internal
        pure
        returns (uint256 flowFee)
    {
        if (!sameBlock || !sameDirection || directionalVolume == 0) return 0;
        uint256 steps = ceilDiv(uint256(directionalVolume), VOLUME_STEP);
        flowFee = steps * FLOW_FEE_PER_STEP;
        if (flowFee > MAX_FLOW_PREMIUM) flowFee = MAX_FLOW_PREMIUM;
    }

    /// @notice Compose and clamp the dynamic LP fee.
    /// @param firstSwap True when the pool has no prior swap observation.
    /// @param ewmaVar Current EWMA variance.
    /// @param sameBlock True when the previous observation landed in this block.
    /// @param sameDirection True when this swap continues the previous direction.
    /// @param directionalVolume Same-block directional volume observed so far.
    /// @param intraTxRepeat True when this pool was already swapped earlier in the same transaction.
    /// @return fee Clamped LP fee in hundredths of a bip.
    function computeFee(
        bool firstSwap,
        uint64 ewmaVar,
        bool sameBlock,
        bool sameDirection,
        uint120 directionalVolume,
        bool intraTxRepeat
    ) internal pure returns (uint24 fee) {
        if (firstSwap) return BASE_FEE;

        uint256 raw = uint256(BASE_FEE) + volatilityFee(ewmaVar);
        raw += flowPremium(sameBlock, sameDirection, directionalVolume);
        if (intraTxRepeat) raw += REPEAT_PREMIUM;
        return clampFee(raw);
    }
}
