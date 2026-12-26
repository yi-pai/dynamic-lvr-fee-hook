// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {DynamicLvrFeeHook} from "../../src/DynamicLvrFeeHook.sol";
import {PoolStateLib} from "../../src/libraries/PoolStateLib.sol";
import {VolatilityMath} from "../../src/libraries/VolatilityMath.sol";
import {HookTestUtils, IntraTxSwapper} from "../utils/HookTestUtils.sol";

/// @title DynamicLvrFeeHook unit and stateless fuzz tests
contract DynamicLvrFeeHookTest is Test, Deployers {
    using StateLibrary for IPoolManager;
    using PoolStateLib for PoolStateLib.PoolState;

    DynamicLvrFeeHook internal hook;
    PoolKey internal dynamicKey;
    PoolId internal dynamicPoolId;
    IntraTxSwapper internal intraTxSwapper;

    uint160 internal constant MIN_PRICE_LIMIT_LOCAL = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_PRICE_LIMIT_LOCAL = TickMath.MAX_SQRT_PRICE - 1;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        (hook,) = HookTestUtils.deployHook(address(this), manager);

        (dynamicKey, dynamicPoolId) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);

        // Deep full-range liquidity keeps ordinary test swaps from exhausting the book.
        modifyLiquidityRouter.modifyLiquidity(
            dynamicKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(60),
                tickUpper: TickMath.maxUsableTick(60),
                liquidityDelta: 1000 ether,
                salt: 0
            }),
            ZERO_BYTES
        );

        intraTxSwapper = new IntraTxSwapper(swapRouter);
        MockERC20(Currency.unwrap(currency0)).approve(address(intraTxSwapper), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(intraTxSwapper), type(uint256).max);
        intraTxSwapper.approve(currency0, currency1);
        MockERC20(Currency.unwrap(currency0)).transfer(address(intraTxSwapper), 0);
    }

    function test_permissionFlagsMatchAddress() public view {
        uint160 bits = uint160(address(hook)) & Hooks.ALL_HOOK_MASK;
        assertEq(bits, HookTestUtils.HOOK_FLAGS, "hook address flags");

        Hooks.Permissions memory permissions = hook.getHookPermissions();
        assertTrue(permissions.beforeInitialize);
        assertTrue(permissions.beforeSwap);
        assertTrue(permissions.afterSwap);
        assertFalse(permissions.afterInitialize);
        assertFalse(permissions.beforeAddLiquidity);
        assertFalse(permissions.afterAddLiquidity);
        assertFalse(permissions.beforeRemoveLiquidity);
        assertFalse(permissions.afterRemoveLiquidity);
        assertFalse(permissions.beforeDonate);
        assertFalse(permissions.afterDonate);
        assertFalse(permissions.beforeSwapReturnDelta);
        assertFalse(permissions.afterSwapReturnDelta);
    }

    function test_constructorRejectsZeroPoolManager() public {
        vm.expectRevert(DynamicLvrFeeHook.ZeroPoolManager.selector);
        new DynamicLvrFeeHook(IPoolManager(address(0)));
    }

    function test_callbacksRejectNonPoolManager() public {
        vm.expectRevert(DynamicLvrFeeHook.NotPoolManager.selector);
        hook.beforeInitialize(address(this), dynamicKey, SQRT_PRICE_1_1);

        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: MIN_PRICE_LIMIT_LOCAL
        });

        vm.expectRevert(DynamicLvrFeeHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), dynamicKey, params, "");

        vm.expectRevert(DynamicLvrFeeHook.NotPoolManager.selector);
        hook.afterSwap(address(this), dynamicKey, params, toBalanceDeltaZero(), "");
    }

    function test_initializeRejectsStaticFeePool() public {
        PoolKey memory staticKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(staticKey, SQRT_PRICE_1_1);
    }

    function test_initializeSeedsTickAndLeavesFeeStateUnset() public view {
        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        assertEq(state.lastDirection, PoolStateLib.DIRECTION_UNSET);
        assertEq(state.ewmaVar, 0);
        assertEq(state.blockDirectionalVolume, 0);
        assertEq(state.lastBlockNumber, 0);
        assertEq(state.lastTick, 0); // SQRT_PRICE_1_1 corresponds to tick 0
    }

    function test_firstSwapChargesBaseFee() public {
        vm.expectEmit(true, false, false, true, address(hook));
        emit DynamicLvrFeeHook.FeeComputed(dynamicPoolId, VolatilityMath.BASE_FEE, 0, 0, false);

        swap(dynamicKey, true, -1 ether, ZERO_BYTES);

        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        assertEq(state.lastDirection, PoolStateLib.DIRECTION_ZERO_FOR_ONE);
        assertEq(uint256(state.lastBlockNumber), block.number);
        assertGt(state.blockDirectionalVolume, 0);
    }

    function test_sameBlockDirectionalSwapEscalatesFee() public {
        swap(dynamicKey, true, -1 ether, ZERO_BYTES);

        uint24 continued = hook.previewFee(dynamicPoolId, true, false);
        uint24 reversed = hook.previewFee(dynamicPoolId, false, false);

        assertGe(continued, reversed, "same-direction flow should not be cheaper than a reversal");
        assertGt(continued, VolatilityMath.BASE_FEE, "continued same-block flow should lift the fee above base");
        assertLe(continued, VolatilityMath.MAX_FEE);
        assertGe(reversed, VolatilityMath.MIN_FEE);
    }

    function test_nextBlockResetsDirectionalFlowPremium() public {
        swap(dynamicKey, true, -5 ether, ZERO_BYTES);
        uint24 sameBlockFee = hook.previewFee(dynamicPoolId, true, false);

        vm.roll(block.number + 1);
        uint24 nextBlockFee = hook.previewFee(dynamicPoolId, true, false);

        assertLe(nextBlockFee, sameBlockFee, "rolling the block must drop the same-block flow premium");

        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        uint24 expected =
            VolatilityMath.computeFee(false, state.ewmaVar, false, true, state.blockDirectionalVolume, false);
        assertEq(nextBlockFee, expected);
    }

    function test_intraTxRepeatAppliesTransientPremium() public {
        vm.recordLogs();
        intraTxSwapper.swapTwice(dynamicKey, true, -1 ether, MIN_PRICE_LIMIT_LOCAL);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint24 firstFee;
        uint24 secondFee;
        bool firstRepeat;
        bool secondRepeat;
        uint256 seen;
        bytes32 feeTopic = keccak256("FeeComputed(bytes32,uint24,uint64,uint120,bool)");

        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(hook) || logs[i].topics[0] != feeTopic) continue;
            (uint24 fee,,, bool intraTxRepeat) = abi.decode(logs[i].data, (uint24, uint64, uint120, bool));
            if (seen == 0) {
                firstFee = fee;
                firstRepeat = intraTxRepeat;
            } else if (seen == 1) {
                secondFee = fee;
                secondRepeat = intraTxRepeat;
            }
            seen++;
        }

        assertEq(seen, 2, "expected two FeeComputed events");
        assertFalse(firstRepeat, "first intra-tx swap must not see a repeat flag");
        assertTrue(secondRepeat, "second intra-tx swap must observe the transient flag");
        assertEq(firstFee, VolatilityMath.BASE_FEE);
        assertGt(secondFee, firstFee, "repeat premium and updated state must raise the second fee");

        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        assertEq(state.lastDirection, PoolStateLib.DIRECTION_ZERO_FOR_ONE);
        assertGe(state.blockDirectionalVolume, 2 ether);
    }

    function test_intraTxRepeatFeeIsHigherThanFirstLeg() public {
        // First leg in isolation.
        swap(dynamicKey, true, -1 ether, ZERO_BYTES);
        uint24 afterFirst = hook.previewFee(dynamicPoolId, true, false);
        uint24 afterFirstRepeat = hook.previewFee(dynamicPoolId, true, true);
        assertEq(afterFirstRepeat, _clampAdd(afterFirst, VolatilityMath.REPEAT_PREMIUM));
        assertGt(afterFirstRepeat, afterFirst);
    }

    function test_extremeTickMoveKeepsFeeInsideBounds() public {
        swap(dynamicKey, true, -200 ether, ZERO_BYTES);

        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        assertLe(state.ewmaVar, VolatilityMath.MAX_EWMA);

        uint24 fee = hook.previewFee(dynamicPoolId, true, true);
        assertGe(fee, VolatilityMath.MIN_FEE);
        assertLe(fee, VolatilityMath.MAX_FEE);
        assertLe(fee, LPFeeLibrary.MAX_LP_FEE);
    }

    function test_oppositeDirectionDoesNotApplyFlowPremium() public {
        swap(dynamicKey, true, -10 ether, ZERO_BYTES);
        uint24 reverseFee = hook.previewFee(dynamicPoolId, false, false);
        PoolStateLib.PoolState memory state = hook.getPoolState(dynamicPoolId);
        uint24 expected =
            VolatilityMath.computeFee(false, state.ewmaVar, true, false, state.blockDirectionalVolume, false);
        assertEq(reverseFee, expected);
    }

    function testFuzz_packRoundTrip(
        uint40 lastBlockNumber,
        int24 lastTick,
        uint64 ewmaVar,
        uint120 blockDirectionalVolume,
        uint8 lastDirection
    ) public pure {
        lastTick = int24(bound(int256(lastTick), int256(TickMath.MIN_TICK), int256(TickMath.MAX_TICK)));
        lastDirection = uint8(bound(lastDirection, 0, 2));

        PoolStateLib.PoolState memory original = PoolStateLib.PoolState({
            lastBlockNumber: lastBlockNumber,
            lastTick: lastTick,
            ewmaVar: ewmaVar,
            blockDirectionalVolume: blockDirectionalVolume,
            lastDirection: lastDirection
        });

        PoolStateLib.PoolState memory decoded = PoolStateLib.unpack(PoolStateLib.pack(original));
        assertEq(decoded.lastBlockNumber, original.lastBlockNumber);
        assertEq(decoded.lastTick, original.lastTick);
        assertEq(decoded.ewmaVar, original.ewmaVar);
        assertEq(decoded.blockDirectionalVolume, original.blockDirectionalVolume);
        assertEq(decoded.lastDirection, original.lastDirection);
    }

    function testFuzz_computeFeeAlwaysWithinBounds(
        uint64 ewmaVar,
        uint120 volume,
        bool firstSwap,
        bool sameBlock,
        bool sameDirection,
        bool intraTxRepeat
    ) public pure {
        uint24 fee = VolatilityMath.computeFee(firstSwap, ewmaVar, sameBlock, sameDirection, volume, intraTxRepeat);
        assertGe(fee, VolatilityMath.MIN_FEE);
        assertLe(fee, VolatilityMath.MAX_FEE);
    }

    function testFuzz_sqrtUpIsCeiling(uint64 x) public pure {
        uint256 root = VolatilityMath.sqrtUp(x);
        if (root > 0) {
            assertTrue((root - 1) * (root - 1) < x || x == 0);
        }
        assertGe(root * root, x);
    }

    function testFuzz_ewmaRoundsUpAndStaysBounded(uint64 previous, uint256 sample) public pure {
        sample = bound(sample, 0, VolatilityMath.MAX_SAMPLE);
        uint64 next = VolatilityMath.ewmaUpdate(previous, sample);
        assertLe(next, VolatilityMath.MAX_EWMA);

        uint256 blended =
            VolatilityMath.ALPHA * sample + (VolatilityMath.WAD - VolatilityMath.ALPHA) * uint256(previous);
        uint256 floorValue = blended / VolatilityMath.WAD;
        if (floorValue <= VolatilityMath.MAX_EWMA) {
            assertGe(uint256(next), floorValue);
        }
    }

    function testFuzz_feeMonotonicInVolatility(uint64 low, uint64 high) public pure {
        if (low > high) (low, high) = (high, low);
        uint24 feeLow = VolatilityMath.computeFee(false, low, false, false, 0, false);
        uint24 feeHigh = VolatilityMath.computeFee(false, high, false, false, 0, false);
        assertGe(feeHigh, feeLow);
    }

    function testFuzz_swapFeeAlwaysWithinBounds(uint96 amount, bool zeroForOne) public {
        amount = uint96(bound(amount, 1e12, 20 ether));
        int256 specified = -int256(uint256(amount));
        swap(dynamicKey, zeroForOne, specified, ZERO_BYTES);

        uint24 fee = hook.previewFee(dynamicPoolId, zeroForOne, false);
        assertGe(fee, VolatilityMath.MIN_FEE);
        assertLe(fee, VolatilityMath.MAX_FEE);
    }

    function toBalanceDeltaZero() internal pure returns (BalanceDelta) {
        return BalanceDelta.wrap(0);
    }

    function _clampAdd(uint24 fee, uint24 premium) internal pure returns (uint24) {
        uint256 raw = uint256(fee) + uint256(premium);
        return VolatilityMath.clampFee(raw);
    }
}
