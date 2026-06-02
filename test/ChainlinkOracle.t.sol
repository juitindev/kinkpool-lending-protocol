// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {MockChainlinkAggregator} from "../src/mocks/MockChainlinkAggregator.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";

/// @notice Increment 2 — Chainlink adapter: normalization, quotient pricing, and the
///         fail-closed hardening (staleness, non-positive, incomplete round, bounds).
contract ChainlinkOracleTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant HEARTBEAT = 1 hours;

    MockChainlinkAggregator internal ethUsd; // 8 decimals, e.g. 2000e8
    MockChainlinkAggregator internal usdcUsd; // 8 decimals, e.g. 1e8

    function setUp() public {
        // Move to a non-zero timestamp so freshness math is realistic.
        vm.warp(1_700_000_000);
        ethUsd = new MockChainlinkAggregator(8, 2000e8, "ETH / USD");
        usdcUsd = new MockChainlinkAggregator(8, 1e8, "USDC / USD");
    }

    function _oracle(bool withBorrowFeed) internal returns (ChainlinkPriceOracle) {
        return new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(withBorrowFeed ? address(usdcUsd) : address(0)),
            HEARTBEAT,
            HEARTBEAT,
            0,
            type(uint256).max
        );
    }

    /* ──────────────────────────── pricing ─────────────────────────────────── */

    function test_price_usdPeggedBorrow_normalizesTo1e18() public {
        // No borrow feed ⇒ USD-pegged: ETH/USD 2000e8 → 2000e18.
        ChainlinkPriceOracle o = _oracle(false);
        assertEq(o.getPrice(), 2000e18);
    }

    function test_price_quotientTwoFeeds() public {
        // ETH/USD ÷ USDC/USD = 2000 / 1 = 2000e18.
        ChainlinkPriceOracle o = _oracle(true);
        assertEq(o.getPrice(), 2000e18);
    }

    function test_price_quotientWithDepeggedBorrow() public {
        // If USDC depegs to $0.98, WETH priced in USDC rises: 2000 / 0.98 ≈ 2040.8e18.
        usdcUsd.setAnswer(0.98e8);
        ChainlinkPriceOracle o = _oracle(true);
        assertApproxEqRel(o.getPrice(), uint256(2000e18) * 1e18 / 0.98e18, 1e12);
    }

    function test_price_handlesDifferentFeedDecimals() public {
        // An 18-decimal collateral feed must still normalize to 1e18.
        MockChainlinkAggregator feed18 = new MockChainlinkAggregator(18, 1500e18, "X / USD");
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(
            AggregatorV3Interface(address(feed18)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            0,
            type(uint256).max
        );
        assertEq(o.getPrice(), 1500e18);
    }

    /* ──────────────────────── fail-closed hardening ───────────────────────── */

    function test_revert_staleCollateralFeed() public {
        ChainlinkPriceOracle o = _oracle(false);
        // Last update is older than the heartbeat.
        ethUsd.setAnswerWithTimestamp(2000e8, block.timestamp - HEARTBEAT - 1);
        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        o.getPrice();
    }

    function test_revert_staleBorrowFeed() public {
        ChainlinkPriceOracle o = _oracle(true);
        usdcUsd.setAnswerWithTimestamp(1e8, block.timestamp - HEARTBEAT - 1);
        vm.expectRevert(ChainlinkPriceOracle.StalePrice.selector);
        o.getPrice();
    }

    function test_freshAtExactHeartbeatBoundaryOk() public {
        ChainlinkPriceOracle o = _oracle(false);
        // Exactly `heartbeat` old is still fresh (strict > comparison).
        ethUsd.setAnswerWithTimestamp(2000e8, block.timestamp - HEARTBEAT);
        assertEq(o.getPrice(), 2000e18);
    }

    function test_revert_zeroAnswer() public {
        ChainlinkPriceOracle o = _oracle(false);
        ethUsd.setAnswer(0);
        vm.expectRevert(ChainlinkPriceOracle.InvalidPrice.selector);
        o.getPrice();
    }

    function test_revert_negativeAnswer() public {
        ChainlinkPriceOracle o = _oracle(false);
        ethUsd.setAnswer(-1);
        vm.expectRevert(ChainlinkPriceOracle.InvalidPrice.selector);
        o.getPrice();
    }

    function test_revert_incompleteRound_zeroUpdatedAt() public {
        ChainlinkPriceOracle o = _oracle(false);
        ethUsd.setRound(1, 2000e8, 0, 0); // updatedAt = 0
        vm.expectRevert(ChainlinkPriceOracle.InvalidPrice.selector);
        o.getPrice();
    }

    function test_revert_zeroRoundId() public {
        ChainlinkPriceOracle o = _oracle(false);
        ethUsd.setRound(0, 2000e8, block.timestamp, block.timestamp); // roundId = 0
        vm.expectRevert(ChainlinkPriceOracle.InvalidPrice.selector);
        o.getPrice();
    }

    function test_revert_priceBelowMinBound() public {
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            1500e18, // minPrice
            type(uint256).max
        );
        ethUsd.setAnswer(1000e8); // 1000e18 < 1500e18
        vm.expectRevert(ChainlinkPriceOracle.PriceOutOfBounds.selector);
        o.getPrice();
    }

    function test_revert_priceAboveMaxBound() public {
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            0,
            3000e18 // maxPrice
        );
        ethUsd.setAnswer(3500e8);
        vm.expectRevert(ChainlinkPriceOracle.PriceOutOfBounds.selector);
        o.getPrice();
    }

    function test_withinBoundsOk() public {
        ChainlinkPriceOracle o = new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            1000e18,
            3000e18
        );
        assertEq(o.getPrice(), 2000e18);
    }

    /* ──────────────────────── constructor guards ──────────────────────────── */

    function test_ctor_revertZeroCollateralFeed() public {
        vm.expectRevert(ChainlinkPriceOracle.ZeroAddress.selector);
        new ChainlinkPriceOracle(
            AggregatorV3Interface(address(0)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            0,
            type(uint256).max
        );
    }

    function test_ctor_revertZeroCollateralHeartbeat() public {
        vm.expectRevert(ChainlinkPriceOracle.ZeroHeartbeat.selector);
        new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)),
            0,
            HEARTBEAT,
            0,
            type(uint256).max
        );
    }

    function test_ctor_revertZeroBorrowHeartbeatWhenFeedSet() public {
        vm.expectRevert(ChainlinkPriceOracle.ZeroHeartbeat.selector);
        new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(usdcUsd)),
            HEARTBEAT,
            0, // borrow heartbeat zero but feed set
            0,
            type(uint256).max
        );
    }

    function test_ctor_revertInvalidBounds() public {
        vm.expectRevert(ChainlinkPriceOracle.InvalidBounds.selector);
        new ChainlinkPriceOracle(
            AggregatorV3Interface(address(ethUsd)),
            AggregatorV3Interface(address(0)),
            HEARTBEAT,
            HEARTBEAT,
            3000e18, // min > max
            1000e18
        );
    }
}
