// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Shared deployment + helpers for LendingPool tests.
abstract contract BaseTest is Test {
    uint256 internal constant WAD = 1e18;

    // Rate-model params: 0% base, 4% slope1, 75% slope2, kink 80%.
    uint256 internal constant BASE = 0;
    uint256 internal constant SLOPE1 = 0.04e18;
    uint256 internal constant SLOPE2 = 0.75e18;
    uint256 internal constant KINK = 0.8e18;

    // Pool risk params.
    uint256 internal constant CF = 0.75e18; // 75% LTV
    uint256 internal constant LIQ_BONUS = 1.08e18; // +8%
    uint256 internal constant RESERVE = 0.1e18; // 10%
    uint256 internal constant CLOSE_FACTOR = 1e18; // 100% (MVP full-close default)
    uint256 internal constant LIQ_FEE = 0; // no protocol liquidation fee by default

    // Initial WETH price: $2000 per WETH, USDC = $1 → 2000e18.
    uint256 internal constant INIT_PRICE = 2000e18;

    MockERC20 internal usdc; // borrow asset
    MockERC20 internal weth; // collateral asset
    MockPriceOracle internal oracle;
    InterestRateModel internal irm;
    LendingPool internal pool;

    // Actors.
    address internal supplier = makeAddr("supplier");
    address internal supplier2 = makeAddr("supplier2");
    address internal borrower = makeAddr("borrower");
    address internal liquidator = makeAddr("liquidator");
    address internal treasury = makeAddr("treasury"); // reserveRecipient
    address internal guardian = makeAddr("guardian"); // pauseGuardian

    function setUp() public virtual {
        usdc = new MockERC20("Mock USDC", "USDC", 18);
        weth = new MockERC20("Mock WETH", "WETH", 18);
        oracle = new MockPriceOracle(INIT_PRICE);
        irm = new InterestRateModel(BASE, SLOPE1, SLOPE2, KINK);
        pool = new LendingPool(_config(CLOSE_FACTOR, LIQ_FEE));

        // Fund actors generously.
        usdc.mint(supplier, 1_000_000e18);
        usdc.mint(supplier2, 1_000_000e18);
        usdc.mint(borrower, 1_000_000e18);
        usdc.mint(liquidator, 1_000_000e18);
        weth.mint(borrower, 1_000e18);
        weth.mint(liquidator, 1_000e18);
    }

    /* ───────────────────────────── helpers ────────────────────────────────── */

    /// @dev Build the standard market config with overridable close factor / liquidation fee.
    function _config(uint256 closeFactor, uint256 liquidationFee)
        internal
        view
        returns (LendingPool.Config memory)
    {
        return LendingPool.Config({
            borrowAsset: IERC20(address(usdc)),
            collateralAsset: IERC20(address(weth)),
            rateModel: irm,
            oracle: oracle,
            collateralFactor: CF,
            liquidationBonus: LIQ_BONUS,
            reserveFactor: RESERVE,
            reserveRecipient: treasury,
            closeFactor: closeFactor,
            liquidationFee: liquidationFee,
            pauseGuardian: guardian
        });
    }

    function _supply(address who, uint256 amount) internal {
        vm.startPrank(who);
        usdc.approve(address(pool), amount);
        pool.supply(amount);
        vm.stopPrank();
    }

    function _depositCollateral(address who, uint256 amount) internal {
        vm.startPrank(who);
        weth.approve(address(pool), amount);
        pool.depositCollateral(amount);
        vm.stopPrank();
    }

    function _borrow(address who, uint256 amount) internal {
        vm.prank(who);
        pool.borrow(amount);
    }

    function _repay(address who, uint256 amount) internal {
        vm.startPrank(who);
        usdc.approve(address(pool), amount);
        pool.repay(amount);
        vm.stopPrank();
    }
}
