// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";

/// @notice Unit tests for the standalone kinked rate curve — the protocol centerpiece.
contract InterestRateModelTest is Test {
    InterestRateModel internal irm;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant SECONDS_PER_YEAR = 365 days;

    // Reference parameters: 0% base, 4% slope1, 75% slope2, kink at 80%.
    uint256 internal constant BASE = 0;
    uint256 internal constant SLOPE1 = 0.04e18;
    uint256 internal constant SLOPE2 = 0.75e18;
    uint256 internal constant KINK = 0.80e18;

    function setUp() public {
        irm = new InterestRateModel(BASE, SLOPE1, SLOPE2, KINK);
    }

    /* ───────────────────────── constructor / params ───────────────────────── */

    function test_constructor_storesPerSecondRates() public view {
        assertEq(irm.baseRatePerSecond(), BASE / SECONDS_PER_YEAR, "base/s");
        assertEq(irm.slope1PerSecond(), SLOPE1 / SECONDS_PER_YEAR, "slope1/s");
        assertEq(irm.slope2PerSecond(), SLOPE2 / SECONDS_PER_YEAR, "slope2/s");
        assertEq(irm.kink(), KINK, "kink");
        assertEq(irm.baseRatePerYear(), BASE);
        assertEq(irm.slope1PerYear(), SLOPE1);
        assertEq(irm.slope2PerYear(), SLOPE2);
    }

    function test_constructor_revertsOnZeroKink() public {
        vm.expectRevert(InterestRateModel.KinkOutOfRange.selector);
        new InterestRateModel(BASE, SLOPE1, SLOPE2, 0);
    }

    function test_constructor_revertsOnKinkAtOrAboveOne() public {
        vm.expectRevert(InterestRateModel.KinkOutOfRange.selector);
        new InterestRateModel(BASE, SLOPE1, SLOPE2, WAD);
        vm.expectRevert(InterestRateModel.KinkOutOfRange.selector);
        new InterestRateModel(BASE, SLOPE1, SLOPE2, WAD + 1);
    }

    function test_constructor_revertsOnInvertedSlopes() public {
        // slope2 < slope1 defeats the kink design.
        vm.expectRevert(InterestRateModel.SlopesInverted.selector);
        new InterestRateModel(BASE, 0.5e18, 0.4e18, KINK);
    }

    /* ──────────────────────────── utilization ─────────────────────────────── */

    function test_utilization_zeroWhenNoBorrows() public view {
        assertEq(irm.utilizationRate(1000e18, 0), 0);
        assertEq(irm.utilizationRate(0, 0), 0);
    }

    function test_utilization_half() public view {
        assertEq(irm.utilizationRate(500e18, 500e18), 0.5e18);
    }

    function test_utilization_full() public view {
        assertEq(irm.utilizationRate(0, 500e18), WAD);
    }

    /* ───────────────────────────── the curve ──────────────────────────────── */

    function test_borrowRate_atZeroUtilEqualsBase() public view {
        assertEq(irm.borrowRateForUtilization(0), irm.baseRatePerSecond());
    }

    function test_borrowRate_atKink() public view {
        // base + slope1·kink.
        uint256 expected = irm.baseRatePerSecond() + (irm.slope1PerSecond() * KINK) / WAD;
        assertEq(irm.borrowRateForUtilization(KINK), expected);
    }

    function test_borrowRate_aboveKinkUsesSteepSlope() public view {
        uint256 rateAtKink = irm.borrowRateForUtilization(KINK);
        uint256 rateAtFull = irm.borrowRateForUtilization(WAD);
        uint256 expectedFull = rateAtKink + (irm.slope2PerSecond() * (WAD - KINK)) / WAD;
        assertEq(rateAtFull, expectedFull, "above-kink value");

        // The steep regime must be much steeper than the gentle one. Over the 20% band
        // above the kink the rate should climb far more than over the whole 80% below it.
        uint256 deltaBelow = rateAtKink - irm.borrowRateForUtilization(0); // across 80% util
        uint256 deltaAbove = rateAtFull - rateAtKink; // across 20% util
        assertGt(deltaAbove, deltaBelow, "kink should make the upper slope dominate");
    }

    function test_borrowRate_continuousAtKink() public view {
        // Just below the kink the gentle slope still applies; the value should be within a
        // rounding hair of the value AT the kink (continuity of the piecewise function).
        uint256 justBelow = irm.borrowRateForUtilization(KINK - 1);
        uint256 atKink = irm.borrowRateForUtilization(KINK);
        assertApproxEqAbs(justBelow, atKink, 2, "curve must be continuous at the kink");
        assertLe(justBelow, atKink);
    }

    function test_borrowRate_monotonicNonDecreasing() public view {
        uint256 prev;
        for (uint256 u = 0; u <= WAD; u += 0.05e18) {
            uint256 r = irm.borrowRateForUtilization(u);
            assertGe(r, prev, "rate must never decrease with utilization");
            prev = r;
        }
    }

    function test_borrowRate_matchesUtilizationOverload() public view {
        // borrowRatePerSecond(cash,borrows) must equal borrowRateForUtilization(U).
        uint256 cash = 200e18;
        uint256 borrows = 800e18; // U = 0.8 exactly = kink
        uint256 u = irm.utilizationRate(cash, borrows);
        assertEq(u, KINK);
        assertEq(irm.borrowRatePerSecond(cash, borrows), irm.borrowRateForUtilization(u));
    }

    /* ───────────────────────────── supply rate ────────────────────────────── */

    function test_supplyRate_neverExceedsBorrowRate() public view {
        uint256 rf = 0.1e18;
        for (uint256 u = 0; u <= WAD; u += 0.1e18) {
            // Construct a (cash, borrows) pair with this utilization.
            uint256 borrows = u; // pick borrows = u, then cash = WAD - u so total = WAD
            uint256 cash = WAD - u;
            uint256 br = irm.borrowRatePerSecond(cash, borrows);
            uint256 sr = irm.supplyRatePerSecond(cash, borrows, rf);
            assertLe(sr, br, "supply rate must not exceed borrow rate");
        }
    }

    function test_supplyRate_zeroReserveFactorFormula() public view {
        uint256 cash = 200e18;
        uint256 borrows = 800e18; // U = 0.8
        uint256 u = irm.utilizationRate(cash, borrows);
        uint256 br = irm.borrowRatePerSecond(cash, borrows);
        // With reserveFactor = 0: supplyRate = U · borrowRate.
        uint256 expected = (u * br) / WAD;
        assertEq(irm.supplyRatePerSecond(cash, borrows, 0), expected);
    }

    function test_supplyRate_reserveFactorReducesYield() public view {
        uint256 cash = 200e18;
        uint256 borrows = 800e18;
        uint256 noReserve = irm.supplyRatePerSecond(cash, borrows, 0);
        uint256 withReserve = irm.supplyRatePerSecond(cash, borrows, 0.1e18);
        assertLt(withReserve, noReserve, "reserve factor must cut supplier yield");
        // 10% reserve ⇒ suppliers get 90% of the no-reserve rate.
        assertApproxEqAbs(withReserve, (noReserve * 0.9e18) / WAD, 2);
    }

    function test_supplyRate_zeroWhenNoBorrows() public view {
        assertEq(irm.supplyRatePerSecond(1000e18, 0, 0.1e18), 0);
    }

    /* ──────────────────────────────── fuzz ────────────────────────────────── */

    function testFuzz_monotonic(uint256 u1, uint256 u2) public view {
        u1 = bound(u1, 0, WAD);
        u2 = bound(u2, 0, WAD);
        if (u1 > u2) (u1, u2) = (u2, u1);
        assertGe(irm.borrowRateForUtilization(u2), irm.borrowRateForUtilization(u1));
    }

    function testFuzz_supplyLeBorrow(uint256 cash, uint256 borrows, uint256 rf) public view {
        cash = bound(cash, 0, 1e30);
        borrows = bound(borrows, 0, 1e30);
        rf = bound(rf, 0, WAD - 1);
        uint256 br = irm.borrowRatePerSecond(cash, borrows);
        uint256 sr = irm.supplyRatePerSecond(cash, borrows, rf);
        assertLe(sr, br);
    }
}
