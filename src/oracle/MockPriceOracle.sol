// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title MockPriceOracle
/// @notice Owner-settable price oracle for the MVP.
/// @dev THIS IS THE PROTOCOL'S SINGLE TRUST SEAM. Unlike the immutable `LendingPool`,
///      this contract has an owner who can move the price arbitrarily. It exists only so
///      the over-collateralization / liquidation logic can be demonstrated on a testnet.
///      The production path is to replace it with a Chainlink price-feed adapter that
///      implements the same `IPriceOracle.getPrice()` surface — see README "Trust model".
contract MockPriceOracle is IPriceOracle {
    /// @notice Account allowed to update the price.
    address public owner;

    /// @notice Collateral price in borrow-asset units, 1e18-scaled.
    uint256 private _price;

    event PriceUpdated(uint256 oldPrice, uint256 newPrice);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error ZeroPrice();
    error ZeroAddress();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(uint256 initialPrice) {
        if (initialPrice == 0) revert ZeroPrice();
        owner = msg.sender;
        _price = initialPrice;
        emit OwnershipTransferred(address(0), msg.sender);
        emit PriceUpdated(0, initialPrice);
    }

    /// @inheritdoc IPriceOracle
    function getPrice() external view returns (uint256) {
        return _price;
    }

    /// @notice Update the collateral price (owner only). Must be non-zero.
    function setPrice(uint256 newPrice) external onlyOwner {
        if (newPrice == 0) revert ZeroPrice();
        emit PriceUpdated(_price, newPrice);
        _price = newPrice;
    }

    /// @notice Transfer the oracle owner role.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}
