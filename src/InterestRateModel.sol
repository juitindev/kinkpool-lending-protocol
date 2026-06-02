// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IInterestRateModel} from "./interfaces/IInterestRateModel.sol";

/// @title InterestRateModel — the kinked utilization curve (the protocol's centerpiece)
/// @author KinkPool
/// @notice A pure, immutable, two-slope ("kinked") interest-rate model. Given the pool's
///         cash and outstanding borrows it returns a PER-SECOND borrow rate.
///
/// @dev Why a kink? Utilization `U = borrows / (cash + borrows)` measures how much of the
///      supplied liquidity is currently lent out. Below a target `kink` the borrow rate
///      rises gently (`slope1`) — cheap liquidity, healthy market. Above the kink the
///      rate climbs on a much steeper `slope2` — a deliberate "wall" that makes borrowing
///      expensive precisely when withdrawable liquidity is running low, pushing borrowers
///      to repay and suppliers to deposit, which protects suppliers' ability to withdraw.
///
///      The whole curve:
///
///          rate(U) = baseRate + slope1·min(U, kink)
///                             + slope2·max(U − kink, 0)
///
///      Everything is 1e18-scaled ("WAD"). Rates are stored PER SECOND so the pool's
///      interest accrual is a single multiply by elapsed seconds. The constructor takes
///      human-friendly PER-YEAR (APR) numbers and converts once.
///
///      Stateless and `view`/`pure` only — it holds no balances and has no admin. A
///      reviewer can verify the entire rate behavior from this one file.
contract InterestRateModel is IInterestRateModel {
    /// @notice 1e18 fixed-point scale.
    uint256 public constant WAD = 1e18;

    /// @notice Seconds in a (non-leap) year — the APR → per-second conversion factor.
    uint256 public constant SECONDS_PER_YEAR = 365 days;

    /* ───────────────── immutable curve parameters (per second) ───────────────── */

    /// @notice Per-second borrow rate at 0% utilization (WAD).
    uint256 public immutable baseRatePerSecond;
    /// @notice Per-second slope applied to utilization below the kink (WAD).
    uint256 public immutable slope1PerSecond;
    /// @notice Per-second slope applied to utilization above the kink (WAD). `slope2 ≫ slope1`.
    uint256 public immutable slope2PerSecond;
    /// @notice Utilization at which the curve bends sharply upward (WAD, e.g. 0.8e18 = 80%).
    uint256 public immutable kink;

    /* ──────────── original APR inputs, retained for transparency/getters ──────── */

    /// @notice Per-year base rate as supplied to the constructor (WAD).
    uint256 public immutable baseRatePerYear;
    /// @notice Per-year slope1 as supplied to the constructor (WAD).
    uint256 public immutable slope1PerYear;
    /// @notice Per-year slope2 as supplied to the constructor (WAD).
    uint256 public immutable slope2PerYear;

    error KinkOutOfRange();
    error SlopesInverted();

    /// @param baseRatePerYear_ APR at 0% utilization, WAD (e.g. 0 for 0%).
    /// @param slope1PerYear_   APR slope below the kink, WAD (e.g. 0.04e18 for 4%).
    /// @param slope2PerYear_   APR slope above the kink, WAD (e.g. 0.75e18 for 75%).
    /// @param kink_            Utilization of the bend, WAD in (0, 1e18) (e.g. 0.8e18).
    constructor(
        uint256 baseRatePerYear_,
        uint256 slope1PerYear_,
        uint256 slope2PerYear_,
        uint256 kink_
    ) {
        // A kink at 0 or ≥100% utilization would defeat the two-slope design.
        if (kink_ == 0 || kink_ >= WAD) revert KinkOutOfRange();
        // The whole point of the kink is a steeper regime above it.
        if (slope2PerYear_ < slope1PerYear_) revert SlopesInverted();

        baseRatePerYear = baseRatePerYear_;
        slope1PerYear = slope1PerYear_;
        slope2PerYear = slope2PerYear_;
        kink = kink_;

        baseRatePerSecond = baseRatePerYear_ / SECONDS_PER_YEAR;
        slope1PerSecond = slope1PerYear_ / SECONDS_PER_YEAR;
        slope2PerSecond = slope2PerYear_ / SECONDS_PER_YEAR;
    }

    /// @inheritdoc IInterestRateModel
    function utilizationRate(uint256 cash, uint256 borrows) public pure returns (uint256) {
        if (borrows == 0) return 0;
        // borrows / (cash + borrows). `cash + borrows >= borrows > 0`, so no div-by-zero.
        return (borrows * WAD) / (cash + borrows);
    }

    /// @inheritdoc IInterestRateModel
    function borrowRatePerSecond(uint256 cash, uint256 borrows) public view returns (uint256) {
        uint256 u = utilizationRate(cash, borrows);
        return _borrowRateForUtilization(u);
    }

    /// @inheritdoc IInterestRateModel
    function supplyRatePerSecond(uint256 cash, uint256 borrows, uint256 reserveFactor)
        public
        view
        returns (uint256)
    {
        uint256 u = utilizationRate(cash, borrows);
        uint256 borrowRate = _borrowRateForUtilization(u);
        // Interest paid by borrowers, minus the reserve cut, is shared across suppliers
        // in proportion to utilization:  supplyRate = U · borrowRate · (1 − reserveFactor).
        uint256 rateToSuppliers = (borrowRate * (WAD - reserveFactor)) / WAD;
        return (u * rateToSuppliers) / WAD;
    }

    /// @notice Evaluate the kinked curve directly from a utilization value (WAD).
    /// @dev Exposed for tests/tooling that want to sweep the curve without constructing a
    ///      (cash, borrows) pair.
    function borrowRateForUtilization(uint256 u) external view returns (uint256) {
        return _borrowRateForUtilization(u);
    }

    /// @dev Core piecewise-linear evaluation. Continuous at `U = kink` by construction.
    function _borrowRateForUtilization(uint256 u) internal view returns (uint256) {
        if (u <= kink) {
            // Gentle regime: base + slope1·U.
            return baseRatePerSecond + (slope1PerSecond * u) / WAD;
        }
        // Steep regime: base + slope1·kink (value at the kink) + slope2·(U − kink).
        uint256 rateAtKink = baseRatePerSecond + (slope1PerSecond * kink) / WAD;
        uint256 excessUtil = u - kink;
        return rateAtKink + (slope2PerSecond * excessUtil) / WAD;
    }
}
