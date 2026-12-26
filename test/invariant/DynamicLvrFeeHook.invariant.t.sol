// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {DynamicLvrFeeHook} from "../../src/DynamicLvrFeeHook.sol";
import {VolatilityMath} from "../../src/libraries/VolatilityMath.sol";
import {HookTestUtils} from "../utils/HookTestUtils.sol";

/// @notice Stateful actor that swaps, rolls blocks, and records hook-induced failures.
contract DynamicLvrFeeHookHandler is Test {
    DynamicLvrFeeHook public immutable hook;
    IPoolManager public immutable manager;
    PoolKey public key;
    PoolId public immutable poolId;

    uint256 public swapsAttempted;
    uint256 public swapsSucceeded;
    uint256 public hookInducedReverts;
    uint256 public rolls;

    uint160 internal constant MIN_PRICE_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_PRICE_LIMIT = TickMath.MAX_SQRT_PRICE - 1;

    constructor(
        DynamicLvrFeeHook _hook,
        IPoolManager _manager,
        PoolKey memory _key,
        PoolId _poolId,
        Currency currency0,
        Currency currency1,
        address swapRouter
    ) {
        hook = _hook;
        manager = _manager;
        key = _key;
        poolId = _poolId;

        MockERC20(Currency.unwrap(currency0)).approve(swapRouter, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(swapRouter, type(uint256).max);
        swapRouter_ = swapRouter;
    }

    address internal immutable swapRouter_;

    /// @notice Swap token0 for token1 with a bounded exact-input amount.
    function swapZeroForOne(uint96 amount) external {
        _swap(true, amount);
    }

    /// @notice Swap token1 for token0 with a bounded exact-input amount.
    function swapOneForZero(uint96 amount) external {
        _swap(false, amount);
    }

    /// @notice Advance one block so the handler can exercise the same-block reset path.
    function rollBlock() external {
        rolls++;
        vm.roll(block.number + 1);
    }

    function previewFeeInBounds() external view returns (bool) {
        uint24 fee0 = hook.previewFee(poolId, true, false);
        uint24 fee1 = hook.previewFee(poolId, false, true);
        return fee0 >= VolatilityMath.MIN_FEE && fee0 <= VolatilityMath.MAX_FEE && fee1 >= VolatilityMath.MIN_FEE
            && fee1 <= VolatilityMath.MAX_FEE;
    }

    function _swap(bool zeroForOne, uint96 amount) internal {
        amount = uint96(bound(amount, 1e15, 5 ether));
        swapsAttempted++;

        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(uint256(amount)),
            sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
        });

        try this.externalSwap(params) {
            swapsSucceeded++;
            uint24 fee = hook.previewFee(poolId, zeroForOne, false);
            if (fee < VolatilityMath.MIN_FEE || fee > VolatilityMath.MAX_FEE) {
                hookInducedReverts++;
            }
        } catch (bytes memory reason) {
            if (_isHookInduced(reason)) {
                hookInducedReverts++;
            }
        }
    }

    /// @dev External wrapper so the handler can `try/catch` a swap issued by this contract.
    function externalSwap(IPoolManager.SwapParams memory params) external {
        require(msg.sender == address(this), "handler only");
        PoolSwapLike(swapRouter_)
            .swap(key, params, PoolSwapLike.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
    }

    function _isHookInduced(bytes memory reason) internal pure returns (bool) {
        if (reason.length < 4) return false;
        bytes4 selector;
        assembly ("memory-safe") {
            selector := mload(add(reason, 32))
        }
        return selector == DynamicLvrFeeHook.NotPoolManager.selector
            || selector == DynamicLvrFeeHook.StaticFeePoolRejected.selector
            || selector == DynamicLvrFeeHook.HookNotImplemented.selector
            || selector == DynamicLvrFeeHook.ZeroPoolManager.selector;
    }
}

interface PoolSwapLike {
    struct TestSettings {
        bool takeClaims;
        bool settleUsingBurn;
    }

    function swap(
        PoolKey memory key,
        IPoolManager.SwapParams memory params,
        TestSettings memory testSettings,
        bytes memory hookData
    ) external payable returns (int256);
}

/// @title DynamicLvrFeeHook invariant tests
contract DynamicLvrFeeHookInvariantTest is StdInvariant, Test, Deployers {
    DynamicLvrFeeHook internal hook;
    DynamicLvrFeeHookHandler internal handler;
    PoolKey internal dynamicKey;
    PoolId internal dynamicPoolId;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        (hook,) = HookTestUtils.deployHook(address(this), manager);
        (dynamicKey, dynamicPoolId) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);

        modifyLiquidityRouter.modifyLiquidity(
            dynamicKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(60),
                tickUpper: TickMath.maxUsableTick(60),
                liquidityDelta: 5000 ether,
                salt: 0
            }),
            ZERO_BYTES
        );

        handler = new DynamicLvrFeeHookHandler(
            hook, manager, dynamicKey, dynamicPoolId, currency0, currency1, address(swapRouter)
        );

        MockERC20(Currency.unwrap(currency0)).transfer(address(handler), 1_000_000 ether);
        MockERC20(Currency.unwrap(currency1)).transfer(address(handler), 1_000_000 ether);

        targetContract(address(handler));

        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = DynamicLvrFeeHookHandler.swapZeroForOne.selector;
        selectors[1] = DynamicLvrFeeHookHandler.swapOneForZero.selector;
        selectors[2] = DynamicLvrFeeHookHandler.rollBlock.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @notice Every previewed fee remains inside `[MIN_FEE, MAX_FEE]`.
    function invariant_feeAlwaysWithinBounds() public view {
        assertTrue(handler.previewFeeInBounds(), "fee escaped [MIN_FEE, MAX_FEE]");
        uint24 live = hook.previewFee(dynamicPoolId, true, false);
        assertGe(live, VolatilityMath.MIN_FEE);
        assertLe(live, VolatilityMath.MAX_FEE);
    }

    /// @notice The hook never bricks a well-formed swap. Name retained from the verification plan.
    function invariant_swapNeverDoSedByHook() public view {
        assertEq(handler.hookInducedReverts(), 0, "hook induced a swap revert");
        if (handler.swapsAttempted() > 0) {
            assertGt(handler.swapsSucceeded(), 0, "handler never completed a swap");
        }
    }
}
