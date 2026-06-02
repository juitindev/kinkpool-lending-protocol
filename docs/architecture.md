# KinkPool MVP — Architecture (as built)

> **Status: AS-BUILT.** This document started as the v1 specification and has been folded
> forward to match the shipped implementation. Part I below is the MVP (Phase 1); **Part II
> is the production expansion (Phase 2)** and is the current as-built design — read it for
> reserves/treasury, the Chainlink oracle, partial liquidations, the pause guardian, and the
> multi-market factory. The protocol builds with `forge build` (via_ir) and `forge test` is
> green: **140 tests, 7 stateful invariants** (95.8% line / 98.2% function coverage;
> InterestRateModel & MarketFactory 100%).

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

> **As-built:** the model is pure with respect to the curve and holds no pool state. The
> `reserveFactor` lives on the pool and is passed in as an argument to
> `supplyRatePerSecond(cash, borrows, reserveFactor)` (Compound-style), so the rate model
> is trivially unit-testable in isolation. The constructor accepts per-year (APR) values
> for readability and stores per-second immutables (`APR / SECONDS_PER_YEAR`). It rejects a
> kink of 0 or ≥ 100% and inverted slopes (`slope2 < slope1`).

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
borrows  = totalScaledBorrow * borrowIndex / 1e18
rate     = rateModel.borrowRatePerSecond(cash, borrows)
factor   = rate * dt                               // per-second rate * seconds (WAD growth)
interest = borrows * factor / 1e18
borrowIndex += borrowIndex * factor / 1e18
if totalScaledSupply > 0:
    supplyInterest = interest * (1e18 - reserveFactor) / 1e18
    supplyIndex   += supplyInterest * 1e18 / totalScaledSupply
lastAccrualTime = block.timestamp
```

> **As-built (changed from v1):** the v1 supply-index update
> `supplyIndex += supplyIndex * interestFactor * U * (1 - reserveFactor) / 1e36` was
> replaced with the exact Aave-style liquidity-index update above. It guarantees
> `Δ(total supply value) == (1 − reserveFactor) · interest paid by borrowers`, with the
> `reserveFactor` slice left in the contract as un-withdrawable reserves — no utilization
> term needed. View getters mirror this logic (`_previewIndices`) so balances read
> up-to-date without a state-changing call. `cash = borrowAsset.balanceOf(pool)`.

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

> **As-built:** seized collateral is rounded **down** (protocol-favorable). If the
> borrower's collateral cannot cover `repay · bonus` (a severe price crash), the seize is
> capped at the available collateral and the repayment is scaled down to match, so the
> liquidator never overpays for what they receive. Any debt left after collateral is
> exhausted persists as **bad debt** — there is no insurance fund in the MVP; this is
> documented as a known limitation in the README. Inbound token amounts (here and in
> `supply`/`repay`/`depositCollateral`) are measured by **balance delta**, so
> fee-on-transfer tokens cannot desync accounting.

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

> **As-built — decimals:** both assets are assumed 18-decimal, and `getPrice()` returns
> collateral price in borrow-asset units, 1e18-scaled (e.g. WETH at $2000, USDC at $1 ⇒
> `2000e18`). The pool constructor **reverts** if either token's `decimals() != 18`, so the
> documented simplification can never be silently violated on deployment. A production
> build would normalize by each token's decimals; noted as future work.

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

> **As-built — 75 tests, all green:**
> - `InterestRateModel.t.sol` (19): curve at U=0 / below / at / above kink, continuity at
>   the kink, monotonicity, `supplyRate ≤ borrowRate`, reserve-factor effect, constructor
>   guards, plus fuzz (monotonic, supply≤borrow).
> - `LendingPool.t.sol` (32): supply/withdraw/withdrawMax, collateral, borrow/repay,
>   borrow exactly at CF and one-wei-over revert, single-accrual interest growth, two
>   suppliers split interest 1:3, full/partial liquidation with bonus, seize-cap / bad-debt,
>   view-side accrual preview, and every revert path.
> - `GuardsAndMocks.t.sol` (19): all pool constructor guards, the oracle, the mock token.
> - `FeeOnTransfer.t.sol` (1): balance-delta accounting credits net-of-fee amounts.
> - `LendingPool.invariant.t.sol` (4): stateful handler over 3 actors — solvency (no money
>   printed), monotonic non-decreasing indices, collateral fully backed, no-debt ⇒
>   zero borrow assets. ~128k calls per invariant, 0 unexpected reverts.
> Coverage: `InterestRateModel` 100% (lines/branches/funcs); `LendingPool` ~97% lines.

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

---
---

# PART II — Production Expansion (Phase 2)

Phase 1 above is the as-built MVP. Part II is the **append-only** design log for taking
KinkPool to production grade. Each increment is written here BEFORE it is built (per
`CLAUDE.md` Phase 2 logging rule) and mirrored in `docs/next-steps.md`. The MVP design
above is preserved verbatim as history.

## II.0 Production trust model (the honest version)

The MVP's thesis — *the core market is immutable: no admin, no pause, no proxy* — is
**kept** in Phase 2. Production features are added without dissolving it:

- **Each `LendingPool` market stays 100% immutable.** No upgrade slot, no parameter setter,
  no privileged address that can change the rules, seize principal, or halt a live market.
  What is audited is what runs, forever.
- New production capabilities introduce **explicitly-scoped, documented** trust seams, each
  set immutably at deploy and each strictly bounded:
  - `reserveRecipient` (II.1): a fixed beneficiary that may withdraw ONLY accrued reserves.
  - `ChainlinkPriceOracle` (II.2): trust shifts from a mock owner to a Chainlink feed plus a
    configured heartbeat; the adapter's feed address is fixed at deploy.
  - `closeFactor` / liquidation fee (II.3): fixed liquidation parameters, no setter.
  - optional `pauseGuardian` (II.4): opt-in, may be `address(0)`; if set, can ONLY pause
    new risk-taking (borrow / withdraw), never seize funds or change parameters.
  - `MarketFactory` owner (II.5): a permissioned deployer that may only CREATE new isolated
    markets; it has zero power over markets once they exist.
- **Markets are isolated.** No cross-collateral between markets; a bad market cannot drain
  another. Trade-off: no portfolio cross-margin (documented).

Every one of these is surfaced in `README.md` under "Trust model".

## II.1 Increment 1 — Reserves & treasury

**What.** Track the interest reserve slice as a real protocol liability `totalReserves`
(borrow-asset underlying units) instead of leaving it as stranded cash, and let a fixed
`reserveRecipient` withdraw it.

**Why production needs it.** Protocol revenue must be collectable to fund audits,
insurance, and operations; permanently stranded reserves are dead capital.

**Design.**
- `LendingPool` constructor gains `address reserveRecipient` (immutable; may be
  `address(0)` ⇒ reserves stay stranded, exactly the MVP behavior).
- `accrueInterest` now splits interest exactly: `supplyInterest = interest·(1−rf)` (floor)
  to suppliers, and the remainder `interest − supplyInterest` to `totalReserves`. Assigning
  the rounding remainder to reserves is protocol-favorable.
- `withdrawReserves(uint256 amount)`: `onlyReserveRecipient`, `nonReentrant`, accrues first,
  requires `amount ≤ totalReserves` and `amount ≤ cash`, decrements `totalReserves`, and
  `SafeERC20`-transfers out. `type(uint256).max` withdraws the maximum currently liquid.
- View `accruedReserves()` previews reserves after accrual (mirrors `_previewIndices`).
- Events: `ReservesWithdrawn(recipient, amount)`; `AccrueInterest` extended with the
  reserve delta.

**New conservation invariant.** `cash + totalBorrowAssets == totalSupplyAssets +
totalReserves` (modulo rounding). Supplier solvency `cash + borrows ≥ supply` still holds
because `totalReserves ≥ 0`. Reserves are only ever withdrawable up to liquid `cash`, so a
withdrawal can never break supplier redemption beyond what cash already constrains.

**New trust assumption (documented).** `reserveRecipient` can pull accrued reserves and
nothing else; it is immutable and cannot change params, pause, or reach principal. A
`address(0)` recipient means no treasury (stranded reserves).

**As-built correctness refinement.** Making reserves withdrawable removed the buffer that
had masked a latent dust-level rounding leak in the MVP. The MVP credited supplier/reserve
interest from `interest = floor(borrows·growth)`, but the borrow index only bumps by
`floor(bIndex·growth)`; the realized debt-value increase can therefore be a few wei *less*
than the distributed `interest` (the gap scales with `totalScaledBorrow/1e18`). With
reserves stranded this was invisible; once they are withdrawable, solvency breaks by dust.
Fixed by computing interest from the **realized** debt-value delta — bump the index first,
then `interest = totalBorrowAssets() − borrowsBefore` — so suppliers + reserves are never
credited more than borrowers actually owe. The state path (`accrueInterest`) and the view
mirror (`_previewIndices`) use the identical computation. Result: the conservation
identities `cash + borrows ≥ supply` and `cash + borrows ≥ supply + reserves` now hold
EXACTLY (no tolerance) across 128k randomized fuzz calls, including active reserve
withdrawals.

## II.2 Increment 2 — Chainlink price-oracle adapter

**What.** A production `ChainlinkPriceOracle` implementing the existing `IPriceOracle`
(`getPrice() → uint256`, collateral price in borrow-asset units, 1e18-scaled), so it is a
drop-in replacement for `MockPriceOracle` with no change to `LendingPool`.

**Why production needs it.** The mock oracle is owner-settable — the MVP's single trust
seam. Production must price collateral from a decentralized feed and must fail safe when
that feed is unreliable.

**Design.**
- **Quotient pricing for generality.** Price = `collateral/USD ÷ borrow/USD`, each from a
  Chainlink `AggregatorV3Interface` feed, normalized to 1e18. The borrow feed is OPTIONAL:
  `address(0)` ⇒ the borrow asset is treated as USD-pegged (`1e18`), the common case for a
  USD stablecoin borrow asset (documented assumption). This lets one adapter price e.g.
  WETH collateral against a USDC borrow asset using the ETH/USD feed alone.
- **Decimal normalization.** Each feed's `decimals()` is read once (immutable) and the raw
  answer is scaled to 1e18 before the division, which is done at 1e18 precision.
- **Hardening / fail-closed.** Every read of `latestRoundData` is validated:
  `answer > 0` (else `InvalidPrice`), `updatedAt != 0` (complete round), and
  `block.timestamp − updatedAt ≤ heartbeat` (else `StalePrice`), with a per-feed immutable
  `heartbeat`. An optional immutable `[minPrice, maxPrice]` sanity band on the final 1e18
  price rejects obviously-corrupt values (`PriceOutOfBounds`). On ANY failure the adapter
  REVERTS — so `borrow`, `withdrawCollateral`, `liquidate`, and `healthFactor` (all of
  which read the price) fail closed, while `supply`/`repay` (price-independent) keep
  working. This is the oracle circuit-breaker (advances P4 as well).
- **Immutability.** The adapter has no owner and no setters; feed addresses, heartbeats,
  and bounds are all constructor-immutable. Trust shifts entirely to Chainlink.
- **Interfaces & mocks.** A minimal local `AggregatorV3Interface` (in `src/interfaces/`)
  avoids adding a Chainlink package dependency; a `MockChainlinkAggregator` (settable
  answer / updatedAt / decimals / roundId) drives the tests, including stale, zero, and
  out-of-bounds paths.

**New external dependency & trust assumption (documented).** KinkPool now optionally
depends on Chainlink price feeds. The trust assumption is explicit: the configured feeds
are live, correct, and updated within their `heartbeat`; if a feed stalls or returns
non-positive/out-of-bounds data, the market's risk-taking actions halt (fail-closed) until
the feed recovers — a deliberate safety/liveness trade-off. Heartbeats must be tuned per
feed; a too-long heartbeat weakens staleness protection, a too-short one risks false halts.

**Scope of change.** New files only: `src/interfaces/AggregatorV3Interface.sol`,
`src/oracle/ChainlinkPriceOracle.sol`, `src/mocks/MockChainlinkAggregator.sol`, and tests.
`LendingPool` is untouched (consumes `IPriceOracle` already). Deploy script gains an
optional Chainlink wiring path.

## II.3 Increment 3 — Configurable partial liquidations + protocol liquidation fee

**What.** Replace the MVP's fixed 100% close factor with an immutable, configurable
`closeFactor`, and route a protocol `liquidationFee` (a share of seized collateral) to a
new collateral-denominated reserve. Also refactor the `LendingPool` constructor to take a
`Config` struct (it had grown to 8 params and is about to gain 2 more; a struct is clearer
and the Increment-5 factory will reuse it).

**Why production needs it.** A 100% close factor lets a single liquidator seize a whole
position on a momentary dip — bad for borrowers and centralizing for liquidators.
Production lending caps each liquidation to a fraction of the debt (Compound/Aave do ~50%),
which spreads liquidations and softens the borrower penalty. A protocol liquidation fee is
standard real revenue and aligns the protocol with healthy liquidations.

**Design.**
- **`closeFactor` (WAD, (0, 1e18]).** One liquidation may repay at most `closeFactor·debt`.
  `1e18` reproduces the MVP full-close. The requested `repayAmount` is clamped to this cap
  (friendly, no revert).
- **Underwater full-close exception.** When a position is underwater
  (`collateralValue ≤ debt`, i.e. bad-debt territory), the close factor is bypassed and up
  to the full debt may be repaid, so liquidators can clear toxic positions before they rot.
  This uses the price already read in `liquidate`.
- **`liquidationFee` (WAD, [0, 1e18)).** Of the collateral seized at the bonus, the protocol
  keeps `seize·liquidationFee` as `collateralReserves` (collateral-asset units); the
  liquidator nets `seize − protocolCut`. The borrower loses the same total `seize` either
  way — the fee comes out of the liquidator's bonus (Compound's `protocolSeizeShare` model),
  so the bonus must exceed the fee to keep liquidations attractive (a deploy-time concern).
- **`collateralReserves` + `withdrawCollateralReserves`.** Mirror of the borrow-asset
  reserve path, in the collateral asset, withdrawable only by the same immutable
  `reserveRecipient`, capped at `collateralReserves` and the pool's free collateral balance.
- **`Config` struct constructor.** `LendingPool(Config{borrowAsset, collateralAsset,
  rateModel, oracle, collateralFactor, liquidationBonus, reserveFactor, reserveRecipient,
  closeFactor, liquidationFee})`. Same immutability guarantees; just a readable constructor.

**New trust assumption.** None beyond Increment 1's `reserveRecipient` (it now also pulls
collateral reserves). No new admin powers; all params remain immutable.

**New invariant.** Collateral backing strengthened to
`Σ collateralOf + collateralReserves ≤ collateralAsset.balanceOf(pool)`.

**Scope of change.** `LendingPool` (struct ctor, liquidate math, collateral reserves);
`ILendingPool` (events + `withdrawCollateralReserves`/`collateralReserves` surface); all
deploy/test call sites (now build a `Config`); new liquidation tests; invariant handler
gains collateral-reserve withdrawal.

## II.4 Increment 4 — Optional, strictly-bounded pause guardian

**What.** Add an OPTIONAL emergency pause controlled by an immutable `pauseGuardian`
(`address(0)` ⇒ no guardian ⇒ the market is fully immutable exactly as the MVP). The
oracle circuit-breaker (II.2) already covers the "bad data" failure mode; this covers the
"known exploit / governance emergency" mode that an immutable market otherwise cannot.

**Why production needs it (and the honest trade-off).** A purely immutable market cannot
respond to a discovered vulnerability. Most production protocols therefore add a pause.
KinkPool adds one ONLY with a hard bound that preserves the core promise: **the guardian
can stop new risk-taking but can NEVER trap user funds.**

**Design — the bound is the point.**
- `paused` blocks ONLY `supply` and `borrow` (new inflows / new debt).
- It NEVER blocks `withdraw`, `withdrawMax`, `withdrawCollateral`, `repay`, or `liquidate`.
  Users can always exit, repay, and add collateral to save a position; liquidations (already
  oracle-guarded) keep protecting suppliers. So a malicious or compromised guardian can at
  worst freeze new business — it cannot seize, cannot change parameters, and cannot stop you
  from taking your money out.
- `pauseGuardian` is immutable and may be `address(0)` (no guardian → unpausable → fully
  immutable). Functions: `pause()` / `unpause()` (guardian only); `paused` view; events.

**New trust assumption (documented).** If a non-zero `pauseGuardian` is configured, that
address can halt `supply` and `borrow`. Its power is strictly bounded to those two
entry points; it has no other authority. A market that wants the original zero-trust
immutability simply sets `pauseGuardian = address(0)`.

**Scope of change.** `LendingPool` gains `pauseGuardian` (Config field), `paused`,
`pause`/`unpause`, a `whenNotPaused` guard on `supply`/`borrow`; `ILendingPool` events;
all `Config` call sites; pause tests; the invariant handler gains pause/unpause plus an
"exits always work while paused" check.

## II.5 Increment 5 — Multi-market via a permissionless factory + curated registry

**What.** A `MarketFactory` that deploys isolated `LendingPool` markets and tracks them in
an on-chain registry. Each market is fully independent and immutable (its own assets,
oracle, rate model, risk params, guardian, treasury).

**Design decision — refined from the planned note (permissionless, not owner-gated).** The
original plan was an owner-gated `createMarket`. On reflection that adds trust the protocol
does not genuinely require: isolated immutable markets (à la Morpho Blue) are safe to create
permissionlessly because users choose which market to use, and a bad market cannot touch any
other. So:
- **`createMarket(Config)` is PERMISSIONLESS** — anyone can deploy a market; it is recorded
  in `allMarkets` / `isMarket` and a `MarketCreated` event is emitted. No trust added.
- **Curation is advisory only.** An `Ownable2Step` owner can flip an `isCurated[pool]` flag
  (`setCurated`) that is *purely a frontend/endorsement signal*. It has ZERO effect on any
  market's behavior, parameters, or funds. This demonstrates a real access-control layer
  exactly where it is harmless, and nowhere it could harm users.

**Why production needs it.** A protocol is more than one market; production needs a
canonical way to deploy and enumerate markets, and a way for a frontend to distinguish
protocol-endorsed markets from arbitrary ones — without giving anyone power over the
markets themselves.

**New trust assumption (tightly bounded).** The factory owner controls ONLY the advisory
`isCurated` label. It cannot create-gate, alter, pause, or touch any market or funds.
Market isolation is the key safety property: **no cross-collateral between markets; a
malicious or insolvent market cannot drain another.** Trade-off: no portfolio cross-margin.

**Scope of change.** New `src/MarketFactory.sol` (+ OZ `Ownable2Step`); factory tests
(permissionless creation, isolation, curation access control, 2-step ownership);
`script/DeployFactory.s.sol`. `LendingPool` is unchanged (the factory just calls its
`Config` constructor).

## II.6 Increment 6 — Hardening sweep (P6/P7)

**What.** Final production hardening: gas/storage optimization, deeper invariants, a
NatSpec/property-test pass, and bringing all docs to their as-built state.

**Design / changes.**
- **Storage packing (gas).** Reorder mutable storage so `lastAccrualTime` (`uint40`) and
  `paused` (`bool`) share a single slot, saving a cold SSTORE/SLOAD on the accrual + pause
  paths. No behavioral change.
- **Deeper invariants.** Add accounting-consistency invariants that the per-actor scaled
  sums equal the stored totals (`Σ scaledSupplyOf == totalScaledSupply`, likewise borrow),
  proving the global totals never drift from the per-user ledger across all fuzzed actions
  (including pause and reserve withdrawals).
- **Property test.** Fuzz the liquidation gate: a position with `HF ≥ 1` can NEVER be
  liquidated (reverts `PositionHealthy`) and one with `HF < 1` always can — the core safety
  property, asserted over random collateral/debt/price triples.
- **NatSpec / docs.** Ensure every external/public surface carries `@notice`/`@param`/
  `@return`; refresh the README repository layout and the "remaining production gaps"
  section; tick the `next-steps.md` checklist to complete.

**No new trust assumptions.** Pure hardening; no new powers or dependencies.

## II.7 As-built summary (end of Phase 2)

KinkPool is now a production-grade, multi-market over-collateralized lending protocol:

- **Core (`LendingPool`)** — immutable per market: index-based O(1) accrual, supply/withdraw,
  collateral, borrow/repay, partial liquidation with configurable close factor + protocol
  fee, realized-delta interest accounting, protocol-favorable rounding, `nonReentrant` +
  CEI, fee-on-transfer-safe balance-delta transfers.
- **`InterestRateModel`** — the standalone kinked curve (the centerpiece), 100% covered.
- **Oracle** — `IPriceOracle` with a testnet `MockPriceOracle` and a production, fail-closed
  `ChainlinkPriceOracle` (staleness/heartbeat/bounds, decimal-normalized, quotient pricing).
- **Treasury** — interest reserves (borrow asset) + liquidation-fee reserves (collateral),
  withdrawable only by an immutable `reserveRecipient`.
- **Safety** — optional, strictly-bounded `pauseGuardian` (pauses entry only, never exits)
  and the oracle circuit-breaker.
- **Multi-market** — permissionless `MarketFactory` + curated registry; isolated markets.

**Bounded authorities (all immutable, all optional / `address(0)`-disableable):** `oracle`,
`reserveRecipient`, `pauseGuardian`, and the factory's advisory `isCurated` owner. None can
seize principal, change a live market's parameters, or block user exits.

**Verification:** `forge build` clean (via_ir); `forge test` green — 140 tests across
unit / revert / scenario / fuzz, plus 7 stateful invariants (solvency, reserve
conservation, scaled-supply & scaled-borrow consistency, monotonic indices, collateral
backing, no-debt⇒zero-borrow) each over 128k randomized calls with 0 unexpected reverts.

**Remaining gaps (out of scope by design):** isolated markets only (no cross-margin),
18-decimal assets only, bad debt can persist (no insurance fund), no flash loans /
rate-model governance / upgradeability.
