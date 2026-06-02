// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseTest} from "./BaseTest.t.sol";
import {LendingPool} from "../src/LendingPool.sol";

/// @notice Increment 4 — the bounded pause guardian. The base pool wires `guardian` as the
///         pause guardian. The guardian can halt `supply`/`borrow` ONLY; every exit path
///         (withdraw, withdrawCollateral, repay, liquidate, depositCollateral) stays open.
contract PauseTest is BaseTest {
    function test_guardianIsSet() public view {
        assertEq(pool.pauseGuardian(), guardian);
        assertFalse(pool.paused());
    }

    function test_pause_blocksSupplyAndBorrow() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 10e18);

        vm.prank(guardian);
        pool.pause();
        assertTrue(pool.paused());

        vm.startPrank(supplier);
        usdc.approve(address(pool), 1e18);
        vm.expectRevert(LendingPool.Paused.selector);
        pool.supply(1e18);
        vm.stopPrank();

        vm.prank(borrower);
        vm.expectRevert(LendingPool.Paused.selector);
        pool.borrow(1e18);
    }

    function test_pause_neverBlocksExits() public {
        // Set up a position, then pause; the user must still be able to fully exit.
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 1_000e18);

        vm.prank(guardian);
        pool.pause();

        // repay works
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        pool.repay(500e18);
        vm.stopPrank();

        // withdrawCollateral works (position is healthy after partial repay)
        vm.prank(borrower);
        pool.withdrawCollateral(1e18);

        // repay the rest, then withdraw all collateral
        vm.startPrank(borrower);
        pool.repay(type(uint256).max);
        vm.stopPrank();
        vm.prank(borrower);
        pool.withdrawCollateral(9e18);
        assertEq(pool.collateralOf(borrower), 0);

        // supplier can withdraw fully while paused
        vm.prank(supplier);
        pool.withdrawMax();
        assertEq(pool.supplyBalance(supplier), 0);
    }

    function test_pause_neverBlocksLiquidation() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);
        oracle.setPrice(1_700e18); // unhealthy

        vm.prank(guardian);
        pool.pause();

        // Liquidations keep protecting suppliers even while paused.
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 500e18);
        vm.stopPrank();
        assertLt(pool.borrowBalance(borrower), 1_500e18);
    }

    function test_unpause_restoresSupplyAndBorrow() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 10e18);

        vm.prank(guardian);
        pool.pause();
        vm.prank(guardian);
        pool.unpause();
        assertFalse(pool.paused());

        // Both work again.
        _supply(supplier, 1_000e18);
        _borrow(borrower, 1_000e18);
        assertEq(pool.borrowBalance(borrower), 1_000e18);
    }

    function test_pause_revertsForNonGuardian() public {
        vm.prank(supplier);
        vm.expectRevert(LendingPool.NotPauseGuardian.selector);
        pool.pause();

        vm.prank(borrower);
        vm.expectRevert(LendingPool.NotPauseGuardian.selector);
        pool.unpause();
    }

    /// @notice A market deployed with pauseGuardian == address(0) is permanently unpausable.
    function test_zeroGuardian_isUnpausable() public {
        LendingPool.Config memory c = _config(1e18, 0);
        c.pauseGuardian = address(0);
        LendingPool p = new LendingPool(c);

        assertEq(p.pauseGuardian(), address(0));
        // Nobody can pause it — address(0) can never be msg.sender.
        vm.expectRevert(LendingPool.NotPauseGuardian.selector);
        p.pause();
    }
}
