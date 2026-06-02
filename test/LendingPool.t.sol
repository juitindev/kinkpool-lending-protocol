// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseTest} from "./BaseTest.t.sol";
import {LendingPool} from "../src/LendingPool.sol";

/// @notice Flow, revert-path, and scenario tests for the LendingPool core.
contract LendingPoolTest is BaseTest {
    /* ─────────────────────────── supply / withdraw ────────────────────────── */

    function test_supply_creditsBalanceAndPullsTokens() public {
        _supply(supplier, 1_000e18);
        assertEq(pool.supplyBalance(supplier), 1_000e18, "supply balance");
        assertEq(pool.cash(), 1_000e18, "pool cash");
        assertEq(pool.totalSupplyAssets(), 1_000e18, "total supply assets");
        assertEq(usdc.balanceOf(supplier), 1_000_000e18 - 1_000e18, "supplier wallet");
    }

    function test_withdraw_returnsTokens() public {
        _supply(supplier, 1_000e18);
        vm.prank(supplier);
        pool.withdraw(400e18);
        assertEq(pool.supplyBalance(supplier), 600e18);
        assertEq(usdc.balanceOf(supplier), 1_000_000e18 - 600e18);
    }

    function test_withdrawMax_clearsPosition() public {
        _supply(supplier, 1_000e18);
        vm.prank(supplier);
        pool.withdrawMax();
        assertEq(pool.supplyBalance(supplier), 0);
        assertEq(pool.cash(), 0);
        assertEq(usdc.balanceOf(supplier), 1_000_000e18);
    }

    function test_supply_revertsOnZero() public {
        vm.prank(supplier);
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.supply(0);
    }

    function test_withdraw_revertsWhenExceedsBalance() public {
        _supply(supplier, 1_000e18);
        vm.prank(supplier);
        vm.expectRevert(LendingPool.InsufficientSupplyBalance.selector);
        pool.withdraw(1_000e18 + 1);
    }

    function test_withdraw_revertsWhenExceedsLiquidity() public {
        // Supplier funds 10k, borrower draws most of it; supplier can't pull beyond cash.
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18); // 10 WETH = $20k collateral
        _borrow(borrower, 9_000e18); // cash now 1k
        vm.prank(supplier);
        vm.expectRevert(LendingPool.InsufficientLiquidity.selector);
        pool.withdraw(2_000e18);
    }

    function test_withdrawMax_revertsWhenNothingSupplied() public {
        vm.prank(supplier);
        vm.expectRevert(LendingPool.InsufficientSupplyBalance.selector);
        pool.withdrawMax();
    }

    /* ──────────────────────────── collateral ──────────────────────────────── */

    function test_depositCollateral_records() public {
        _depositCollateral(borrower, 5e18);
        assertEq(pool.collateralOf(borrower), 5e18);
        assertEq(weth.balanceOf(address(pool)), 5e18);
    }

    function test_withdrawCollateral_whenNoDebt() public {
        _depositCollateral(borrower, 5e18);
        vm.prank(borrower);
        pool.withdrawCollateral(5e18);
        assertEq(pool.collateralOf(borrower), 0);
        assertEq(weth.balanceOf(borrower), 1_000e18);
    }

    function test_withdrawCollateral_revertsIfWouldBeUnhealthy() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // $2000
        _borrow(borrower, 1_500e18); // exactly at CF (HF = 1.0)
        // Removing any collateral makes HF < 1.
        vm.prank(borrower);
        vm.expectRevert(LendingPool.Undercollateralized.selector);
        pool.withdrawCollateral(1);
    }

    function test_withdrawCollateral_revertsOnExcess() public {
        _depositCollateral(borrower, 5e18);
        vm.prank(borrower);
        vm.expectRevert(LendingPool.InsufficientCollateral.selector);
        pool.withdrawCollateral(5e18 + 1);
    }

    /* ──────────────────────────── borrow / repay ──────────────────────────── */

    function test_borrow_happyPath() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // $2000
        _borrow(borrower, 1_000e18);
        assertEq(pool.borrowBalance(borrower), 1_000e18);
        assertEq(usdc.balanceOf(borrower), 1_000_000e18 + 1_000e18);
        assertEq(pool.cash(), 99_000e18);
    }

    function test_borrow_exactlyAtCollateralFactor() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // $2000, CF 0.75 → max 1500
        _borrow(borrower, 1_500e18); // HF == 1e18 exactly, allowed
        assertEq(pool.healthFactor(borrower), WAD);
    }

    function test_borrow_oneWeiOverCollateralFactorReverts() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        vm.prank(borrower);
        vm.expectRevert(LendingPool.Undercollateralized.selector);
        pool.borrow(1_500e18 + 1);
    }

    function test_borrow_revertsWhenInsufficientLiquidity() public {
        _supply(supplier, 1_000e18);
        _depositCollateral(borrower, 100e18); // plenty of collateral
        vm.prank(borrower);
        vm.expectRevert(LendingPool.InsufficientLiquidity.selector);
        pool.borrow(1_001e18);
    }

    function test_repay_partial() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);
        _repay(borrower, 500e18);
        assertEq(pool.borrowBalance(borrower), 1_000e18);
    }

    function test_repay_fullWithMaxUint() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        pool.repay(type(uint256).max);
        vm.stopPrank();
        assertEq(pool.borrowBalance(borrower), 0);
        assertEq(pool.totalBorrowAssets(), 0);
    }

    function test_repay_revertsWhenNoDebt() public {
        vm.startPrank(borrower);
        usdc.approve(address(pool), 100e18);
        vm.expectRevert(LendingPool.NoDebt.selector);
        pool.repay(100e18);
        vm.stopPrank();
    }

    function test_borrow_revertsOnZero() public {
        vm.prank(borrower);
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.borrow(0);
    }

    /* ───────────────────────── interest accrual ───────────────────────────── */

    function test_accrual_growsDebtAndSupply() public {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18); // ample collateral
        _borrow(borrower, 8_000e18); // U = 0.8 = kink

        uint256 debt0 = pool.borrowBalance(borrower);
        uint256 supply0 = pool.supplyBalance(supplier);

        vm.warp(block.timestamp + 365 days);
        pool.accrueInterest();

        // At the kink the per-year borrow rate ≈ slope1 · kink = 4% · 0.8 = 3.2%.
        uint256 debt1 = pool.borrowBalance(borrower);
        assertApproxEqRel(debt1, (debt0 * 1.032e18) / WAD, 1e15, "debt +~3.2%");

        // Suppliers receive (1 − reserveFactor) of the interest = 90% of 256 ≈ 230.4.
        uint256 supply1 = pool.supplyBalance(supplier);
        uint256 expectedInterest = ((debt1 - debt0) * (WAD - RESERVE)) / WAD;
        assertApproxEqRel(supply1 - supply0, expectedInterest, 1e15, "supplier interest");
    }

    function test_accrual_reserveStaysInPool() public {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 8_000e18);

        vm.warp(block.timestamp + 365 days);
        pool.accrueInterest();

        // Borrower repays in full; pool cash should exceed what suppliers can withdraw by
        // roughly the reserve cut of the interest (the stranded reserves).
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        pool.repay(type(uint256).max);
        vm.stopPrank();

        uint256 supplierClaim = pool.supplyBalance(supplier);
        uint256 cashAfter = pool.cash();
        assertGt(cashAfter, supplierClaim, "reserves must remain after suppliers paid");
    }

    function test_accrual_noBorrowsNoInterest() public {
        _supply(supplier, 10_000e18);
        uint256 before = pool.supplyBalance(supplier);
        vm.warp(block.timestamp + 365 days);
        pool.accrueInterest();
        assertEq(pool.supplyBalance(supplier), before, "no interest without borrows");
    }

    function test_accrual_dtZeroIsNoop() public {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 8_000e18);
        uint256 idxBefore = pool.borrowIndex();
        pool.accrueInterest(); // same block, dt = 0
        assertEq(pool.borrowIndex(), idxBefore);
    }

    /* ─────────────────── two suppliers split interest pro-rata ─────────────── */

    function test_twoSuppliers_splitInterestProportionally() public {
        _supply(supplier, 10_000e18); // 1/4 of pool
        _supply(supplier2, 30_000e18); // 3/4 of pool
        _depositCollateral(borrower, 50e18);
        _borrow(borrower, 32_000e18); // U = 0.8

        vm.warp(block.timestamp + 365 days);
        pool.accrueInterest();

        uint256 gain1 = pool.supplyBalance(supplier) - 10_000e18;
        uint256 gain2 = pool.supplyBalance(supplier2) - 30_000e18;
        assertGt(gain1, 0);
        // supplier2 should earn ~3× supplier (3:1 share of the pool).
        assertApproxEqRel(gain2, gain1 * 3, 1e15, "interest split 1:3");
    }

    /* ──────────────────────────── liquidation ─────────────────────────────── */

    function test_liquidate_fullRepayPaysBonus() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // $2000
        _borrow(borrower, 1_500e18); // HF = 1.0

        // Price drops $2000 → $1800: HF = 1800·0.75/1500 = 0.9 < 1.
        oracle.setPrice(1_800e18);
        assertLt(pool.healthFactor(borrower), WAD);

        uint256 liqWethBefore = weth.balanceOf(liquidator);
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        // seize = 1500·1.08 / 1800 = 0.9 WETH.
        assertEq(pool.borrowBalance(borrower), 0, "debt cleared");
        assertEq(weth.balanceOf(liquidator) - liqWethBefore, 0.9e18, "seized collateral");
        assertEq(pool.collateralOf(borrower), 0.1e18, "borrower residual collateral");
    }

    function test_liquidate_partial() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);
        oracle.setPrice(1_800e18);

        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 750e18); // repay half
        vm.stopPrank();

        assertApproxEqAbs(pool.borrowBalance(borrower), 750e18, 1, "half debt remains");
        // seize = 750·1.08/1800 = 0.45 WETH.
        assertEq(pool.collateralOf(borrower), 1e18 - 0.45e18, "half collateral seized");
    }

    function test_liquidate_revertsWhenHealthy() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_000e18); // HF > 1
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        vm.expectRevert(LendingPool.PositionHealthy.selector);
        pool.liquidate(borrower, 500e18);
        vm.stopPrank();
    }

    function test_liquidate_revertsOnSelfLiquidation() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);
        oracle.setPrice(1_800e18);
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        vm.expectRevert(LendingPool.SelfLiquidation.selector);
        pool.liquidate(borrower, 100e18);
        vm.stopPrank();
    }

    function test_liquidate_revertsOnZero() public {
        vm.prank(liquidator);
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.liquidate(borrower, 0);
    }

    function test_liquidate_capsSeizeAtCollateral() public {
        // Deep underwater: collateral can't cover repay·bonus, so seize is capped and the
        // repayment is scaled down to match the collateral handed over.
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);

        // Crash price to $1000: collateral value $1000 < debt 1500 (bad-debt territory).
        oracle.setPrice(1_000e18);

        uint256 liqWethBefore = weth.balanceOf(liquidator);
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        // All collateral seized; some debt remains as bad debt (MVP-documented limitation).
        assertEq(weth.balanceOf(liquidator) - liqWethBefore, 1e18, "all collateral seized");
        assertEq(pool.collateralOf(borrower), 0, "no collateral left");
        assertGt(pool.borrowBalance(borrower), 0, "residual bad debt persists");
    }

    /* ─────────────────────────── view previews ────────────────────────────── */

    function test_views_previewAccrualWithoutStateChange() public {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 8_000e18);

        uint256 idxBefore = pool.borrowIndex(); // storage, not yet accrued
        vm.warp(block.timestamp + 365 days);

        // View getter reflects accrual even though storage index is unchanged.
        assertGt(pool.borrowBalance(borrower), 8_000e18, "view previews interest");
        assertEq(pool.borrowIndex(), idxBefore, "storage index untouched by view");
    }

    function test_healthFactor_maxWhenNoDebt() public {
        _depositCollateral(borrower, 1e18);
        assertEq(pool.healthFactor(borrower), type(uint256).max);
    }
}
