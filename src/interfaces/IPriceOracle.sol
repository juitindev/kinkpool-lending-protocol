// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IPriceOracle
/// @notice Minimal price oracle interface.
/// @dev `getPrice()` returns the price of one unit (1e18 base units) of the collateral
///      asset denominated in the borrow asset, scaled by 1e18.
///      Example: WETH at $2000 and USDC at $1 (both 18-decimal) => price = 2000e18.
///      The interface is intentionally tiny so a `MockPriceOracle` (MVP) and a
///      Chainlink adapter (production) are drop-in interchangeable.
interface IPriceOracle {
    /// @return price collateral price in borrow-asset units, 1e18-scaled. Never zero.
    function getPrice() external view returns (uint256 price);
}
