// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ILendingPool
/// @notice External surface of the single-market over-collateralized lending pool.
/// @dev See `LendingPool.sol` for the full accounting model. All amounts are in the
///      respective token's base units (18 decimals in this MVP). Indices and factors
///      are 1e18-scaled.
interface ILendingPool {
    /* ───────────────────────────── Events ───────────────────────────── */
    event Supply(address indexed user, uint256 amount, uint256 scaledAmount);
    event Withdraw(address indexed user, uint256 amount, uint256 scaledAmount);
    event DepositCollateral(address indexed user, uint256 amount);
    event WithdrawCollateral(address indexed user, uint256 amount);
    event Borrow(address indexed user, uint256 amount, uint256 scaledAmount);
    event Repay(
        address indexed payer, address indexed borrower, uint256 amount, uint256 scaledAmount
    );
    event Liquidate(
        address indexed liquidator,
        address indexed borrower,
        uint256 repaidAmount,
        uint256 seizedCollateral,
        uint256 protocolFee
    );
    event AccrueInterest(
        uint256 borrowIndex, uint256 supplyIndex, uint256 interestAccrued, uint256 reserveAccrued
    );
    event ReservesWithdrawn(address indexed recipient, uint256 amount);
    event CollateralReservesWithdrawn(address indexed recipient, uint256 amount);
    event PauseSet(bool paused);

    /* ─────────────────────────── Mutations ──────────────────────────── */
    function supply(uint256 amount) external;
    function withdraw(uint256 amount) external;
    function withdrawMax() external;
    function depositCollateral(uint256 amount) external;
    function withdrawCollateral(uint256 amount) external;
    function borrow(uint256 amount) external;
    function repay(uint256 amount) external;
    function liquidate(address borrower, uint256 repayAmount) external;
    function accrueInterest() external;
    function withdrawReserves(uint256 amount) external;
    function withdrawCollateralReserves(uint256 amount) external;
    function pause() external;
    function unpause() external;

    /* ───────────────────────────── Views ────────────────────────────── */
    function supplyBalance(address user) external view returns (uint256);
    function borrowBalance(address user) external view returns (uint256);
    function totalSupplyAssets() external view returns (uint256);
    function totalBorrowAssets() external view returns (uint256);
    function cash() external view returns (uint256);
    function utilization() external view returns (uint256);
    function healthFactor(address user) external view returns (uint256);
    function accruedReserves() external view returns (uint256);
}
