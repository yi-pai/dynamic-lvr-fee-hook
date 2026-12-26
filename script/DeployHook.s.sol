// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {DynamicLvrFeeHook} from "../src/DynamicLvrFeeHook.sol";

/// @title DeployHook
/// @notice Mines a permissioned CREATE2 address and deploys `DynamicLvrFeeHook`.
/// @dev Foundry broadcasts CREATE2 through the canonical Arachnid deployer proxy
///      `0x4e59b44847b379578588920cA78FbF26c0B4956C`. `HookMiner.find` must therefore
///      use that proxy as the deployer, not `msg.sender`.
///
///      Supported targets:
///      - Sepolia PoolManager:          0xE03A1074c86CFeDd5C142C4F04F1a1536e203543
///      - Unichain Sepolia PoolManager: 0x00b036b58a818b1bc34d502d3fe730db729e62ac
contract DeployHook is Script {
    /// @notice Canonical CREATE2 Deployer Proxy used by `forge script`.
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    uint160 internal constant HOOK_FLAGS =
        uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);

    function run() external returns (DynamicLvrFeeHook hook, address hookAddress, bytes32 salt) {
        address poolManager = vm.envAddress("POOL_MANAGER");
        address create2Deployer = vm.envOr("CREATE2_DEPLOYER", CREATE2_DEPLOYER);
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");

        bytes memory constructorArgs = abi.encode(poolManager);
        (hookAddress, salt) =
            HookMiner.find(create2Deployer, HOOK_FLAGS, type(DynamicLvrFeeHook).creationCode, constructorArgs);

        console2.log("PoolManager", poolManager);
        console2.log("CREATE2 deployer", create2Deployer);
        console2.log("Mined hook address", hookAddress);
        console2.logBytes32(salt);

        vm.startBroadcast(deployerKey);
        hook = new DynamicLvrFeeHook{salt: salt}(IPoolManager(poolManager));
        vm.stopBroadcast();

        require(address(hook) == hookAddress, "DeployHook: deployed address does not match mined address");
        console2.log("Deployed DynamicLvrFeeHook", address(hook));
    }
}
