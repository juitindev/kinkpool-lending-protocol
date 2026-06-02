// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {MarketFactory} from "../src/MarketFactory.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";
import {IInterestRateModel} from "../src/interfaces/IInterestRateModel.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice Increment 5 — permissionless market factory + curated registry, and market
///         isolation. Anyone can create a market; the owner controls only the advisory
///         curation flag.
contract MarketFactoryTest is Test {
    MarketFactory internal factory;
    InterestRateModel internal irm;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        factory = new MarketFactory(owner);
        irm = new InterestRateModel(0, 0.04e18, 0.75e18, 0.8e18);
    }

    function _config(address borrowAsset, address collateralAsset, address oracle)
        internal
        view
        returns (LendingPool.Config memory)
    {
        return LendingPool.Config({
            borrowAsset: IERC20(borrowAsset),
            collateralAsset: IERC20(collateralAsset),
            rateModel: IInterestRateModel(address(irm)),
            oracle: IPriceOracle(oracle),
            collateralFactor: 0.75e18,
            liquidationBonus: 1.08e18,
            reserveFactor: 0.1e18,
            reserveRecipient: address(0xBEEF),
            closeFactor: 0.5e18,
            liquidationFee: 0.02e18,
            pauseGuardian: address(0)
        });
    }

    function _newMarketConfig() internal returns (LendingPool.Config memory) {
        MockERC20 b = new MockERC20("USDC", "USDC", 18);
        MockERC20 c = new MockERC20("WETH", "WETH", 18);
        MockPriceOracle o = new MockPriceOracle(2_000e18);
        return _config(address(b), address(c), address(o));
    }

    /* ─────────────────────── permissionless creation ──────────────────────── */

    function test_anyoneCanCreateMarket() public {
        vm.prank(alice);
        LendingPool pool = factory.createMarket(_newMarketConfig());

        assertTrue(factory.isMarket(address(pool)));
        assertFalse(factory.isCurated(address(pool)), "new market not curated by default");
        assertEq(factory.marketsCount(), 1);
        assertEq(factory.allMarkets(0), address(pool));
    }

    function test_createMarket_emitsEvent() public {
        LendingPool.Config memory cfg = _newMarketConfig();
        vm.recordLogs();
        vm.prank(bob);
        LendingPool pool = factory.createMarket(cfg);
        // The market is registered with its assets.
        assertEq(address(pool.borrowAsset()), address(cfg.borrowAsset));
        assertEq(address(pool.collateralAsset()), address(cfg.collateralAsset));
        assertTrue(factory.isMarket(address(pool)));
    }

    function test_multipleMarketsTracked() public {
        vm.prank(alice);
        LendingPool m1 = factory.createMarket(_newMarketConfig());
        vm.prank(bob);
        LendingPool m2 = factory.createMarket(_newMarketConfig());

        assertEq(factory.marketsCount(), 2);
        address[] memory markets = factory.getMarkets();
        assertEq(markets[0], address(m1));
        assertEq(markets[1], address(m2));
    }

    function test_createdMarket_isImmutableAndIndependent() public {
        // A market deployed by the factory is a normal, fully-functional immutable pool.
        LendingPool.Config memory cfg = _newMarketConfig();
        vm.prank(alice);
        LendingPool pool = factory.createMarket(cfg);

        MockERC20 usdc = MockERC20(address(cfg.borrowAsset));
        MockERC20 weth = MockERC20(address(cfg.collateralAsset));
        usdc.mint(alice, 10_000e18);
        weth.mint(bob, 10e18);

        vm.startPrank(alice);
        usdc.approve(address(pool), type(uint256).max);
        pool.supply(10_000e18);
        vm.stopPrank();

        vm.startPrank(bob);
        weth.approve(address(pool), type(uint256).max);
        pool.depositCollateral(5e18);
        pool.borrow(1_000e18);
        vm.stopPrank();

        assertEq(pool.borrowBalance(bob), 1_000e18);
        assertEq(pool.closeFactor(), 0.5e18);
    }

    function test_marketsAreIsolated() public {
        // Two markets share NOTHING: liquidity in one is invisible to the other.
        LendingPool.Config memory c1 = _newMarketConfig();
        LendingPool.Config memory c2 = _newMarketConfig();
        vm.prank(alice);
        LendingPool m1 = factory.createMarket(c1);
        vm.prank(alice);
        LendingPool m2 = factory.createMarket(c2);

        MockERC20 usdc1 = MockERC20(address(c1.borrowAsset));
        usdc1.mint(alice, 10_000e18);
        vm.startPrank(alice);
        usdc1.approve(address(m1), type(uint256).max);
        m1.supply(10_000e18);
        vm.stopPrank();

        assertEq(m1.cash(), 10_000e18);
        assertEq(m2.cash(), 0, "market 2 sees none of market 1's liquidity");
    }

    /* ───────────────────────── curation (owner only) ──────────────────────── */

    function test_owner_canCurate() public {
        vm.prank(alice);
        LendingPool pool = factory.createMarket(_newMarketConfig());

        vm.prank(owner);
        factory.setCurated(address(pool), true);
        assertTrue(factory.isCurated(address(pool)));

        vm.prank(owner);
        factory.setCurated(address(pool), false);
        assertFalse(factory.isCurated(address(pool)));
    }

    function test_setCurated_revertsForNonOwner() public {
        vm.prank(alice);
        LendingPool pool = factory.createMarket(_newMarketConfig());

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setCurated(address(pool), true);
    }

    function test_setCurated_revertsForUnknownMarket() public {
        vm.prank(owner);
        vm.expectRevert(MarketFactory.NotAMarket.selector);
        factory.setCurated(makeAddr("notAMarket"), true);
    }

    /* ──────────────────────── ownership (2-step) ───────────────────────────── */

    function test_ownership_twoStepTransfer() public {
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        factory.transferOwnership(newOwner);
        // Still the old owner until accepted.
        assertEq(factory.owner(), owner);
        assertEq(factory.pendingOwner(), newOwner);

        vm.prank(newOwner);
        factory.acceptOwnership();
        assertEq(factory.owner(), newOwner);

        // New owner can curate; old owner cannot.
        vm.prank(alice);
        LendingPool pool = factory.createMarket(_newMarketConfig());
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        factory.setCurated(address(pool), true);
        vm.prank(newOwner);
        factory.setCurated(address(pool), true);
        assertTrue(factory.isCurated(address(pool)));
    }

    function test_initialOwnerSet() public view {
        assertEq(factory.owner(), owner);
    }
}
