# Architecture — Iteration 01

Status: in progress. This note refines the v1 `architecture.md` into the concrete,
as-built design for the first full implementation pass. It is the ARCHITECT step of
iteration 1 per `docs/CLAUDE.md`. Everything below stays inside the MVP cut-line.

## 0. What changed from v1 (and why)

The v1 doc is sound. I am refining a handful of under-specified points so the math is
unambiguous before any Solidity is written:

1. **Supply-index accrual formula.** v1 §5 wrote
   `supplyIndex += supplyIndex * interestFactor * U * (1 - reserveFactor) / 1e36`.
   That conflates two things and is lossy. I replace it with the exact Aave-style
   liquidity-index update:
   ```
   interestAccrued = totalBorrows * borrowRate * dt / 1e18
   supplyInterest  = interestAccrued * (1 - reserveFactor) / 1e18
   supplyIndex    += supplyInterest * 1e18 / totalScaledSupply   // when supply > 0
   borrowIndex    += borrowIndex * (borrowRate * dt) / 1e18
   ```
   This guarantees `Δ(total supply value) == (1 - reserveFactor) · interest paid by
   borrowers`, with the `reserveFactor` slice left in the contract as un-withdrawable
   reserves. No utilization term needed in the index update.

2. **`reserveFactor` lives on the pool, passed into the rate model.** The
   `InterestRateModel` stays a pure curve (base/slope1/kink/slope2). Its
   `supplyRatePerSecond(cash, borrows, reserveFactor)` takes the reserve factor as an
   argument (Compound-style) so the model has zero pool-specific state and is trivially
   unit-testable in isolation.

3. **Rate-model units.** Constructor accepts **per-year** rates (APR, 1e18-scaled) for
   human readability in the deploy script and README ("4% APR below the kink"), and
   stores **per-second** immutables (`apr / SECONDS_PER_YEAR`, `SECONDS_PER_YEAR =
   365 days`). Per-second getters and per-year getters both exposed for transparency.

4. **Decimals simplification (documented).** Both the borrow asset and the collateral
   asset are 18-decimal ERC20s in the MVP, and the oracle price is "borrow-asset units
   per 1e18 collateral units", 1e18-scaled. This removes decimal-normalization noise
   from the health-factor math. A production build would normalize by token decimals;
   noted as future work.

5. **`cash` = `borrowAsset.balanceOf(pool)`.** Standard (Compound `getCashPrior`).
   Interest is virtual (accrues to indices) until repaid, so accrual never moves cash.

## 1. Module map (as-built target)

```
src/
├── InterestRateModel.sol        # pure kinked curve, per-second rates (THE highlight)
├── LendingPool.sol              # core accounting + flows, immutable, no admin
├── interfaces/
│   ├── IInterestRateModel.sol
│   ├── IPriceOracle.sol
│   └── ILendingPool.sol
├── oracle/
│   └── MockPriceOracle.sol      # owner-settable price — the single trust seam
└── mocks/
    └── MockERC20.sol            # 18-dec test token, public mint
```

## 2. InterestRateModel — exact spec

WAD = 1e18. SECONDS_PER_YEAR = 365 days.

```
utilizationRate(cash, borrows):
    if borrows == 0: return 0
    return borrows * WAD / (cash + borrows)

borrowRatePerSecond(cash, borrows):
    U = utilizationRate(cash, borrows)
    if U <= kink:
        return baseRatePerSecond + U * slope1PerSecond / WAD
    else:
        normal = baseRatePerSecond + kink * slope1PerSecond / WAD
        return normal + (U - kink) * slope2PerSecond / WAD

supplyRatePerSecond(cash, borrows, reserveFactor):
    U   = utilizationRate(cash, borrows)
    br  = borrowRatePerSecond(cash, borrows)
    return U * (br * (WAD - reserveFactor) / WAD) / WAD
```

Invariants asserted in tests: monotonic non-decreasing in U; slope steeper above the
kink; `supplyRate <= borrowRate`; continuity at the kink.

## 3. LendingPool — state & math

State (indices 1e18-init):
`borrowAsset, collateralAsset, rateModel, oracle` (all immutable);
`collateralFactor, liquidationBonus, reserveFactor` (immutable, 1e18);
`supplyIndex, borrowIndex, totalScaledSupply, totalScaledBorrow, lastAccrualTime`;
`scaledSupplyOf, scaledBorrowOf, collateralOf` (mappings).

Balance reconstruction:
`supplyBalance(u) = scaledSupplyOf[u] * supplyIndex / WAD`,
`borrowBalance(u) = scaledBorrowOf[u] * borrowIndex / WAD`.

`accrueInterest()` (top of every state-changing fn):
```
dt = now - lastAccrualTime; if dt == 0 return
borrows = totalScaledBorrow * borrowIndex / WAD
cash    = borrowAsset.balanceOf(this)
br      = rateModel.borrowRatePerSecond(cash, borrows)
factor  = br * dt                       // WAD-scaled fractional growth
interest = borrows * factor / WAD
borrowIndex += borrowIndex * factor / WAD
if totalScaledSupply > 0:
    supplyInterest = interest * (WAD - reserveFactor) / WAD
    supplyIndex   += supplyInterest * WAD / totalScaledSupply
lastAccrualTime = now
```

Health factor (WAD-scaled, healthy iff `>= 1e18`; `max` if no debt):
```
debt = borrowBalance(u)
collValue = collateralOf[u] * price / WAD               // price from oracle
HF = collValue * collateralFactor / debt
```

### Rounding — always toward the protocol
| action            | quantity                         | rounding |
|-------------------|----------------------------------|----------|
| supply            | scaled minted = amt·WAD/idxS     | floor    |
| withdraw          | scaled burned = amt·WAD/idxS     | ceil     |
| borrow            | scaled minted = amt·WAD/idxB     | ceil     |
| repay             | scaled burned = amt·WAD/idxB     | floor    |
| liquidate: seize  | coll = repay·bonus/price         | floor    |

Implemented with OZ `Math.mulDiv(.., Rounding.Floor|Ceil)`.

### Flows (all: `accrue → checks → effects → interactions`, `nonReentrant`, `SafeERC20`)
- `supply(amount)` / `withdraw(amount)` / `withdrawMax()`
- `depositCollateral(amount)` / `withdrawCollateral(amount)` (post-check health)
- `borrow(amount)` (require cash, post-check health)
- `repay(amount)` (`type(uint256).max` ⇒ full debt)
- `liquidate(borrower, repayAmount)` (require HF<1, close factor 100%, pay bonus)

Inbound transfers use **balance-delta measurement** (measure actual received) so
fee-on-transfer tokens cannot desync internal accounting; the measured amount is the
effective amount credited.

## 4. Trust seam & security posture
Unchanged from v1 §6/§7: immutable pool, no owner/pause/proxy; `MockPriceOracle` is the
sole owner-controlled component and is flagged MVP-only with the Chainlink path noted;
`nonReentrant` everywhere; CEI ordering; protocol-favorable rounding.

## 5. Build order this iteration
1. interfaces → `MockERC20` → `MockPriceOracle`.
2. `InterestRateModel` + full unit tests (the highlight, finish it clean).
3. `LendingPool` + accrual + supply/withdraw, then collateral/borrow/repay, then liquidate.
4. Scenario + invariant/fuzz tests.
5. `Deploy.s.sol`, README, fold final design back into `architecture.md`.

## 6. Open questions I am resolving myself
- *Withdrawing reserves?* No mechanism — reserves are intentionally stranded in the MVP
  (no treasury). Documented as future work.
- *Self-liquidation / zero-amount calls?* Guarded with explicit reverts and tested.
- *Bad-debt (collateral fully seized, debt remains)?* Allowed to persist; liquidation
  seizes up to available collateral. Noted as a known MVP limitation in the README.
