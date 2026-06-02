// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title MockERC20
/// @notice Plain 18-decimal ERC20 test token with public mint, standing in for assets
///         like USDC / WETH on a testnet. MVP/test only — never deploy to mainnet.
contract MockERC20 is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory name_, string memory symbol_, uint8 decimals_)
        ERC20(name_, symbol_)
    {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @notice Mint freely — this is a faucet token for demos and tests.
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice Burn freely (useful for test setups).
    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}
