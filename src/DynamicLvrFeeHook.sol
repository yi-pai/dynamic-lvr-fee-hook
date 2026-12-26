// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

import {PoolStateLib} from "./libraries/PoolStateLib.sol";
import {VolatilityMath} from "./libraries/VolatilityMath.sol";

/// @title DynamicLvrFeeHook
/// @notice Uniswap v4 hook that prices LP fees from realized volatility, same-block directional flow,
///         and intra-transaction repeat detection.
/// @dev Permission bits required on the deployed address:
///      `beforeInitialize | beforeSwap | afterSwap`.
///
///      Hot-path design:
///      - `beforeSwap` reads one packed storage slot, computes the fee, writes a transient repeat flag,
///        and emits `FeeComputed`. It does not write persistent storage.
///      - `afterSwap` updates the packed observation after the swap has realized a new tick.
///
///      Storage domains:
///      - EIP-1153 `TSTORE`/`TLOAD` flags are transaction-scoped and detect repeated swaps of the same
///        pool inside one transaction.
///      - `lastBlockNumber` lives in persistent storage and tracks same-block activity across distinct
///        transactions.
contract DynamicLvrFeeHook is IHooks {
    using PoolIdLibrary for PoolKey;
    using PoolStateLib for PoolStateLib.PoolState;
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;

    /// @notice Canonical Uniswap v4 PoolManager that is allowed to invoke this hook.
    IPoolManager public immutable poolManager;

    /// @notice Packed per-pool observation, one storage slot per pool.
    mapping(PoolId poolId => uint256 packed) internal packedPoolState;

    /// @notice Emitted on every `beforeSwap` with the fee that will be applied to that swap.
    /// @param poolId Pool that is about to be swapped.
    /// @param fee LP fee in hundredths of a bip, excluding the override flag.
    /// @param ewmaVar EWMA variance used to price the swap.
    /// @param directionalVolume Same-block directional volume observed before this swap.
    /// @param intraTxRepeat True when this pool was already swapped earlier in the transaction.
    event FeeComputed(PoolId indexed poolId, uint24 fee, uint64 ewmaVar, uint120 directionalVolume, bool intraTxRepeat);

    /// @notice Emitted after the packed observation is written.
    /// @param poolId Pool that was just swapped.
    /// @param tick Post-swap tick.
    /// @param ewmaVar Updated EWMA variance.
    /// @param directionalVolume Updated same-block directional volume.
    event PoolStateUpdated(PoolId indexed poolId, int24 tick, uint64 ewmaVar, uint120 directionalVolume);

    /// @notice Thrown when a caller other than `poolManager` invokes a hook callback.
    error NotPoolManager();

    /// @notice Thrown when a pool is initialized without the Uniswap dynamic-fee flag.
    error StaticFeePoolRejected();

    /// @notice Thrown when the constructor is given the zero address.
    error ZeroPoolManager();

    /// @notice Thrown when an unimplemented hook callback is invoked.
    error HookNotImplemented();

    /// @param _poolManager Uniswap v4 PoolManager for the target chain.
    constructor(IPoolManager _poolManager) {
        if (address(_poolManager) == address(0)) revert ZeroPoolManager();
        poolManager = _poolManager;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    /// @dev Restricts hook callbacks to the canonical PoolManager.
    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    /// @notice Permission bits that must be encoded in this hook's address.
    /// @return permissions Struct consumed by `Hooks.validateHookPermissions`.
    function getHookPermissions() public pure returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeSwap = true;
        permissions.afterSwap = true;
    }

    /// @notice Reject static-fee pools and seed the initial tick observation.
    /// @inheritdoc IHooks
    function beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (!key.fee.isDynamicFee()) revert StaticFeePoolRejected();

        PoolStateLib.PoolState memory state;
        state.lastTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        packedPoolState[key.toId()] = state.pack();

        return IHooks.beforeInitialize.selector;
    }

    /// @notice Compute and return the dynamic LP fee for the incoming swap.
    /// @dev Does not write persistent storage. The intra-transaction repeat flag is stored with `TSTORE`.
    /// @inheritdoc IHooks
    function beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        PoolStateLib.PoolState memory state = PoolStateLib.unpack(packedPoolState[poolId]);

        bool firstSwap = state.lastDirection == PoolStateLib.DIRECTION_UNSET;
        bool intraTxRepeat = _tloadRepeat(poolId);
        uint8 direction = PoolStateLib.encodeDirection(params.zeroForOne);
        bool sameBlock = uint256(state.lastBlockNumber) == block.number;
        bool sameDirection = state.lastDirection == direction;

        uint24 fee = VolatilityMath.computeFee(
            firstSwap, state.ewmaVar, sameBlock, sameDirection, state.blockDirectionalVolume, intraTxRepeat
        );

        _tstoreRepeat(poolId);
        emit FeeComputed(poolId, fee, state.ewmaVar, state.blockDirectionalVolume, intraTxRepeat);

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @notice Update the packed observation from the realized post-swap tick and flow.
    /// @inheritdoc IHooks
    function afterSwap(
        address,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, int128) {
        PoolId poolId = key.toId();
        PoolStateLib.PoolState memory state = PoolStateLib.unpack(packedPoolState[poolId]);

        (, int24 tick,,) = poolManager.getSlot0(poolId);
        uint256 sample = VolatilityMath.sampleVariance(tick, state.lastTick);
        bool seeded = state.lastDirection != PoolStateLib.DIRECTION_UNSET;
        uint64 nextEwma = VolatilityMath.seedOrUpdate(state.ewmaVar, sample, seeded);

        uint8 direction = PoolStateLib.encodeDirection(params.zeroForOne);
        uint256 absSpecified = _absSpecified(params.amountSpecified);
        uint40 currentBlock = uint40(block.number);

        uint120 nextVolume;
        if (state.lastBlockNumber == currentBlock && state.lastDirection == direction) {
            nextVolume = PoolStateLib.saturatingAddVolume(state.blockDirectionalVolume, absSpecified);
        } else {
            nextVolume = PoolStateLib.saturatingAddVolume(0, absSpecified);
        }

        state.lastBlockNumber = currentBlock;
        state.lastTick = tick;
        state.ewmaVar = nextEwma;
        state.blockDirectionalVolume = nextVolume;
        state.lastDirection = direction;
        packedPoolState[poolId] = state.pack();

        emit PoolStateUpdated(poolId, tick, nextEwma, nextVolume);
        return (IHooks.afterSwap.selector, 0);
    }

    /// @notice Read the unpacked observation for a pool.
    /// @param poolId Pool identifier.
    /// @return state Current packed-state decoding.
    function getPoolState(PoolId poolId) external view returns (PoolStateLib.PoolState memory state) {
        return PoolStateLib.unpack(packedPoolState[poolId]);
    }

    /// @notice Read the raw packed observation word.
    /// @param poolId Pool identifier.
    /// @return packed Single storage slot for `poolId`.
    function getPackedPoolState(PoolId poolId) external view returns (uint256 packed) {
        return packedPoolState[poolId];
    }

    /// @notice Preview the fee `beforeSwap` would return for the given inputs, ignoring transient state.
    /// @param poolId Pool identifier.
    /// @param zeroForOne Direction of the hypothetical swap.
    /// @param intraTxRepeat Whether to apply the intra-transaction repeat premium.
    /// @return fee Clamped LP fee in hundredths of a bip.
    function previewFee(PoolId poolId, bool zeroForOne, bool intraTxRepeat) external view returns (uint24 fee) {
        PoolStateLib.PoolState memory state = PoolStateLib.unpack(packedPoolState[poolId]);
        bool firstSwap = state.lastDirection == PoolStateLib.DIRECTION_UNSET;
        uint8 direction = PoolStateLib.encodeDirection(zeroForOne);
        bool sameBlock = uint256(state.lastBlockNumber) == block.number;
        bool sameDirection = state.lastDirection == direction;
        return VolatilityMath.computeFee(
            firstSwap, state.ewmaVar, sameBlock, sameDirection, state.blockDirectionalVolume, intraTxRepeat
        );
    }

    /// @inheritdoc IHooks
    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @dev Absolute value of `amountSpecified`, including the `int256.min` edge.
    function _absSpecified(int256 amountSpecified) internal pure returns (uint256 value) {
        if (amountSpecified == type(int256).min) return uint256(type(int256).max) + 1;
        value = uint256(amountSpecified >= 0 ? amountSpecified : -amountSpecified);
    }

    /// @dev Load the transaction-scoped repeat flag for `poolId`.
    function _tloadRepeat(PoolId poolId) internal view returns (bool seen) {
        bytes32 slot = PoolId.unwrap(poolId);
        assembly ("memory-safe") {
            seen := tload(slot)
        }
    }

    /// @dev Store the transaction-scoped repeat flag for `poolId`.
    function _tstoreRepeat(PoolId poolId) internal {
        bytes32 slot = PoolId.unwrap(poolId);
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
    }
}
