// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";

/// @title DeployChainlink — production deployment using a Chainlink price oracle
/// @notice Wires a `LendingPool` to a `ChainlinkPriceOracle` over EXISTING ERC20 assets
///         (no mock tokens). All addresses and parameters come from the environment, so the
///         same script deploys against any chain with Chainlink feeds.
///
/// @dev Required env:
///        BORROW_ASSET, COLLATERAL_ASSET            — ERC20 addresses (18-decimal)
///        COLLATERAL_USD_FEED                        — Chainlink collateral/USD aggregator
///        RESERVE_RECIPIENT                          — treasury (address(0) ⇒ no treasury)
///      Optional env (sensible defaults):
///        BORROW_USD_FEED         (default address(0) ⇒ borrow asset USD-pegged)
///        COLLATERAL_HEARTBEAT    (default 3600)      borrow/collateral feed staleness (s)
///        BORROW_HEARTBEAT        (default 86400)
///        ORACLE_MIN_PRICE        (default 0)         final-price sanity band (1e18)
///        ORACLE_MAX_PRICE        (default max uint)
///        IRM_BASE_RATE/SLOPE1/SLOPE2/KINK, POOL_COLLATERAL_FACTOR/LIQUIDATION_BONUS/
///        RESERVE_FACTOR — as in Deploy.s.sol.
contract DeployChainlink is Script {
    function run()
        external
        returns (ChainlinkPriceOracle oracle, InterestRateModel irm, LendingPool pool)
    {
        address borrowAsset = vm.envAddress("BORROW_ASSET");
        address collateralAsset = vm.envAddress("COLLATERAL_ASSET");
        address collateralFeed = vm.envAddress("COLLATERAL_USD_FEED");
        address borrowFeed = vm.envOr("BORROW_USD_FEED", address(0));
        address reserveRecipient = vm.envOr("RESERVE_RECIPIENT", msg.sender);

        uint256 collHeartbeat = vm.envOr("COLLATERAL_HEARTBEAT", uint256(3600));
        uint256 borrowHeartbeat = vm.envOr("BORROW_HEARTBEAT", uint256(86_400));
        uint256 minPrice = vm.envOr("ORACLE_MIN_PRICE", uint256(0));
        uint256 maxPrice = vm.envOr("ORACLE_MAX_PRICE", type(uint256).max);

        uint256 baseRate = vm.envOr("IRM_BASE_RATE", uint256(0));
        uint256 slope1 = vm.envOr("IRM_SLOPE1", uint256(0.04e18));
        uint256 slope2 = vm.envOr("IRM_SLOPE2", uint256(0.75e18));
        uint256 kink = vm.envOr("IRM_KINK", uint256(0.8e18));
        uint256 cf = vm.envOr("POOL_COLLATERAL_FACTOR", uint256(0.75e18));
        uint256 bonus = vm.envOr("POOL_LIQUIDATION_BONUS", uint256(1.08e18));
        uint256 reserve = vm.envOr("POOL_RESERVE_FACTOR", uint256(0.1e18));
        uint256 closeFactor = vm.envOr("POOL_CLOSE_FACTOR", uint256(0.5e18));
        uint256 liquidationFee = vm.envOr("POOL_LIQUIDATION_FEE", uint256(0.02e18));

        vm.startBroadcast();

        oracle = new ChainlinkPriceOracle(
            AggregatorV3Interface(collateralFeed),
            AggregatorV3Interface(borrowFeed),
            collHeartbeat,
            borrowHeartbeat,
            minPrice,
            maxPrice
        );
        irm = new InterestRateModel(baseRate, slope1, slope2, kink);
        pool = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(borrowAsset),
                collateralAsset: IERC20(collateralAsset),
                rateModel: irm,
                oracle: IPriceOracle(address(oracle)),
                collateralFactor: cf,
                liquidationBonus: bonus,
                reserveFactor: reserve,
                reserveRecipient: reserveRecipient,
                closeFactor: closeFactor,
                liquidationFee: liquidationFee,
                pauseGuardian: vm.envOr("PAUSE_GUARDIAN", address(0))
            })
        );

        vm.stopBroadcast();

        console2.log("== KinkPool (Chainlink) deployed ==");
        console2.log("ChainlinkPriceOracle:", address(oracle));
        console2.log("InterestRateModel   :", address(irm));
        console2.log("LendingPool         :", address(pool));
        console2.log("reserveRecipient    :", reserveRecipient);
    }
}
