// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title PoolStateLib
/// @notice Packs and unpacks the Dynamic LVR Fee Hook pool observation into a single storage slot.
/// @dev Layout (least-significant bit first):
///
/// | Field                    | Bits      | Width | Type    |
/// |--------------------------|-----------|-------|---------|
/// | lastBlockNumber          | [0, 40)   | 40    | uint40  |
/// | lastTick                 | [40, 64)  | 24    | int24   |
/// | ewmaVar                  | [64, 128) | 64    | uint64  |
/// | blockDirectionalVolume   | [128, 248)| 120   | uint120 |
/// | lastDirection            | [248, 256)| 8     | uint8   |
///
/// `lastDirection` encoding: 0 = unset, 1 = zeroForOne, 2 = oneForZero.
library PoolStateLib {
    uint256 internal constant BLOCK_BITS = 40;
    uint256 internal constant TICK_BITS = 24;
    uint256 internal constant EWMA_BITS = 64;
    uint256 internal constant VOLUME_BITS = 120;
    uint256 internal constant DIRECTION_BITS = 8;

    uint256 internal constant BLOCK_SHIFT = 0;
    uint256 internal constant TICK_SHIFT = 40;
    uint256 internal constant EWMA_SHIFT = 64;
    uint256 internal constant VOLUME_SHIFT = 128;
    uint256 internal constant DIRECTION_SHIFT = 248;

    uint256 internal constant BLOCK_MASK = (1 << BLOCK_BITS) - 1;
    uint256 internal constant TICK_MASK = (1 << TICK_BITS) - 1;
    uint256 internal constant EWMA_MASK = (1 << EWMA_BITS) - 1;
    uint256 internal constant VOLUME_MASK = (1 << VOLUME_BITS) - 1;
    uint256 internal constant DIRECTION_MASK = (1 << DIRECTION_BITS) - 1;

    uint8 internal constant DIRECTION_UNSET = 0;
    uint8 internal constant DIRECTION_ZERO_FOR_ONE = 1;
    uint8 internal constant DIRECTION_ONE_FOR_ZERO = 2;

    /// @notice Unpacked observation stored by the hook after each successful swap.
    struct PoolState {
        uint40 lastBlockNumber;
        int24 lastTick;
        uint64 ewmaVar;
        uint120 blockDirectionalVolume;
        uint8 lastDirection;
    }

    /// @notice Thrown when a field exceeds the bit width reserved for it.
    error FieldOverflow();

    /// @notice Pack a pool observation into one `uint256` storage word.
    /// @param state Unpacked observation.
    /// @return packed Single-slot encoding of `state`.
    function pack(PoolState memory state) internal pure returns (uint256 packed) {
        if (state.blockDirectionalVolume > VOLUME_MASK) revert FieldOverflow();
        if (state.lastDirection > DIRECTION_MASK) revert FieldOverflow();

        packed = uint256(state.lastBlockNumber);
        packed |= uint256(uint24(state.lastTick)) << TICK_SHIFT;
        packed |= uint256(state.ewmaVar) << EWMA_SHIFT;
        packed |= uint256(state.blockDirectionalVolume) << VOLUME_SHIFT;
        packed |= uint256(state.lastDirection) << DIRECTION_SHIFT;
    }

    /// @notice Unpack a single storage word into a pool observation.
    /// @param packed Single-slot encoding previously produced by `pack`.
    /// @return state Unpacked observation.
    function unpack(uint256 packed) internal pure returns (PoolState memory state) {
        state.lastBlockNumber = uint40(packed & BLOCK_MASK);
        state.lastTick = int24(uint24((packed >> TICK_SHIFT) & TICK_MASK));
        state.ewmaVar = uint64((packed >> EWMA_SHIFT) & EWMA_MASK);
        state.blockDirectionalVolume = uint120((packed >> VOLUME_SHIFT) & VOLUME_MASK);
        state.lastDirection = uint8((packed >> DIRECTION_SHIFT) & DIRECTION_MASK);
    }

    /// @notice Encode a swap direction as the packed `lastDirection` value.
    /// @param zeroForOne True when the swap sells token0 for token1.
    /// @return direction 1 for zeroForOne, otherwise 2.
    function encodeDirection(bool zeroForOne) internal pure returns (uint8 direction) {
        return zeroForOne ? DIRECTION_ZERO_FOR_ONE : DIRECTION_ONE_FOR_ZERO;
    }

    /// @notice Saturating addition for the 120-bit directional volume field.
    /// @param current Volume already accumulated in the active block.
    /// @param addend Absolute specified amount of the latest swap.
    /// @return next Sum capped at `type(uint120).max`.
    function saturatingAddVolume(uint120 current, uint256 addend) internal pure returns (uint120 next) {
        unchecked {
            uint256 sum = uint256(current) + addend;
            if (sum > VOLUME_MASK || sum < current) return type(uint120).max;
            return uint120(sum);
        }
    }
}
