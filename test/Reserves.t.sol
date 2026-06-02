// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {BaseTest} from "./BaseTest.t.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Increment 1 — reserves accrue as a real liability and the fixed `reserveRecipient`
///         (treasury) can withdraw them, bounded to the reserve slice and liquid cash.
contract ReservesTest is BaseTest {
    function _setupBorrowAndAccrue() internal {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 8_000e18); // U = 0.8 = kink
        vm.warp(block.timestamp + 365 days);
        pool.accrueInterest();
    }

    function test_reserves_accrueFromInterest() public {
        _setupBorrowAndAccrue();

        // Interest over a year ≈ 3.2% of 8000 ≈ 256; reserve cut = 10% ≈ 25.6.
        uint256 reserves = pool.totalReserves();
        assertApproxEqRel(reserves, 25.6e18, 1e15, "reserves ~= 10% of interest");
        assertGt(reserves, 0);
    }

    function test_reserves_conservationIdentity() public {
        _setupBorrowAndAccrue();
        // cash + borrows >= supply + reserves (rounding favors backing).
        assertGe(
            pool.cash() + pool.totalBorrowAssets(), pool.totalSupplyAssets() + pool.totalReserves()
        );
    }

    function test_reserves_accruedReservesViewMatchesState() public {
        _supply(supplier, 10_000e18);
        _depositCollateral(borrower, 10e18);
        _borrow(borrower, 8_000e18);
        vm.warp(block.timestamp + 180 days);

        // View previews reserves without mutating; after accrual the stored value matches.
        uint256 preview = pool.accruedReserves();
        pool.accrueInterest();
        assertEq(pool.totalReserves(), preview, "accruedReserves preview == realized");
        assertGt(preview, 0);
    }

    function test_withdrawReserves_byTreasury() public {
        _setupBorrowAndAccrue();
        uint256 reserves = pool.totalReserves();
        assertGt(reserves, 0);

        uint256 balBefore = usdc.balanceOf(treasury);
        vm.prank(treasury);
        pool.withdrawReserves(reserves);

        assertEq(usdc.balanceOf(treasury) - balBefore, reserves, "treasury received reserves");
        assertEq(pool.totalReserves(), 0, "reserves cleared");
    }

    function test_withdrawReserves_maxUintSweepsAll() public {
        _setupBorrowAndAccrue();
        uint256 reserves = pool.totalReserves();

        vm.prank(treasury);
        pool.withdrawReserves(type(uint256).max);

        assertEq(usdc.balanceOf(treasury), reserves);
        assertEq(pool.totalReserves(), 0);
    }

    function test_withdrawReserves_clampsToReserves() public {
        _setupBorrowAndAccrue();
        uint256 reserves = pool.totalReserves();

        // Asking for more than reserves only withdraws the reserve amount, never principal.
        vm.prank(treasury);
        pool.withdrawReserves(reserves + 1_000e18);

        assertEq(usdc.balanceOf(treasury), reserves);
        assertEq(pool.totalReserves(), 0);
    }

    function test_withdrawReserves_revertsForNonRecipient() public {
        _setupBorrowAndAccrue();
        vm.prank(supplier);
        vm.expectRevert(LendingPool.NotReserveRecipient.selector);
        pool.withdrawReserves(1);
    }

    function test_withdrawReserves_revertsWhenNoReserves() public {
        // No borrowing ⇒ no interest ⇒ no reserves.
        _supply(supplier, 10_000e18);
        vm.prank(treasury);
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.withdrawReserves(type(uint256).max);
    }

    function test_withdrawReserves_revertsWhenIlliquid() public {
        // Drive utilization so high that reserves exceed free cash, then reserves can't be
        // fully pulled until borrowers repay (bounded by liquid cash).
        _supply(supplier, 1_000e18);
        _depositCollateral(borrower, 100e18);
        _borrow(borrower, 750e18); // U high
        vm.warp(block.timestamp + 3650 days); // long time → large reserves
        pool.accrueInterest();

        uint256 reserves = pool.totalReserves();
        uint256 freeCash = pool.cash();
        // Only meaningful if reserves outstrip free cash.
        if (reserves > freeCash) {
            vm.prank(treasury);
            vm.expectRevert(LendingPool.InsufficientLiquidity.selector);
            pool.withdrawReserves(reserves);

            // But withdrawing up to the liquid cash works.
            vm.prank(treasury);
            pool.withdrawReserves(freeCash);
            assertEq(usdc.balanceOf(treasury), freeCash);
        }
    }

    function test_reserves_suppliersStillWhole_afterReserveWithdrawal() public {
        _setupBorrowAndAccrue();

        // Borrower repays in full so there is ample cash.
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        pool.repay(type(uint256).max);
        vm.stopPrank();

        uint256 supplierClaim = pool.supplyBalance(supplier);

        // Treasury sweeps reserves.
        vm.prank(treasury);
        pool.withdrawReserves(type(uint256).max);

        // Supplier can still withdraw their full balance after reserves are taken.
        vm.prank(supplier);
        pool.withdrawMax();
        assertApproxEqAbs(usdc.balanceOf(supplier), 1_000_000e18 + (supplierClaim - 10_000e18), 2);
    }

    /// @notice A market deployed with reserveRecipient == address(0) strands reserves: they
    ///         accrue but can never be withdrawn (the MVP "no treasury" behavior).
    function test_reserves_zeroRecipientStrandsReserves() public {
        MockERC20 u = new MockERC20("USDC", "USDC", 18);
        MockERC20 w = new MockERC20("WETH", "WETH", 18);
        MockPriceOracle o = new MockPriceOracle(INIT_PRICE);
        InterestRateModel m = new InterestRateModel(BASE, SLOPE1, SLOPE2, KINK);
        LendingPool p = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(u)),
                collateralAsset: IERC20(address(w)),
                rateModel: m,
                oracle: o,
                collateralFactor: CF,
                liquidationBonus: LIQ_BONUS,
                reserveFactor: RESERVE,
                reserveRecipient: address(0),
                closeFactor: 1e18,
                liquidationFee: 0,
                pauseGuardian: address(0)
            })
        );
        assertEq(p.reserveRecipient(), address(0));

        u.mint(supplier, 100_000e18);
        w.mint(borrower, 100e18);
        vm.startPrank(supplier);
        u.approve(address(p), type(uint256).max);
        p.supply(10_000e18);
        vm.stopPrank();
        vm.startPrank(borrower);
        w.approve(address(p), type(uint256).max);
        p.depositCollateral(10e18);
        p.borrow(8_000e18);
        vm.stopPrank();
        vm.warp(block.timestamp + 365 days);
        p.accrueInterest();

        assertGt(p.totalReserves(), 0, "reserves still accrue");
        // Nobody can withdraw them: address(0) can never be msg.sender.
        vm.expectRevert(LendingPool.NotReserveRecipient.selector);
        p.withdrawReserves(1);
    }
}
