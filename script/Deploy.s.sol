// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Deploy — KinkPool MVP deployment for Sepolia (or any EVM testnet)
/// @notice Deploys the full stack: two MockERC20 test tokens (USDC / WETH stand-ins),
///         a MockPriceOracle, the standalone InterestRateModel, and the immutable
///         LendingPool wired together with the chosen risk parameters.
///
/// @dev Usage (Sepolia):
///        forge script script/Deploy.s.sol:Deploy \
///            --rpc-url $SEPOLIA_RPC_URL \
///            --private-key $PRIVATE_KEY \
///            --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY
///
///      Parameters can be overridden via environment variables (all 1e18-scaled):
///        IRM_BASE_RATE, IRM_SLOPE1, IRM_SLOPE2, IRM_KINK,
///        POOL_COLLATERAL_FACTOR, POOL_LIQUIDATION_BONUS, POOL_RESERVE_FACTOR,
///        ORACLE_INIT_PRICE.
///      If unset, the documented reference values below are used.
contract Deploy is Script {
    // ── Reference parameters (overridable via env) ──
    uint256 constant DEFAULT_BASE_RATE = 0; // 0% APR at 0 utilization
    uint256 constant DEFAULT_SLOPE1 = 0.04e18; // 4% APR below the kink
    uint256 constant DEFAULT_SLOPE2 = 0.75e18; // 75% APR above the kink (the wall)
    uint256 constant DEFAULT_KINK = 0.8e18; // 80% target utilization

    uint256 constant DEFAULT_COLLATERAL_FACTOR = 0.75e18; // 75% LTV
    uint256 constant DEFAULT_LIQUIDATION_BONUS = 1.08e18; // +8% to liquidators
    uint256 constant DEFAULT_RESERVE_FACTOR = 0.1e18; // 10% reserve cut
    uint256 constant DEFAULT_CLOSE_FACTOR = 0.5e18; // 50% max repay per liquidation
    uint256 constant DEFAULT_LIQUIDATION_FEE = 0.02e18; // 2% protocol cut of seized collateral

    uint256 constant DEFAULT_ORACLE_PRICE = 2_000e18; // WETH = 2000 USDC

    struct Deployment {
        MockERC20 usdc;
        MockERC20 weth;
        MockPriceOracle oracle;
        InterestRateModel rateModel;
        LendingPool pool;
    }

    function run() external returns (Deployment memory d) {
        uint256 baseRate = _envOr("IRM_BASE_RATE", DEFAULT_BASE_RATE);
        uint256 slope1 = _envOr("IRM_SLOPE1", DEFAULT_SLOPE1);
        uint256 slope2 = _envOr("IRM_SLOPE2", DEFAULT_SLOPE2);
        uint256 kink = _envOr("IRM_KINK", DEFAULT_KINK);
        uint256 cf = _envOr("POOL_COLLATERAL_FACTOR", DEFAULT_COLLATERAL_FACTOR);
        uint256 bonus = _envOr("POOL_LIQUIDATION_BONUS", DEFAULT_LIQUIDATION_BONUS);
        uint256 reserve = _envOr("POOL_RESERVE_FACTOR", DEFAULT_RESERVE_FACTOR);
        uint256 price = _envOr("ORACLE_INIT_PRICE", DEFAULT_ORACLE_PRICE);
        // Reserve beneficiary (treasury). Defaults to the deployer; set address(0) for a
        // fully-immutable no-treasury market where reserves remain stranded.
        address reserveRecipient = vm.envOr("RESERVE_RECIPIENT", msg.sender);

        vm.startBroadcast();

        d.usdc = new MockERC20("Mock USDC", "USDC", 18);
        d.weth = new MockERC20("Mock WETH", "WETH", 18);
        d.oracle = new MockPriceOracle(price);
        d.rateModel = new InterestRateModel(baseRate, slope1, slope2, kink);
        d.pool = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(d.usdc)),
                collateralAsset: IERC20(address(d.weth)),
                rateModel: d.rateModel,
                oracle: d.oracle,
                collateralFactor: cf,
                liquidationBonus: bonus,
                reserveFactor: reserve,
                reserveRecipient: reserveRecipient,
                closeFactor: _envOr("POOL_CLOSE_FACTOR", DEFAULT_CLOSE_FACTOR),
                liquidationFee: _envOr("POOL_LIQUIDATION_FEE", DEFAULT_LIQUIDATION_FEE),
                pauseGuardian: vm.envOr("PAUSE_GUARDIAN", address(0))
            })
        );

        vm.stopBroadcast();

        _log(d, cf, bonus, reserve, price);
        console2.log("reserveRecipient    :", reserveRecipient);
    }

    function _envOr(string memory key, uint256 dflt) internal view returns (uint256) {
        try vm.envUint(key) returns (uint256 v) {
            return v;
        } catch {
            return dflt;
        }
    }

    function _log(Deployment memory d, uint256 cf, uint256 bonus, uint256 reserve, uint256 price)
        internal
        pure
    {
        console2.log("== KinkPool deployed ==");
        console2.log("MockERC20 USDC      :", address(d.usdc));
        console2.log("MockERC20 WETH      :", address(d.weth));
        console2.log("MockPriceOracle     :", address(d.oracle));
        console2.log("InterestRateModel   :", address(d.rateModel));
        console2.log("LendingPool         :", address(d.pool));
        console2.log("collateralFactor    :", cf);
        console2.log("liquidationBonus    :", bonus);
        console2.log("reserveFactor       :", reserve);
        console2.log("oracle init price   :", price);
    }
}
