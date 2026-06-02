// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseTest} from "./BaseTest.t.sol";
import {LendingPool} from "../src/LendingPool.sol";

/// @notice Increment 3 — configurable close factor + protocol liquidation fee.
///         The pool here uses a 50% close factor and a 10% liquidation fee.
contract LiquidationTest is BaseTest {
    uint256 internal constant CLOSE = 0.5e18; // 50% max repay per liquidation
    uint256 internal constant FEE = 0.1e18; // 10% protocol cut of seized collateral

    function setUp() public override {
        super.setUp();
        pool = new LendingPool(_config(CLOSE, FEE));
    }

    /// @dev Put the borrower in an unhealthy-but-NOT-underwater state so the close factor
    ///      actually binds: collateralValue ∈ (debt, debt/CF).
    function _setupUnhealthyNotUnderwater() internal {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // 1 WETH @ $2000 = $2000
        _borrow(borrower, 1_500e18); // HF = 1.0
        // Drop to $1700: collateralValue 1700 > debt 1500 (not underwater),
        // HF = 1700*0.75/1500 = 0.85 < 1 (unhealthy).
        oracle.setPrice(1_700e18);
    }

    function test_partialLiquidation_cappedByCloseFactor() public {
        _setupUnhealthyNotUnderwater();

        uint256 collBefore = pool.collateralOf(borrower);
        uint256 liqWethBefore = weth.balanceOf(liquidator);

        // Liquidator asks to repay the whole debt, but the close factor caps it to 50%.
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        // Only 750 (= 50% of 1500) was repaid.
        assertApproxEqAbs(pool.borrowBalance(borrower), 750e18, 1, "half the debt remains");

        // Collateral conservation: borrower's loss == liquidator gain + protocol reserves.
        uint256 totalSeize = collBefore - pool.collateralOf(borrower);
        uint256 liqGain = weth.balanceOf(liquidator) - liqWethBefore;
        uint256 protocolCut = pool.collateralReserves();
        assertEq(liqGain + protocolCut, totalSeize, "seize conserved");

        // Protocol fee is 10% of the seized collateral (rounded down).
        assertEq(protocolCut, (totalSeize * FEE) / WAD, "10% fee to collateral reserves");
        assertGt(protocolCut, 0);
    }

    function test_partialLiquidation_secondCallContinues() public {
        _setupUnhealthyNotUnderwater();
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, type(uint256).max); // capped to 50% → repays 750
        assertApproxEqAbs(pool.borrowBalance(borrower), 750e18, 1);

        // Still unhealthy → a second liquidation can repay 50% of the remaining 750 = 375.
        assertLt(pool.healthFactor(borrower), WAD);
        pool.liquidate(borrower, type(uint256).max);
        vm.stopPrank();
        assertApproxEqAbs(pool.borrowBalance(borrower), 375e18, 2, "another 50% repaid");
    }

    function test_underwaterPosition_bypassesCloseFactor() public {
        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18);
        _borrow(borrower, 1_500e18);

        // Crash to $1400: collateralValue 1400 < debt 1500 ⇒ underwater ⇒ full close allowed,
        // bounded only by available collateral.
        oracle.setPrice(1_400e18);

        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, type(uint256).max);
        vm.stopPrank();

        // Full close attempted: seize would be 1500*1.08/1400 = 1.157 WETH > 1 available, so
        // all collateral is seized and the repay is scaled down — bad debt remains.
        assertEq(pool.collateralOf(borrower), 0, "all collateral seized");
        assertGt(pool.borrowBalance(borrower), 0, "residual bad debt");
        // Even on the capped path the protocol still took its fee from the seized collateral.
        assertGt(pool.collateralReserves(), 0, "fee taken");
    }

    function test_withdrawCollateralReserves_byTreasury() public {
        _setupUnhealthyNotUnderwater();
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        uint256 reserves = pool.collateralReserves();
        assertGt(reserves, 0);

        uint256 balBefore = weth.balanceOf(treasury);
        vm.prank(treasury);
        pool.withdrawCollateralReserves(type(uint256).max);

        assertEq(weth.balanceOf(treasury) - balBefore, reserves, "treasury got collateral fee");
        assertEq(pool.collateralReserves(), 0, "collateral reserves cleared");
    }

    function test_withdrawCollateralReserves_revertsForNonRecipient() public {
        _setupUnhealthyNotUnderwater();
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        pool.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        vm.prank(borrower);
        vm.expectRevert(LendingPool.NotReserveRecipient.selector);
        pool.withdrawCollateralReserves(1);
    }

    function test_withdrawCollateralReserves_revertsWhenEmpty() public {
        vm.prank(treasury);
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.withdrawCollateralReserves(type(uint256).max);
    }

    function test_zeroFee_liquidatorGetsFullSeize() public {
        // A market with fee = 0 hands the entire seize to the liquidator (no reserves).
        LendingPool p = new LendingPool(_config(CLOSE, 0));
        _supplyTo(p, supplier, 100_000e18);
        _depositTo(p, borrower, 1e18);
        vm.prank(borrower);
        p.borrow(1_500e18);
        oracle.setPrice(1_700e18);

        uint256 liqBefore = weth.balanceOf(liquidator);
        uint256 collBefore = p.collateralOf(borrower);
        vm.startPrank(liquidator);
        usdc.approve(address(p), type(uint256).max);
        p.liquidate(borrower, 1_500e18);
        vm.stopPrank();

        assertEq(p.collateralReserves(), 0, "no fee");
        assertEq(weth.balanceOf(liquidator) - liqBefore, collBefore - p.collateralOf(borrower));
    }

    /// @notice Core safety property (fuzzed): a position with HF ≥ 1 can NEVER be
    ///         liquidated, and one with HF < 1 always can. The liquidation gate matches the
    ///         health factor exactly, for any price.
    function testFuzz_liquidationGateMatchesHealthFactor(uint256 price) public {
        price = bound(price, 500e18, 5_000e18);

        _supply(supplier, 100_000e18);
        _depositCollateral(borrower, 1e18); // $2000 at the initial price
        _borrow(borrower, 1_000e18); // HF = 1.5 at $2000

        oracle.setPrice(price);
        uint256 hf = pool.healthFactor(borrower);

        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        if (hf >= WAD) {
            // Healthy → liquidation must be rejected.
            vm.expectRevert(LendingPool.PositionHealthy.selector);
            pool.liquidate(borrower, 100e18);
        } else {
            // Unhealthy → liquidation must succeed and reduce the debt.
            uint256 debtBefore = pool.borrowBalance(borrower);
            pool.liquidate(borrower, 100e18);
            assertLt(pool.borrowBalance(borrower), debtBefore);
        }
        vm.stopPrank();
    }

    /* helpers for an alternate pool instance */
    function _supplyTo(LendingPool p, address who, uint256 amt) internal {
        vm.startPrank(who);
        usdc.approve(address(p), amt);
        p.supply(amt);
        vm.stopPrank();
    }

    function _depositTo(LendingPool p, address who, uint256 amt) internal {
        vm.startPrank(who);
        weth.approve(address(p), amt);
        p.depositCollateral(amt);
        vm.stopPrank();
    }
}
