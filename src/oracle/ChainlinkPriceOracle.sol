// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IPriceOracle} from "../interfaces/IPriceOracle.sol";
import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";

/// @title ChainlinkPriceOracle — production price adapter behind `IPriceOracle`
/// @author KinkPool
/// @notice Prices the collateral asset in borrow-asset units (1e18-scaled) from Chainlink
///         feeds. A drop-in replacement for `MockPriceOracle`: `LendingPool` consumes only
///         `IPriceOracle.getPrice()` and is unaware of the source.
///
/// @dev Quotient pricing for generality:
///
///          price = (collateralUSD / borrowUSD) · 1e18
///
///      where each `*USD` comes from a Chainlink feed normalized to 1e18. The borrow feed
///      is OPTIONAL — if `address(0)`, the borrow asset is treated as USD-pegged (`1e18`),
///      the common case for a USD-stablecoin borrow asset. One adapter can thus price WETH
///      collateral against a USDC borrow asset using the ETH/USD feed alone.
///
///      FAIL-CLOSED. Every feed read is validated (positive answer, complete round, fresh
///      within `heartbeat`) and the final price is checked against an optional
///      `[minPrice, maxPrice]` band. ANY failure REVERTS, which makes the pool's
///      price-reading actions (`borrow`, `withdrawCollateral`, `liquidate`, `healthFactor`)
///      halt while price-independent actions (`supply`, `repay`) keep working. This is the
///      oracle circuit-breaker.
///
///      IMMUTABLE. No owner, no setters: feeds, decimals, heartbeats, and bounds are all
///      fixed at construction. Trust shifts entirely to Chainlink and the configured
///      heartbeats — see README "Trust model".
contract ChainlinkPriceOracle is IPriceOracle {
    uint256 public constant WAD = 1e18;

    /// @notice Collateral/USD feed.
    AggregatorV3Interface public immutable collateralFeed;
    /// @notice Borrow/USD feed; `address(0)` ⇒ borrow asset assumed USD-pegged (1e18).
    AggregatorV3Interface public immutable borrowFeed;

    /// @notice Max age (seconds) for the collateral feed before it is considered stale.
    uint256 public immutable collateralHeartbeat;
    /// @notice Max age (seconds) for the borrow feed before it is considered stale.
    uint256 public immutable borrowHeartbeat;

    /// @notice 10 ** collateralFeed.decimals(), cached.
    uint256 internal immutable collateralUnit;
    /// @notice 10 ** borrowFeed.decimals(), cached (1 when no borrow feed).
    uint256 internal immutable borrowUnit;

    /// @notice Lower sanity bound on the final 1e18 price (0 ⇒ disabled).
    uint256 public immutable minPrice;
    /// @notice Upper sanity bound on the final 1e18 price (type(uint256).max ⇒ disabled).
    uint256 public immutable maxPrice;

    error ZeroAddress();
    error ZeroHeartbeat();
    error InvalidBounds();
    error InvalidPrice();
    error StalePrice();
    error PriceOutOfBounds();

    /// @param collateralFeed_      Chainlink collateral/USD feed (required).
    /// @param borrowFeed_          Chainlink borrow/USD feed, or `address(0)` for USD-peg.
    /// @param collateralHeartbeat_ Max staleness (s) for the collateral feed (> 0).
    /// @param borrowHeartbeat_     Max staleness (s) for the borrow feed (> 0 if feed set).
    /// @param minPrice_            Lower sanity bound on the 1e18 price (0 ⇒ disabled).
    /// @param maxPrice_            Upper sanity bound on the 1e18 price (max ⇒ disabled).
    constructor(
        AggregatorV3Interface collateralFeed_,
        AggregatorV3Interface borrowFeed_,
        uint256 collateralHeartbeat_,
        uint256 borrowHeartbeat_,
        uint256 minPrice_,
        uint256 maxPrice_
    ) {
        if (address(collateralFeed_) == address(0)) revert ZeroAddress();
        if (collateralHeartbeat_ == 0) revert ZeroHeartbeat();
        if (minPrice_ > maxPrice_) revert InvalidBounds();

        collateralFeed = collateralFeed_;
        collateralHeartbeat = collateralHeartbeat_;
        collateralUnit = 10 ** collateralFeed_.decimals();

        // Resolve borrow-feed config in locals (immutables can't be set inside a branch).
        uint256 bHeartbeat;
        uint256 bUnit = 1; // unused when no borrow feed
        if (address(borrowFeed_) != address(0)) {
            if (borrowHeartbeat_ == 0) revert ZeroHeartbeat();
            bHeartbeat = borrowHeartbeat_;
            bUnit = 10 ** borrowFeed_.decimals();
        }
        borrowFeed = borrowFeed_;
        borrowHeartbeat = bHeartbeat;
        borrowUnit = bUnit;

        minPrice = minPrice_;
        maxPrice = maxPrice_;
    }

    /// @inheritdoc IPriceOracle
    /// @notice Collateral price in borrow-asset units, 1e18-scaled. Reverts (fail-closed)
    ///         if any feed is non-positive, from an incomplete round, stale beyond its
    ///         heartbeat, or the result falls outside the configured bounds.
    function getPrice() external view returns (uint256 price) {
        // Collateral/USD normalized to 1e18.
        uint256 collateralUsd = _readFeed(collateralFeed, collateralHeartbeat, collateralUnit);

        if (address(borrowFeed) == address(0)) {
            // Borrow asset assumed USD-pegged: price = collateralUSD directly.
            price = collateralUsd;
        } else {
            uint256 borrowUsd = _readFeed(borrowFeed, borrowHeartbeat, borrowUnit);
            // price = collateralUSD / borrowUSD, kept at 1e18 precision.
            price = (collateralUsd * WAD) / borrowUsd;
        }

        if (price == 0) revert InvalidPrice();
        if (price < minPrice || price > maxPrice) revert PriceOutOfBounds();
    }

    /// @dev Read a feed, validate it, and normalize the answer to 1e18.
    function _readFeed(AggregatorV3Interface feed, uint256 heartbeat, uint256 unit)
        internal
        view
        returns (uint256)
    {
        (uint80 roundId, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        if (answer <= 0) revert InvalidPrice();
        if (updatedAt == 0 || roundId == 0) revert InvalidPrice();
        if (block.timestamp - updatedAt > heartbeat) revert StalePrice();
        // Normalize feed-decimal answer to 1e18. Cast is safe: `answer > 0` checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return (uint256(answer) * WAD) / unit;
    }
}
