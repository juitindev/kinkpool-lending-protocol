// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IInterestRateModel
/// @notice Pure, stateless kinked interest-rate curve. All rates are PER-SECOND and
///         1e18-scaled (a return value of 1e18 would mean 100% of principal per second).
/// @dev Kept standalone so the rate logic is independently unit-testable and a reviewer
///      can read the entire curve in one short file. No pool-specific state lives here;
///      the reserve factor is passed in as an argument.
interface IInterestRateModel {
    /// @notice Utilization U = borrows / (cash + borrows), 1e18-scaled. Zero when idle.
    function utilizationRate(uint256 cash, uint256 borrows) external pure returns (uint256);

    /// @notice Per-second borrow rate for the given liquidity state, 1e18-scaled.
    function borrowRatePerSecond(uint256 cash, uint256 borrows) external view returns (uint256);

    /// @notice Per-second supply rate = U * borrowRate * (1 - reserveFactor), 1e18-scaled.
    function supplyRatePerSecond(uint256 cash, uint256 borrows, uint256 reserveFactor)
        external
        view
        returns (uint256);
}
