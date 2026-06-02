// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockChainlinkAggregator} from "../src/mocks/MockChainlinkAggregator.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";

/// @notice Increment 2 — the pool driven by a real Chainlink adapter. Proves the
///         circuit-breaker: a stale feed halts price-reading actions (borrow / liquidate /
///         withdrawCollateral) while price-independent actions (supply / repay) keep working.
contract ChainlinkIntegrationTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant HEARTBEAT = 1 hours;

    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockChainlinkAggregator internal ethUsd;
    ChainlinkPriceOracle internal oracle;
    InterestRateModel internal irm;
    LendingPool internal pool;

    address internal supplier = makeAddr("supplier");
    address internal borrower = makeAddr("borrower");

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new MockERC20("USDC", "USDC", 18);
        weth = new MockERC20("WETH", "WETH", 18);
        ethUsd = new MockChainlinkAggregator(8, 2000e8, "ETH / USD");
        oracle = new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)), // USDC treated as USD-pegged
            HEARTBEAT,
            HEARTBEAT,
            0,
            type(uint256).max
        );
        irm = new InterestRateModel(0, 0.04e18, 0.75e18, 0.8e18);
        pool = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(usdc)),
                collateralAsset: IERC20(address(weth)),
                rateModel: irm,
                oracle: IPriceOracle(address(oracle)),
                collateralFactor: 0.75e18,
                liquidationBonus: 1.08e18,
                reserveFactor: 0.1e18,
                reserveRecipient: address(0xBEEF),
                closeFactor: 1e18,
                liquidationFee: 0,
                pauseGuardian: address(0)
            })
        );

        usdc.mint(supplier, 1_000_000e18);
        weth.mint(borrower, 100e18);

        vm.startPrank(supplier);
        usdc.approve(address(pool), type(uint256).max);
        pool.supply(100_000e18);
        vm.stopPrank();

        vm.startPrank(borrower);
        weth.approve(address(pool), type(uint256).max);
        pool.depositCollateral(1e18); // $2000 collateral
        vm.stopPrank();
    }

    function test_borrow_worksWithFreshFeed() public {
        vm.prank(borrower);
        pool.borrow(1_000e18);
        assertEq(pool.borrowBalance(borrower), 1_000e18);
        assertEq(pool.healthFactor(borrower), 1.5e18); // 2000*0.75/1000
    }

    function test_staleFeed_haltsBorrow_butSupplyAndRepayWork() public {
        // Borrow while fresh.
        vm.prank(borrower);
        pool.borrow(1_000e18);

        // Feed goes stale.
        ethUsd.setAnswerWithTimestamp(2000e8, block.timestamp - HEARTBEAT - 1);

        // Price-reading actions fail closed.
        vm.prank(borrower);
        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        pool.borrow(1);

        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        pool.healthFactor(borrower);

        // Price-independent actions still work: suppliers can add liquidity...
        vm.startPrank(supplier);
        pool.supply(1_000e18);
        vm.stopPrank();

        // ...and borrowers can repay (reducing risk) even while the oracle is down.
        vm.startPrank(borrower);
        usdc.approve(address(pool), type(uint256).max);
        pool.repay(500e18);
        vm.stopPrank();
        assertApproxEqAbs(pool.borrowBalance(borrower), 500e18, 1);
    }

    function test_staleFeed_haltsLiquidation() public {
        vm.prank(borrower);
        pool.borrow(1_500e18); // at the CF edge

        // Even though a price drop would make this liquidatable, a STALE feed must not be
        // used to liquidate — the adapter reverts, protecting borrowers from bad data.
        ethUsd.setAnswerWithTimestamp(1_500e8, block.timestamp - HEARTBEAT - 1);
        address liquidator = makeAddr("liquidator");
        usdc.mint(liquidator, 10_000e18);
        vm.startPrank(liquidator);
        usdc.approve(address(pool), type(uint256).max);
        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        pool.liquidate(borrower, 100e18);
        vm.stopPrank();
    }

    function test_recoveredFeed_resumesNormally() public {
        vm.prank(borrower);
        pool.borrow(1_000e18);

        ethUsd.setAnswerWithTimestamp(2000e8, block.timestamp - HEARTBEAT - 1);
        vm.prank(borrower);
        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        pool.borrow(1);

        // Feed updates again → fresh → actions resume.
        ethUsd.setAnswer(2000e8);
        vm.prank(borrower);
        pool.borrow(100e18);
        assertApproxEqAbs(pool.borrowBalance(borrower), 1_100e18, 1);
    }
}
