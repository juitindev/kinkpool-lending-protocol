// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {MarketFactory} from "../src/MarketFactory.sol";

/// @title DeployFactory — deploy the permissionless MarketFactory
/// @notice Deploys the registry/factory. Markets are then created permissionlessly via
///         `factory.createMarket(config)` (see `Deploy.s.sol` / `DeployChainlink.s.sol` for
///         building a `LendingPool.Config`).
/// @dev Env: FACTORY_OWNER (default: deployer) — owner of the advisory curation flag only.
contract DeployFactory is Script {
    function run() external returns (MarketFactory factory) {
        address factoryOwner = vm.envOr("FACTORY_OWNER", msg.sender);

        vm.startBroadcast();
        factory = new MarketFactory(factoryOwner);
        vm.stopBroadcast();

        console2.log("== MarketFactory deployed ==");
        console2.log("MarketFactory       :", address(factory));
        console2.log("owner (curation only):", factoryOwner);
    }
}
