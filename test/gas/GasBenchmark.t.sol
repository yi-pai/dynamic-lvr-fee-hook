// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {DynamicLvrFeeHook} from "../../src/DynamicLvrFeeHook.sol";
import {HookTestUtils, IntraTxSwapper} from "../utils/HookTestUtils.sol";

/// @title Gas comparison between a vanilla v4 pool and DynamicLvrFeeHook
/// @dev Each benchmark isolates the measured action with `gasleft()`. Warm-up swaps, when required,
///      run before the timer starts so the recorded figure is the scenario under test.
contract GasBenchmarkTest is Test, Deployers {
    DynamicLvrFeeHook internal hook;
    PoolKey internal baselineKey;
    PoolKey internal hookedKey;
    IntraTxSwapper internal intraTxSwapper;

    uint160 internal constant MIN_PRICE_LIMIT_LOCAL = TickMath.MIN_SQRT_PRICE + 1;

    uint256 public baselineFirstSwapGas;
    uint256 public hookFirstSwapGas;
    uint256 public baselineSameBlockGas;
    uint256 public hookSameBlockGas;
    uint256 public baselineNewBlockGas;
    uint256 public hookNewBlockGas;
    uint256 public baselineIntraTxGas;
    uint256 public hookIntraTxGas;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        (hook,) = HookTestUtils.deployHook(address(this), manager);

        (baselineKey,) = initPool(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        (hookedKey,) =
            initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);

        IPoolManager.ModifyLiquidityParams memory liq = IPoolManager.ModifyLiquidityParams({
            tickLower: TickMath.minUsableTick(60),
            tickUpper: TickMath.maxUsableTick(60),
            liquidityDelta: 1000 ether,
            salt: 0
        });
        modifyLiquidityRouter.modifyLiquidity(baselineKey, liq, ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity(hookedKey, liq, ZERO_BYTES);

        intraTxSwapper = new IntraTxSwapper(swapRouter);
        MockERC20(Currency.unwrap(currency0)).approve(address(intraTxSwapper), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(intraTxSwapper), type(uint256).max);
        intraTxSwapper.approve(currency0, currency1);
    }

    function test_gas_baseline_firstSwap() public {
        baselineFirstSwapGas = _measureSwap(baselineKey);
        emit log_named_uint("baseline first swap", baselineFirstSwapGas);
    }

    function test_gas_hook_firstSwap() public {
        hookFirstSwapGas = _measureSwap(hookedKey);
        emit log_named_uint("hook first swap", hookFirstSwapGas);
    }

    function test_gas_baseline_sameBlockConsecutiveSwap() public {
        swap(baselineKey, true, -1 ether, ZERO_BYTES);
        baselineSameBlockGas = _measureSwap(baselineKey);
        emit log_named_uint("baseline same-block consecutive swap", baselineSameBlockGas);
    }

    function test_gas_hook_sameBlockConsecutiveSwap() public {
        swap(hookedKey, true, -1 ether, ZERO_BYTES);
        hookSameBlockGas = _measureSwap(hookedKey);
        emit log_named_uint("hook same-block consecutive swap", hookSameBlockGas);
    }

    function test_gas_baseline_newBlockFirstSwap() public {
        swap(baselineKey, true, -1 ether, ZERO_BYTES);
        vm.roll(block.number + 1);
        baselineNewBlockGas = _measureSwap(baselineKey);
        emit log_named_uint("baseline new-block first swap", baselineNewBlockGas);
    }

    function test_gas_hook_newBlockFirstSwap() public {
        swap(hookedKey, true, -1 ether, ZERO_BYTES);
        vm.roll(block.number + 1);
        hookNewBlockGas = _measureSwap(hookedKey);
        emit log_named_uint("hook new-block first swap", hookNewBlockGas);
    }

    function test_gas_baseline_intraTxRepeatedSwap() public {
        uint256 start = gasleft();
        intraTxSwapper.swapTwice(baselineKey, true, -1 ether, MIN_PRICE_LIMIT_LOCAL);
        baselineIntraTxGas = start - gasleft();
        emit log_named_uint("baseline intra-tx repeated swap", baselineIntraTxGas);
    }

    function test_gas_hook_intraTxRepeatedSwap() public {
        uint256 start = gasleft();
        intraTxSwapper.swapTwice(hookedKey, true, -1 ether, MIN_PRICE_LIMIT_LOCAL);
        hookIntraTxGas = start - gasleft();
        emit log_named_uint("hook intra-tx repeated swap", hookIntraTxGas);
    }

    function _measureSwap(PoolKey memory key) internal returns (uint256 used) {
        uint256 start = gasleft();
        swap(key, true, -1 ether, ZERO_BYTES);
        used = start - gasleft();
    }
}
