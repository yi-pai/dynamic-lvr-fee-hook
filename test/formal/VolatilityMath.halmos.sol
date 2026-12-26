// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {VolatilityMath} from "../../src/libraries/VolatilityMath.sol";
import {PoolStateLib} from "../../src/libraries/PoolStateLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @title Halmos symbolic checks for VolatilityMath and PoolStateLib
/// @dev Functions prefixed with `check_` are the Halmos entry points.
contract VolatilityMathHalmos {
    /// @notice The composed fee is always inside the configured LP fee band.
    function check_feeAlwaysWithinBounds(
        bool firstSwap,
        uint64 ewmaVar,
        bool sameBlock,
        bool sameDirection,
        uint120 directionalVolume,
        bool intraTxRepeat
    ) public pure {
        uint24 fee = VolatilityMath.computeFee(
            firstSwap, ewmaVar, sameBlock, sameDirection, directionalVolume, intraTxRepeat
        );
        assert(fee >= VolatilityMath.MIN_FEE);
        assert(fee <= VolatilityMath.MAX_FEE);
    }

    /// @notice EWMA updates never exceed the documented variance cap.
    function check_ewmaBounded(uint64 previous, uint256 sample) public pure {
        if (sample > VolatilityMath.MAX_SAMPLE) return;
        uint64 next = VolatilityMath.ewmaUpdate(previous, sample);
        assert(next <= VolatilityMath.MAX_EWMA);
        assert(previous <= type(uint64).max);
    }

    /// @notice EWMA rounding is upward relative to truncating division, unless the cap binds.
    function check_ewmaRoundsUp(uint64 previous, uint256 sample) public pure {
        if (sample > VolatilityMath.MAX_SAMPLE) return;
        uint256 blended =
            VolatilityMath.ALPHA * sample + (VolatilityMath.WAD - VolatilityMath.ALPHA) * uint256(previous);
        uint256 floorValue = blended / VolatilityMath.WAD;
        uint64 next = VolatilityMath.ewmaUpdate(previous, sample);
        if (floorValue <= VolatilityMath.MAX_EWMA) {
            assert(uint256(next) >= floorValue);
            if (blended % VolatilityMath.WAD != 0) {
                assert(uint256(next) >= floorValue + 1 || uint256(next) == VolatilityMath.MAX_EWMA);
            }
        } else {
            assert(next == VolatilityMath.MAX_EWMA);
        }
    }

    /// @notice Holding flow and repeat inputs fixed, a higher EWMA cannot produce a lower fee.
    function check_feeMonotonicInVolatility(uint64 low, uint64 high) public pure {
        if (low > high) return;
        uint24 feeLow = VolatilityMath.computeFee(false, low, false, false, 0, false);
        uint24 feeHigh = VolatilityMath.computeFee(false, high, false, false, 0, false);
        assert(feeHigh >= feeLow);
    }

    /// @notice Packing then unpacking recovers every in-range field.
    function check_packRoundTrip(
        uint40 lastBlockNumber,
        int24 lastTick,
        uint64 ewmaVar,
        uint120 blockDirectionalVolume,
        uint8 lastDirection
    ) public pure {
        if (lastTick < TickMath.MIN_TICK || lastTick > TickMath.MAX_TICK) return;
        if (lastDirection > 2) return;

        PoolStateLib.PoolState memory original = PoolStateLib.PoolState({
            lastBlockNumber: lastBlockNumber,
            lastTick: lastTick,
            ewmaVar: ewmaVar,
            blockDirectionalVolume: blockDirectionalVolume,
            lastDirection: lastDirection
        });

        PoolStateLib.PoolState memory decoded = PoolStateLib.unpack(PoolStateLib.pack(original));
        assert(decoded.lastBlockNumber == original.lastBlockNumber);
        assert(decoded.lastTick == original.lastTick);
        assert(decoded.ewmaVar == original.ewmaVar);
        assert(decoded.blockDirectionalVolume == original.blockDirectionalVolume);
        assert(decoded.lastDirection == original.lastDirection);
    }
}
