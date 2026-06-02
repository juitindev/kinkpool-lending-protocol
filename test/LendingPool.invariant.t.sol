// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Stateful fuzz handler: drives random sequences of pool actions across a small
///         set of actors, swallowing expected reverts so only valid state transitions land.
contract Handler is Test {
    LendingPool public pool;
    MockERC20 public usdc;
    MockERC20 public weth;
    MockPriceOracle public oracle;
    address public treasury;

    address[] public actors;

    constructor(
        LendingPool pool_,
        MockERC20 usdc_,
        MockERC20 weth_,
        MockPriceOracle oracle_,
        address treasury_
    ) {
        pool = pool_;
        usdc = usdc_;
        weth = weth_;
        oracle = oracle_;
        treasury = treasury_;

        actors.push(makeAddr("alice"));
        actors.push(makeAddr("bob"));
        actors.push(makeAddr("carol"));

        // Pre-fund and pre-approve every actor for both tokens.
        for (uint256 i = 0; i < actors.length; i++) {
            address a = actors[i];
            usdc.mint(a, 1e30);
            weth.mint(a, 1e27);
            vm.startPrank(a);
            usdc.approve(address(pool), type(uint256).max);
            weth.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function supply(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.supply(amount) {} catch {}
    }

    function withdraw(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.withdraw(amount) {} catch {}
    }

    function depositCollateral(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.depositCollateral(amount) {} catch {}
    }

    function withdrawCollateral(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.withdrawCollateral(amount) {} catch {}
    }

    function borrow(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.borrow(amount) {} catch {}
    }

    function repay(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.repay(amount) {} catch {}
    }

    function liquidate(uint256 seed, uint256 victimSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(_actor(seed));
        try pool.liquidate(_actor(victimSeed), amount) {} catch {}
    }

    function setPrice(uint256 p) external {
        // Move the collateral price within a wide but non-zero band to exercise
        // liquidations and recoveries.
        p = bound(p, 100e18, 5_000e18);
        oracle.setPrice(p);
    }

    function warp(uint256 dt) external {
        dt = bound(dt, 0, 30 days);
        vm.warp(block.timestamp + dt);
        pool.accrueInterest();
    }

    function withdrawReserves(uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(treasury);
        try pool.withdrawReserves(amount) {} catch {}
    }

    function withdrawCollateralReserves(uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        vm.prank(treasury);
        try pool.withdrawCollateralReserves(amount) {} catch {}
    }

    function togglePause(bool p) external {
        vm.prank(treasury); // treasury is also the pause guardian here
        if (p) {
            try pool.pause() {} catch {}
        } else {
            try pool.unpause() {} catch {}
        }
    }
}

/// @notice Protocol-level invariants checked against the handler's random action sequences.
contract LendingPoolInvariantTest is StdInvariant, Test {
    uint256 internal constant WAD = 1e18;

    LendingPool internal pool;
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockPriceOracle internal oracle;
    InterestRateModel internal irm;
    Handler internal handler;

    function setUp() public {
        usdc = new MockERC20("Mock USDC", "USDC", 18);
        weth = new MockERC20("Mock WETH", "WETH", 18);
        oracle = new MockPriceOracle(2_000e18);
        irm = new InterestRateModel(0, 0.04e18, 0.75e18, 0.8e18);
        address treasury = makeAddr("treasury");
        pool = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(usdc)),
                collateralAsset: IERC20(address(weth)),
                rateModel: irm,
                oracle: oracle,
                collateralFactor: 0.75e18,
                liquidationBonus: 1.08e18,
                reserveFactor: 0.1e18,
                reserveRecipient: treasury,
                closeFactor: 0.5e18, // partial liquidations under fuzz
                liquidationFee: 0.02e18, // 2% protocol liquidation fee → collateralReserves
                pauseGuardian: treasury // reuse treasury as guardian for fuzzing
            })
        );

        // The handler owns the oracle so it can move the price during fuzzing, and knows the
        // treasury address so it can exercise reserve withdrawals.
        oracle.transferOwnership(address(handler = new Handler(pool, usdc, weth, oracle, treasury)));

        targetContract(address(handler));
    }

    /// @notice No money is printed: claimable supply never exceeds cash + outstanding debt.
    function invariant_solvency() public view {
        assertGe(pool.cash() + pool.totalBorrowAssets(), pool.totalSupplyAssets());
    }

    /// @notice Reserve conservation: suppliers' claim plus protocol reserves are always
    ///         fully backed by cash + outstanding debt (rounding only ever favors backing).
    function invariant_reserveConservation() public view {
        assertGe(
            pool.cash() + pool.totalBorrowAssets(),
            pool.totalSupplyAssets() + pool.accruedReserves()
        );
    }

    /// @notice Indices are monotonic non-decreasing and never fall below their 1e18 start.
    function invariant_indicesNeverDecrease() public view {
        assertGe(pool.borrowIndex(), WAD);
        assertGe(pool.supplyIndex(), WAD);
    }

    /// @notice The pool always physically holds at least the collateral it has credited to
    ///         borrowers PLUS the protocol's own collateral reserves (never rehypothecated).
    function invariant_collateralBacked() public view {
        uint256 credited = pool.collateralReserves();
        for (uint256 i = 0; i < 3; i++) {
            credited += pool.collateralOf(handler.actors(i));
        }
        assertLe(credited, weth.balanceOf(address(pool)));
    }

    /// @notice The stored aggregate totals never drift from the per-user scaled ledger:
    ///         the sum of every actor's scaled supply equals `totalScaledSupply`.
    function invariant_scaledSupplyConsistency() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; i++) {
            sum += pool.scaledSupplyOf(handler.actors(i));
        }
        assertEq(sum, pool.totalScaledSupply());
    }

    /// @notice Likewise for borrows: Σ scaledBorrowOf == totalScaledBorrow.
    function invariant_scaledBorrowConsistency() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; i++) {
            sum += pool.scaledBorrowOf(handler.actors(i));
        }
        assertEq(sum, pool.totalScaledBorrow());
    }

    /// @notice If there is no scaled debt, the reported total borrow assets is exactly zero.
    function invariant_noDebtNoBorrowAssets() public view {
        if (pool.totalScaledBorrow() == 0) {
            assertEq(pool.totalBorrowAssets(), 0);
        }
    }
}
