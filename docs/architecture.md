# Lending Pool MVP — Architecture

A minimal, single-market over-collateralized lending protocol in Solidity.
Portfolio-grade skeleton: clean separation of concerns, index-based interest
accrual, a standalone kinked interest-rate model, and an immutable core with
**no admin keys and no upgrade proxy** (a deliberate trust statement — see §7).

> Domain note: the interest-rate model (§4) is the centerpiece. The utilization
> curve and its kink point come directly from CeFi lending-automation experience,
> where rate behavior in the high-utilization regime is the thing that actually
> matters operationally.

---

## 1. Scope (what this MVP does / does not do)

**In scope**
- One borrowable asset (e.g. a mock USDC, `ERC20`).
- One collateral asset (e.g. a mock WETH, `ERC20`).
- Suppliers deposit the borrowable asset and earn interest.
- Borrowers post collateral and borrow up to a fixed collateral factor (LTV).
- Utilization-based **kinked** interest-rate model.
- Liquidation of unhealthy positions at a fixed discount (close factor = 100% for MVP).
- Index-based interest accrual (no per-block looping over users).

**Explicitly out of scope (MVP cut-line)**
- Multiple markets / multi-asset collateral baskets.
- Flash loans.
- Governance, fee switch, reserve factor going to a treasury (a reserve factor
  *parameter* exists but is set at deploy time and immutable).
- Real on-chain price oracle — a mock oracle is used (§6, this is the trust seam).
- Upgradeability — intentionally omitted (§7).

---

## 2. Contract layout

```
src/
├── LendingPool.sol          # core: supply/withdraw/borrow/repay/liquidate + accrual
├── InterestRateModel.sol    # the highlight: utilization -> borrow rate (kinked)
├── interfaces/
│   ├── ILendingPool.sol
│   ├── IInterestRateModel.sol
│   └── IPriceOracle.sol
├── oracle/
│   └── MockPriceOracle.sol  # owner-settable price, MVP only (see §6)
└── mocks/
    └── MockERC20.sol        # test tokens (USDC/WETH stand-ins)

test/                        # Foundry tests (see §8)
script/
└── Deploy.s.sol             # Sepolia deployment
```

Dependencies: `solidity ^0.8.20` (built-in overflow checks), OpenZeppelin
(`IERC20`, `SafeERC20`, `ReentrancyGuard`), Foundry (`forge-std`).

---

## 3. Core state model

Interest accrues to **indices**, not to balances. Each user stores a *scaled*
principal; their current balance is `scaledPrincipal * index`. This is how the
pool charges/pays interest to thousands of users in O(1).

```
LendingPool state
─────────────────
IERC20  borrowAsset                 // the asset suppliers lend / borrowers borrow
IERC20  collateralAsset             // the asset borrowers post
IInterestRateModel rateModel
IPriceOracle oracle

uint256 totalScaledSupply           // sum of supplier scaled principal
uint256 totalScaledBorrow           // sum of borrower scaled principal
uint256 supplyIndex      (1e18)     // grows as interest is paid to suppliers
uint256 borrowIndex      (1e18)     // grows as interest accrues on debt
uint40  lastAccrualTime

// immutable risk params (set in constructor)
uint256 collateralFactor (1e18)     // e.g. 0.75e18 -> 75% LTV
uint256 liquidationBonus (1e18)     // e.g. 1.08e18 -> liquidator gets +8%
uint256 reserveFactor    (1e18)     // e.g. 0.10e18 -> 10% of interest retained

mapping(address => uint256) scaledSupplyOf
mapping(address => uint256) scaledBorrowOf
mapping(address => uint256) collateralOf
```

**Balance reconstruction**
```
supplyBalance(u) = scaledSupplyOf[u] * supplyIndex / 1e18
borrowBalance(u) = scaledBorrowOf[u] * borrowIndex / 1e18
```

---

## 4. Interest-rate model (the highlight) — `InterestRateModel.sol`

Pure, stateless, view-only. Takes pool utilization, returns the per-second
borrow rate. Kept in its own contract so it is independently unit-testable and
so a reviewer can read the rate logic in one short file.

```
utilization U = totalBorrows / (totalBorrows + availableLiquidity)   // 1e18 scaled

if U <= kink:
    borrowRate = baseRate + U * slope1 / 1e18
else:
    borrowRate = baseRate + kink * slope1 / 1e18
               + (U - kink) * slope2 / 1e18      // slope2 >> slope1 : the "wall"

supplyRate = borrowRate * U / 1e18 * (1 - reserveFactor)
```

Parameters (immutable, constructor-set), example values:

| param        | example   | meaning                                        |
|--------------|-----------|------------------------------------------------|
| `baseRate`   | 0% APR    | rate at 0 utilization                          |
| `slope1`     | ~4% APR   | gentle slope below the kink                    |
| `kink`       | 0.80e18   | utilization where the curve bends sharply up   |
| `slope2`     | ~75% APR  | steep slope above the kink (incentivizes repay)|

All APRs are stored as **per-second** rates (`apr / 365 days`) so accrual is a
simple multiply. The kink is the operationally important part: below it, cheap
liquidity; above it, the rate spikes to push utilization back down and protect
withdrawals. This is the model behavior to call out in the README.

> See the interactive curve discussion — the kink is what keeps a lending market
> from running out of withdrawable liquidity under stress.

---

## 5. Core flows

All state-changing flows follow **accrue → checks → effects → interactions**,
guarded by `nonReentrant`, with token transfers via `SafeERC20`.

### accrueInterest() — called at the top of every state-changing fn
```
dt = block.timestamp - lastAccrualTime
if dt == 0: return
rate = rateModel.borrowRate(utilization())
interestFactor = rate * dt                         // per-second rate * seconds
borrowIndex += borrowIndex * interestFactor / 1e18
supplyIndex += supplyIndex * interestFactor * U * (1 - reserveFactor) / 1e36
lastAccrualTime = block.timestamp
```

### supply(amount) / withdraw(amount)
- supply: pull tokens, `scaledSupplyOf[u] += amount * 1e18 / supplyIndex`.
- withdraw: require pool has free liquidity (`cash >= amount`), burn scaled
  shares, push tokens.

### depositCollateral(amount) / withdrawCollateral(amount)
- withdraw requires the position stays healthy afterwards (§ health factor).

### borrow(amount)
```
accrueInterest()
require(cash >= amount)                             // liquidity exists
scaledBorrowOf[u] += amount * 1e18 / borrowIndex
require(healthFactor(u) >= 1e18)                    // still over-collateralized
transfer borrowAsset -> u
```

### repay(amount)
- Pull tokens, reduce scaled debt. `repay(type(uint256).max)` repays full debt.

### liquidate(borrower, repayAmount)
```
accrueInterest()
require(healthFactor(borrower) < 1e18)              // only unhealthy positions
repay borrower debt by repayAmount (liquidator pays)
seize = repayAmount * price * liquidationBonus      // collateral handed to liquidator
transfer collateral -> liquidator
```
MVP simplification: close factor = 100% (whole position liquidatable at once),
single collateral asset, no liquidation queue.

---

## 6. Pricing & the trust seam — `IPriceOracle` / `MockPriceOracle`

Health checks need the collateral price in terms of the borrow asset:

```
healthFactor(u) =
    collateralOf[u] * price * collateralFactor / borrowBalance(u)
```

For the MVP this is a `MockPriceOracle` with an owner-settable price. **This is
the one centralized trust point in the system** — it is called out here on
purpose. Swapping it for a Chainlink price feed is the documented "production
path" and a natural follow-up talking point. The interface is kept minimal
(`getPrice() -> uint256`) precisely so the mock and a Chainlink adapter are
drop-in interchangeable.

---

## 7. Security posture & design choices (README talking points)

- **Immutable, no admin, no proxy.** No `owner`, no `pause`, no upgrade slot on
  the pool itself. Once deployed, the rules cannot change. This is a deliberate
  statement: it is what "the rules truly cannot be changed" actually requires.
  (The mock oracle is the sole exception and is flagged as MVP-only.)
- **Reentrancy:** `nonReentrant` on every external state-changing function +
  strict checks-effects-interactions ordering.
- **Safe transfers:** `SafeERC20` for non-standard ERC20s; balance-delta checks
  to tolerate fee-on-transfer tokens (or explicitly reject them — documented).
- **Rounding:** always round in the protocol's favor (debt rounds up, supply
  withdrawals round down) to prevent dust-draining.
- **No unchecked math** except in audited, commented hot paths.
- **Health check after every state change** that can reduce collateralization.

---

## 8. Test plan (Foundry)

Coverage target: every flow + every revert path + invariant tests.

**Unit**
- InterestRateModel: rate at U=0, just below kink, exactly at kink, above kink;
  monotonicity; supplyRate <= borrowRate.
- Index accrual: borrowIndex/supplyIndex grow correctly over a known dt.
- supply/withdraw/borrow/repay happy paths and reverts.

**Scenario**
- Two suppliers + one borrower: interest splits proportionally to scaled shares.
- Borrow up to exactly the collateral factor; one wei more reverts.
- Price drop pushes health factor < 1; liquidation succeeds and pays the bonus.
- Withdraw blocked when it would make the position unhealthy or drain liquidity.

**Invariant / fuzz**
- `sum(supplyBalances) <= cash + totalBorrows` (no money printed).
- `totalScaledBorrow * borrowIndex` is conserved across accrual.
- A healthy position can never be liquidated; an unhealthy one always can.

---

## 9. Deployment (Sepolia)

1. Deploy `MockERC20` USDC + WETH; mint test balances.
2. Deploy `MockPriceOracle`, set WETH price.
3. Deploy `InterestRateModel` with chosen `baseRate/slope1/kink/slope2`.
4. Deploy `LendingPool` wiring the above + risk params.
5. Verify all contracts on Etherscan (verified source = portfolio signal).
6. Seed a demo: supply USDC, post WETH, borrow, then drop price + liquidate —
   capture this as the demo script / Loom.

---

## 10. Suggested build order (fastest path to a demo)

1. `MockERC20` + `InterestRateModel` + its full unit tests. *(self-contained, fast win)*
2. `LendingPool` state + `accrueInterest` + supply/withdraw. *(suppliers work)*
3. Collateral + borrow/repay + health factor. *(borrowing works)*
4. `MockPriceOracle` + liquidate. *(full loop)*
5. Invariant tests, then `Deploy.s.sol` to Sepolia + Etherscan verify.
6. README with the rate-curve narrative + the immutability design statement.
