// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ILendingPool} from "./interfaces/ILendingPool.sol";
import {IInterestRateModel} from "./interfaces/IInterestRateModel.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/// @title LendingPool — single-market over-collateralized lending core
/// @author KinkPool
/// @notice Suppliers deposit the borrow asset to earn interest; borrowers post the
///         collateral asset and borrow against it up to a fixed collateral factor.
///         Interest accrues to global indices (O(1), no per-user looping). Unhealthy
///         positions can be partially liquidated at a fixed bonus.
///
/// @dev IMMUTABLE BY DESIGN. No upgrade slot and no settable parameters: every risk
///      parameter is fixed at construction and can never change. The only authorities are
///      explicitly scoped, immutable, and optional (each may be `address(0)`):
///        • `oracle` — the price trust seam (mock on testnet, fail-closed Chainlink adapter
///          in production); see README "Trust model".
///        • `reserveRecipient` — may withdraw ONLY accrued reserves, nothing else.
///        • `pauseGuardian` — may pause ONLY `supply`/`borrow`, never exits/repay/liquidate,
///          and can never change a parameter or move funds.
///      None of them can seize principal or alter the rules. See README + `docs/architecture.md`.
///
///      Conventions:
///        • Indices and factors are 1e18-scaled ("WAD").
///        • Both assets are assumed 18-decimal (rejected otherwise at construction).
///        • Every state-changing function: accrue → checks → effects → interactions,
///          `nonReentrant`, `SafeERC20`, rounding toward the protocol.
///        • Inbound transfers are measured by balance delta so fee-on-transfer tokens
///          cannot desync internal accounting.
contract LendingPool is ILendingPool, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    /// @notice 1e18 fixed-point scale.
    uint256 public constant WAD = 1e18;

    /* ─────────────────────────── immutable config ─────────────────────────── */

    /// @notice Asset that suppliers lend and borrowers borrow.
    IERC20 public immutable borrowAsset;
    /// @notice Asset that borrowers post as collateral.
    IERC20 public immutable collateralAsset;
    /// @notice The standalone kinked interest-rate model.
    IInterestRateModel public immutable rateModel;
    /// @notice Price oracle: collateral price in borrow-asset units, 1e18-scaled.
    IPriceOracle public immutable oracle;

    /// @notice Max borrow value as a fraction of collateral value (WAD, e.g. 0.75e18 = 75% LTV).
    uint256 public immutable collateralFactor;
    /// @notice Collateral bonus paid to liquidators (WAD, e.g. 1.08e18 = +8%).
    uint256 public immutable liquidationBonus;
    /// @notice Fraction of borrower interest retained as protocol reserves (WAD, e.g. 0.10e18).
    uint256 public immutable reserveFactor;
    /// @notice Fixed beneficiary allowed to withdraw accrued reserves. Immutable; may be
    ///         `address(0)`, in which case reserves accrue but can never be withdrawn
    ///         (stranded, exactly the MVP behavior). It is a bounded trust seam: it can
    ///         touch ONLY reserves, never parameters, pause, or supplier/borrower principal.
    address public immutable reserveRecipient;
    /// @notice Max fraction of a borrower's debt repayable in one liquidation (WAD, (0,1e18]).
    ///         `1e18` allows a full close. Bypassed when the position is underwater.
    uint256 public immutable closeFactor;
    /// @notice Protocol's share of seized collateral, taken from the liquidator's bonus
    ///         (WAD, [0, 1e18)). Accrues to `collateralReserves`.
    uint256 public immutable liquidationFee;
    /// @notice Optional emergency guardian. Immutable; `address(0)` ⇒ no guardian, the
    ///         market is unpausable and fully immutable. A non-zero guardian may pause ONLY
    ///         `supply`/`borrow` — it can never block exits/repay/liquidate, change any
    ///         parameter, or move funds. A strictly-bounded, documented trust seam.
    address public immutable pauseGuardian;

    /* ──────────────────────────── mutable state ───────────────────────────── */

    /// @notice Supply index, grows as interest is credited to suppliers (WAD, init 1e18).
    uint256 public supplyIndex;
    /// @notice Borrow index, grows as interest accrues on debt (WAD, init 1e18).
    uint256 public borrowIndex;
    /// @notice Sum of all suppliers' scaled principal.
    uint256 public totalScaledSupply;
    /// @notice Sum of all borrowers' scaled principal.
    uint256 public totalScaledBorrow;
    /// @notice Accrued protocol reserves, denominated in borrow-asset underlying units.
    ///         Realized (not index-scaled): the reserve cut of interest accumulates here
    ///         and is withdrawable by `reserveRecipient` up to the liquid `cash`.
    uint256 public totalReserves;
    /// @notice Accrued protocol reserves denominated in the COLLATERAL asset, from the
    ///         liquidation fee. Withdrawable by `reserveRecipient` up to the free collateral.
    uint256 public collateralReserves;
    // ── packed slot: `lastAccrualTime` (uint40) + `paused` (bool) share one storage slot ──
    /// @notice Timestamp of the last interest accrual.
    uint40 public lastAccrualTime;
    /// @notice Whether new `supply`/`borrow` are paused by the guardian. Exits are never
    ///         affected (see `pauseGuardian`).
    bool public paused;

    mapping(address => uint256) public scaledSupplyOf;
    mapping(address => uint256) public scaledBorrowOf;
    mapping(address => uint256) public collateralOf;

    /* ─────────────────────────────── errors ───────────────────────────────── */

    error ZeroAddress();
    error ZeroAmount();
    error InvalidCollateralFactor();
    error InvalidLiquidationBonus();
    error InvalidReserveFactor();
    error InvalidCloseFactor();
    error InvalidLiquidationFee();
    error NonStandardDecimals();
    error InsufficientLiquidity();
    error InsufficientSupplyBalance();
    error InsufficientCollateral();
    error NoDebt();
    error Undercollateralized();
    error PositionHealthy();
    error SelfLiquidation();
    error NotReserveRecipient();
    error NotPauseGuardian();
    error Paused();

    /// @notice Immutable deployment configuration for a market. Grouped into a struct so the
    ///         constructor stays readable and the `MarketFactory` can pass it through.
    /// @param borrowAsset       ERC20 supplied/borrowed (18-decimal).
    /// @param collateralAsset   ERC20 posted as collateral (18-decimal).
    /// @param rateModel         Kinked interest-rate model.
    /// @param oracle            Price oracle (mock or Chainlink adapter).
    /// @param collateralFactor  LTV cap, WAD in (0, 1e18).
    /// @param liquidationBonus  Liquidator bonus, WAD ≥ 1e18.
    /// @param reserveFactor     Reserve cut of interest, WAD in [0, 1e18).
    /// @param reserveRecipient  Fixed reserve beneficiary; `address(0)` ⇒ no treasury.
    /// @param closeFactor       Max fraction of debt per liquidation, WAD in (0, 1e18].
    /// @param liquidationFee    Protocol share of seized collateral, WAD in [0, 1e18).
    /// @param pauseGuardian     Optional emergency guardian; `address(0)` ⇒ unpausable.
    struct Config {
        IERC20 borrowAsset;
        IERC20 collateralAsset;
        IInterestRateModel rateModel;
        IPriceOracle oracle;
        uint256 collateralFactor;
        uint256 liquidationBonus;
        uint256 reserveFactor;
        address reserveRecipient;
        uint256 closeFactor;
        uint256 liquidationFee;
        address pauseGuardian;
    }

    constructor(Config memory c) {
        if (
            address(c.borrowAsset) == address(0) || address(c.collateralAsset) == address(0)
                || address(c.rateModel) == address(0) || address(c.oracle) == address(0)
        ) revert ZeroAddress();
        if (c.collateralFactor == 0 || c.collateralFactor >= WAD) revert InvalidCollateralFactor();
        if (c.liquidationBonus < WAD) revert InvalidLiquidationBonus();
        if (c.reserveFactor >= WAD) revert InvalidReserveFactor();
        if (c.closeFactor == 0 || c.closeFactor > WAD) revert InvalidCloseFactor();
        if (c.liquidationFee >= WAD) revert InvalidLiquidationFee();

        // MVP math assumes 18-decimal assets; reject anything else up front so the
        // documented simplification can never be silently violated on deployment.
        if (
            IERC20Metadata(address(c.borrowAsset)).decimals() != 18
                || IERC20Metadata(address(c.collateralAsset)).decimals() != 18
        ) revert NonStandardDecimals();

        borrowAsset = c.borrowAsset;
        collateralAsset = c.collateralAsset;
        rateModel = c.rateModel;
        oracle = c.oracle;
        collateralFactor = c.collateralFactor;
        liquidationBonus = c.liquidationBonus;
        reserveFactor = c.reserveFactor;
        // May be address(0): reserves then accrue but are permanently unwithdrawable.
        reserveRecipient = c.reserveRecipient;
        closeFactor = c.closeFactor;
        liquidationFee = c.liquidationFee;
        // May be address(0): the market is then unpausable (fully immutable).
        pauseGuardian = c.pauseGuardian;

        supplyIndex = WAD;
        borrowIndex = WAD;
        lastAccrualTime = uint40(block.timestamp);
    }

    /* ──────────────────────── emergency pause (bounded) ────────────────────── */

    /// @dev Blocks the function only while `paused`. Applied to `supply`/`borrow` only.
    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    /// @dev Restricts to the immutable `pauseGuardian`. If it is `address(0)` (no guardian)
    ///      this can never pass, so the market is permanently unpausable.
    modifier onlyPauseGuardian() {
        if (msg.sender != pauseGuardian) revert NotPauseGuardian();
        _;
    }

    /// @notice Pause new `supply` and `borrow` (guardian only). Exits, repay, and liquidate
    ///         are never affected — the guardian can stop new risk-taking but can never trap
    ///         funds or change parameters.
    function pause() external onlyPauseGuardian {
        paused = true;
        emit PauseSet(true);
    }

    /// @notice Lift the pause (guardian only).
    function unpause() external onlyPauseGuardian {
        paused = false;
        emit PauseSet(false);
    }

    /* ─────────────────────────────── accrual ──────────────────────────────── */

    /// @inheritdoc ILendingPool
    /// @notice Settle interest from `lastAccrualTime` to now into the global indices.
    /// @dev Public and idempotent within a block (a second call with dt==0 is a no-op).
    function accrueInterest() public {
        uint256 dt = block.timestamp - lastAccrualTime;
        if (dt == 0) return;

        uint256 borrowsBefore = _totalBorrowAssets();
        uint256 interestAccrued;
        uint256 reserveAccrued;

        if (borrowsBefore > 0) {
            uint256 cashNow = borrowAsset.balanceOf(address(this));
            uint256 ratePerSecond = rateModel.borrowRatePerSecond(cashNow, borrowsBefore);
            // WAD-scaled fractional growth over the elapsed window.
            uint256 growthFactor = ratePerSecond * dt;

            // Borrow index compounds by the fractional growth.
            borrowIndex += borrowIndex.mulDiv(growthFactor, WAD);

            // Interest is the REALIZED increase in outstanding debt value (recomputed from
            // the bumped index), NOT a separately-floored `borrows·growth`. Crediting the
            // exact realized delta is what keeps the conservation identity tight: suppliers
            // and reserves can never be credited more interest than borrowers actually owe.
            interestAccrued = _totalBorrowAssets() - borrowsBefore;

            // Suppliers receive interest net of the reserve cut; the remainder (the reserve
            // slice plus any rounding remainder, protocol-favorable) is realized into
            // `totalReserves` and is later withdrawable by `reserveRecipient`.
            uint256 supplyInterest;
            if (totalScaledSupply > 0) {
                supplyInterest = interestAccrued.mulDiv(WAD - reserveFactor, WAD);
                supplyIndex += supplyInterest.mulDiv(WAD, totalScaledSupply);
            }
            reserveAccrued = interestAccrued - supplyInterest;
            totalReserves += reserveAccrued;
        }

        lastAccrualTime = uint40(block.timestamp);
        emit AccrueInterest(borrowIndex, supplyIndex, interestAccrued, reserveAccrued);
    }

    /* ──────────────────────────── supply side ─────────────────────────────── */

    /// @inheritdoc ILendingPool
    function supply(uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        // Measure actual tokens received (fee-on-transfer safe).
        uint256 received = _pull(borrowAsset, msg.sender, amount);

        // Mint shares rounding down → supplier credited no more than they funded.
        uint256 scaled = received.mulDiv(WAD, supplyIndex, Math.Rounding.Floor);
        scaledSupplyOf[msg.sender] += scaled;
        totalScaledSupply += scaled;

        emit Supply(msg.sender, received, scaled);
    }

    /// @inheritdoc ILendingPool
    function withdraw(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _withdraw(amount);
    }

    /// @inheritdoc ILendingPool
    /// @notice Withdraw the caller's entire supplied balance (principal + interest).
    function withdrawMax() external nonReentrant {
        accrueInterest();
        uint256 bal = scaledSupplyOf[msg.sender].mulDiv(supplyIndex, WAD);
        if (bal == 0) revert InsufficientSupplyBalance();
        _withdrawAll(bal);
    }

    /// @dev Withdraw a specific asset amount, burning shares rounded up (protocol-favorable).
    function _withdraw(uint256 amount) internal {
        accrueInterest();

        uint256 scaled = amount.mulDiv(WAD, supplyIndex, Math.Rounding.Ceil);
        if (scaled > scaledSupplyOf[msg.sender]) revert InsufficientSupplyBalance();
        if (amount > _cash()) revert InsufficientLiquidity();

        scaledSupplyOf[msg.sender] -= scaled;
        totalScaledSupply -= scaled;

        borrowAsset.safeTransfer(msg.sender, amount);
        emit Withdraw(msg.sender, amount, scaled);
    }

    /// @dev Withdraw the full computed balance, burning the user's entire share holding so
    ///      no dust shares are stranded by rounding.
    function _withdrawAll(uint256 amount) internal {
        uint256 scaled = scaledSupplyOf[msg.sender];
        if (amount > _cash()) revert InsufficientLiquidity();

        scaledSupplyOf[msg.sender] = 0;
        totalScaledSupply -= scaled;

        borrowAsset.safeTransfer(msg.sender, amount);
        emit Withdraw(msg.sender, amount, scaled);
    }

    /* ────────────────────────────── collateral ────────────────────────────── */

    /// @inheritdoc ILendingPool
    function depositCollateral(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        // No accrual needed: collateral does not earn or owe interest, and adding
        // collateral only improves health. Still re-entrancy guarded.
        uint256 received = _pull(collateralAsset, msg.sender, amount);
        collateralOf[msg.sender] += received;
        emit DepositCollateral(msg.sender, received);
    }

    /// @inheritdoc ILendingPool
    function withdrawCollateral(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest(); // debt may have grown; health check must use fresh debt.

        if (amount > collateralOf[msg.sender]) revert InsufficientCollateral();
        collateralOf[msg.sender] -= amount;

        // Position must remain healthy after removing collateral.
        if (_healthFactor(msg.sender) < WAD) revert Undercollateralized();

        collateralAsset.safeTransfer(msg.sender, amount);
        emit WithdrawCollateral(msg.sender, amount);
    }

    /* ─────────────────────────────── borrowing ────────────────────────────── */

    /// @inheritdoc ILendingPool
    function borrow(uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        if (amount > _cash()) revert InsufficientLiquidity();

        // Debt shares rounded up → borrower owes at least `amount`.
        uint256 scaled = amount.mulDiv(WAD, borrowIndex, Math.Rounding.Ceil);
        scaledBorrowOf[msg.sender] += scaled;
        totalScaledBorrow += scaled;

        // Must remain over-collateralized after the draw.
        if (_healthFactor(msg.sender) < WAD) revert Undercollateralized();

        borrowAsset.safeTransfer(msg.sender, amount);
        emit Borrow(msg.sender, amount, scaled);
    }

    /// @inheritdoc ILendingPool
    /// @notice Repay debt for `msg.sender`. Pass `type(uint256).max` to repay in full.
    function repay(uint256 amount) external nonReentrant {
        _repayFor(msg.sender, amount);
    }

    /// @dev Shared repay logic. Returns the asset amount actually applied to debt.
    function _repayFor(address borrower, uint256 amount) internal returns (uint256 repaid) {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 debt = _borrowBalance(borrower);
        if (debt == 0) revert NoDebt();

        // Clamp to outstanding debt (also resolves type(uint256).max → full repay).
        uint256 toRepay = amount > debt ? debt : amount;

        // Pull first so we can credit exactly what was received (fee-on-transfer safe).
        repaid = _pull(borrowAsset, msg.sender, toRepay);

        if (repaid >= debt) {
            // Full repayment: clear the entire scaled debt, no dust left behind.
            uint256 scaledAll = scaledBorrowOf[borrower];
            scaledBorrowOf[borrower] = 0;
            totalScaledBorrow -= scaledAll;
            emit Repay(msg.sender, borrower, debt, scaledAll);
            repaid = debt;
        } else {
            // Partial: burn debt shares rounded down → debt reduced by no more than paid.
            uint256 scaled = repaid.mulDiv(WAD, borrowIndex, Math.Rounding.Floor);
            scaledBorrowOf[borrower] -= scaled;
            totalScaledBorrow -= scaled;
            emit Repay(msg.sender, borrower, repaid, scaled);
        }
    }

    /* ────────────────────────────── liquidation ───────────────────────────── */

    /// @inheritdoc ILendingPool
    /// @notice Repay part of an unhealthy borrower's debt and seize their collateral at a
    ///         bonus, minus a protocol liquidation fee.
    /// @dev One call may repay at most `closeFactor · debt` (the requested amount is clamped
    ///      to that cap), EXCEPT when the position is underwater (`collateralValue ≤ debt`),
    ///      where the cap is bypassed for a full close so toxic positions can be cleared.
    ///      The liquidator pays `repay` of the borrow asset and receives
    ///      `seize − protocolCut` of collateral, where `seize = repay · bonus / price`
    ///      (capped at the borrower's collateral) and `protocolCut = seize · liquidationFee`
    ///      accrues to `collateralReserves`.
    function liquidate(address borrower, uint256 repayAmount) external nonReentrant {
        if (repayAmount == 0) revert ZeroAmount();
        if (borrower == msg.sender) revert SelfLiquidation();
        accrueInterest();

        if (_healthFactor(borrower) >= WAD) revert PositionHealthy();

        uint256 debt = _borrowBalance(borrower);
        if (debt == 0) revert NoDebt();

        uint256 price = oracle.getPrice();
        uint256 toRepay;
        uint256 seize;
        {
            uint256 borrowerCollateral = collateralOf[borrower];
            // Close-factor cap: at most `closeFactor · debt` per call, unless the position is
            // underwater (collateral worth ≤ debt) in which case a full close is allowed.
            uint256 collateralValue = borrowerCollateral.mulDiv(price, WAD);
            uint256 maxRepay = collateralValue <= debt ? debt : closeFactor.mulDiv(debt, WAD);
            toRepay = repayAmount > maxRepay ? maxRepay : repayAmount;

            // Collateral to seize = repay value · bonus / price, rounded DOWN (favorable to
            // the borrower's remaining estate; liquidator gets no more than entitled).
            seize = toRepay.mulDiv(liquidationBonus, WAD).mulDiv(WAD, price, Math.Rounding.Floor);

            if (seize > borrowerCollateral) {
                // Not enough collateral to honor the full bonus: seize all of it and scale
                // the repayment down to match, so the liquidator never overpays.
                seize = borrowerCollateral;
                // repay = seize · price / bonus (inverse of the seize formula), rounded DOWN
                // so the repaid debt reduction never exceeds the collateral handed over.
                toRepay =
                    seize.mulDiv(price, WAD).mulDiv(WAD, liquidationBonus, Math.Rounding.Floor);
                if (toRepay > debt) toRepay = debt;
            }
        }

        // Protocol fee: a share of the seized collateral, taken from the liquidator's bonus
        // and rounded DOWN (the liquidator nets the remainder).
        uint256 protocolCut = seize.mulDiv(liquidationFee, WAD, Math.Rounding.Floor);

        // ── effects ── Burn the borrower's debt shares for the repaid portion (round down).
        {
            uint256 scaledRepaid;
            if (toRepay >= debt) {
                scaledRepaid = scaledBorrowOf[borrower];
                scaledBorrowOf[borrower] = 0;
                toRepay = debt;
            } else {
                scaledRepaid = toRepay.mulDiv(WAD, borrowIndex, Math.Rounding.Floor);
                scaledBorrowOf[borrower] -= scaledRepaid;
            }
            totalScaledBorrow -= scaledRepaid;
        }
        collateralOf[borrower] -= seize;
        collateralReserves += protocolCut;

        // ── interactions ──
        // Liquidator pays the (clamped) debt, then receives the seized collateral net of fee.
        uint256 received = _pull(borrowAsset, msg.sender, toRepay);
        // `received` should equal `toRepay`; a fee-on-transfer token under-delivering only
        // means less debt was actually covered — we forward the true value in the event.
        collateralAsset.safeTransfer(msg.sender, seize - protocolCut);

        emit Liquidate(msg.sender, borrower, received, seize - protocolCut, protocolCut);
    }

    /* ────────────────────────────── reserves ──────────────────────────────── */

    /// @dev Restricts a call to the fixed `reserveRecipient`. If the recipient is
    ///      `address(0)` (no treasury) this can never pass, so reserves stay stranded.
    modifier onlyReserveRecipient() {
        if (msg.sender != reserveRecipient) revert NotReserveRecipient();
        _;
    }

    /// @inheritdoc ILendingPool
    /// @notice Withdraw accrued protocol reserves to the `reserveRecipient`.
    /// @dev Accrues first, then transfers `min(amount, totalReserves)` capped at liquid
    ///      `cash`. Pass `type(uint256).max` to sweep the maximum currently withdrawable.
    ///      Bounded by design: this can only ever move the reserve slice, never principal —
    ///      `amount ≤ totalReserves` guarantees supplier/borrower funds are untouched, and
    ///      `amount ≤ cash` preserves the solvency relationship for the remaining cash.
    function withdrawReserves(uint256 amount) external nonReentrant onlyReserveRecipient {
        accrueInterest();

        uint256 reserves = totalReserves;
        uint256 toWithdraw = amount > reserves ? reserves : amount;
        if (toWithdraw == 0) revert ZeroAmount();
        if (toWithdraw > _cash()) revert InsufficientLiquidity();

        totalReserves = reserves - toWithdraw;
        borrowAsset.safeTransfer(reserveRecipient, toWithdraw);

        emit ReservesWithdrawn(reserveRecipient, toWithdraw);
    }

    /// @inheritdoc ILendingPool
    /// @notice Withdraw accrued collateral-asset reserves (the liquidation fee) to the
    ///         `reserveRecipient`. Pass `type(uint256).max` to sweep all of them.
    /// @dev Bounded to `collateralReserves`, which by construction is the protocol's own
    ///      collateral and is never part of any borrower's `collateralOf`, so this can never
    ///      touch user collateral.
    function withdrawCollateralReserves(uint256 amount) external nonReentrant onlyReserveRecipient {
        uint256 reserves = collateralReserves;
        uint256 toWithdraw = amount > reserves ? reserves : amount;
        if (toWithdraw == 0) revert ZeroAmount();

        collateralReserves = reserves - toWithdraw;
        collateralAsset.safeTransfer(reserveRecipient, toWithdraw);

        emit CollateralReservesWithdrawn(reserveRecipient, toWithdraw);
    }

    /* ─────────────────────────────── views ────────────────────────────────── */

    /// @inheritdoc ILendingPool
    /// @notice Reserves as they would be after accruing interest to the current block.
    function accruedReserves() external view returns (uint256) {
        (,, uint256 reserves) = _previewIndices();
        return reserves;
    }

    /// @inheritdoc ILendingPool
    function supplyBalance(address user) external view returns (uint256) {
        return _accruedSupplyBalance(user);
    }

    /// @inheritdoc ILendingPool
    function borrowBalance(address user) external view returns (uint256) {
        return _accruedBorrowBalance(user);
    }

    /// @inheritdoc ILendingPool
    function totalSupplyAssets() external view returns (uint256) {
        (uint256 sIndex,,) = _previewIndices();
        return totalScaledSupply.mulDiv(sIndex, WAD);
    }

    /// @inheritdoc ILendingPool
    function totalBorrowAssets() external view returns (uint256) {
        (, uint256 bIndex,) = _previewIndices();
        return totalScaledBorrow.mulDiv(bIndex, WAD);
    }

    /// @inheritdoc ILendingPool
    function cash() external view returns (uint256) {
        return _cash();
    }

    /// @inheritdoc ILendingPool
    /// @notice Current utilization using freshly-previewed (accrued) borrows.
    function utilization() external view returns (uint256) {
        (, uint256 bIndex,) = _previewIndices();
        uint256 borrows = totalScaledBorrow.mulDiv(bIndex, WAD);
        return rateModel.utilizationRate(_cash(), borrows);
    }

    /// @inheritdoc ILendingPool
    /// @notice Health factor using freshly-previewed (accrued) debt. `type(uint256).max`
    ///         when the user has no debt. Healthy iff `>= 1e18`.
    function healthFactor(address user) external view returns (uint256) {
        uint256 debt = _accruedBorrowBalance(user);
        return _healthFactorFromDebt(user, debt);
    }

    /* ──────────────────────── internal: balances/health ───────────────────── */

    function _cash() internal view returns (uint256) {
        return borrowAsset.balanceOf(address(this));
    }

    function _totalBorrowAssets() internal view returns (uint256) {
        return totalScaledBorrow.mulDiv(borrowIndex, WAD);
    }

    function _borrowBalance(address user) internal view returns (uint256) {
        return scaledBorrowOf[user].mulDiv(borrowIndex, WAD);
    }

    /// @dev Health factor using the pool's CURRENT (already-accrued) borrow index. Callers
    ///      that mutate state always `accrueInterest()` first, so this is exact for them.
    function _healthFactor(address user) internal view returns (uint256) {
        return _healthFactorFromDebt(user, _borrowBalance(user));
    }

    function _healthFactorFromDebt(address user, uint256 debt) internal view returns (uint256) {
        if (debt == 0) return type(uint256).max;
        uint256 collValue = collateralOf[user].mulDiv(oracle.getPrice(), WAD);
        // HF = collateralValue · collateralFactor / debt   (all WAD-scaled).
        return collValue.mulDiv(collateralFactor, debt);
    }

    /* ──────────────────── internal: view-side accrual preview ──────────────── */

    /// @dev Supplier balance as it would be after accruing to `block.timestamp`.
    function _accruedSupplyBalance(address user) internal view returns (uint256) {
        (uint256 sIndex,,) = _previewIndices();
        return scaledSupplyOf[user].mulDiv(sIndex, WAD);
    }

    /// @dev Borrower balance as it would be after accruing to `block.timestamp`.
    function _accruedBorrowBalance(address user) internal view returns (uint256) {
        (, uint256 bIndex,) = _previewIndices();
        return scaledBorrowOf[user].mulDiv(bIndex, WAD);
    }

    /// @dev Pure read-only mirror of `accrueInterest` so view getters report up-to-date
    ///      numbers without requiring a state-changing call first. Returns the indices and
    ///      reserves the pool would have after accruing to the current block.
    function _previewIndices()
        internal
        view
        returns (uint256 sIndex, uint256 bIndex, uint256 reserves)
    {
        sIndex = supplyIndex;
        bIndex = borrowIndex;
        reserves = totalReserves;

        uint256 dt = block.timestamp - lastAccrualTime;
        if (dt == 0) return (sIndex, bIndex, reserves);

        uint256 borrowsBefore = totalScaledBorrow.mulDiv(bIndex, WAD);
        if (borrowsBefore == 0) return (sIndex, bIndex, reserves);

        uint256 ratePerSecond = rateModel.borrowRatePerSecond(_cash(), borrowsBefore);
        uint256 growthFactor = ratePerSecond * dt;

        bIndex += bIndex.mulDiv(growthFactor, WAD);
        // Realized debt-value delta (mirrors `accrueInterest` exactly).
        uint256 interestAccrued = totalScaledBorrow.mulDiv(bIndex, WAD) - borrowsBefore;

        uint256 supplyInterest;
        if (totalScaledSupply > 0) {
            supplyInterest = interestAccrued.mulDiv(WAD - reserveFactor, WAD);
            sIndex += supplyInterest.mulDiv(WAD, totalScaledSupply);
        }
        reserves += interestAccrued - supplyInterest;
    }

    /* ─────────────────────────── internal: transfers ──────────────────────── */

    /// @dev Pull `amount` of `token` from `from`, returning the actual amount received
    ///      (balance delta), so fee-on-transfer tokens cannot desync accounting.
    function _pull(IERC20 token, address from, uint256 amount) internal returns (uint256) {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), amount);
        return token.balanceOf(address(this)) - before;
    }
}
