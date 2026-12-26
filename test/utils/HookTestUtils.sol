// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {DynamicLvrFeeHook} from "../../src/DynamicLvrFeeHook.sol";

/// @notice Shared deployment and swap helpers for hook tests.
library HookTestUtils {
    uint160 internal constant HOOK_FLAGS =
        uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);

    /// @notice Mine a CREATE2 salt and deploy `DynamicLvrFeeHook` from `deployer`.
    function deployHook(address deployer, IPoolManager manager)
        internal
        returns (DynamicLvrFeeHook hook, bytes32 salt)
    {
        bytes memory constructorArgs = abi.encode(address(manager));
        address expected;
        (expected, salt) = HookMiner.find(deployer, HOOK_FLAGS, type(DynamicLvrFeeHook).creationCode, constructorArgs);
        hook = new DynamicLvrFeeHook{salt: salt}(manager);
        require(address(hook) == expected, "HookTestUtils: hook address mismatch");
    }
}

/// @notice Executes two swaps against the same pool inside a single transaction.
contract IntraTxSwapper {
    PoolSwapTest public immutable router;

    constructor(PoolSwapTest _router) {
        router = _router;
    }

    /// @notice Approve the router to pull both pool tokens.
    function approve(Currency currency0, Currency currency1) external {
        MockERC20(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
    }

    /// @notice Pull tokens from the caller, then swap twice in the same transaction.
    function swapTwice(PoolKey memory key, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96)
        external
    {
        MockERC20 tokenIn = MockERC20(Currency.unwrap(zeroForOne ? key.currency0 : key.currency1));
        uint256 pull = uint256(amountSpecified < 0 ? -amountSpecified : amountSpecified) * 4;
        tokenIn.transferFrom(msg.sender, address(this), pull);

        IPoolManager.SwapParams memory params = IPoolManager.SwapParams({
            zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: sqrtPriceLimitX96
        });
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        router.swap(key, params, settings, "");
        router.swap(key, params, settings, "");
    }
}
