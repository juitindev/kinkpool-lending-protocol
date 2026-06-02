# KinkPool — Production Roadmap (`next-steps.md`)

Live roadmap for **Phase 2 — Production Expansion**. Updated continuously. Phase 1 (MVP)
is complete: immutable single-market over-collateralized pool, standalone kinked rate
model, mock oracle, 75 passing tests.

---

## STOPPING CONDITION — "Production-level reached" checklist

Phase 2 is done when every box is checked, `forge build` is clean, and `forge test` is
fully green:

- [x] **P1. Reserves & treasury** — interest reserve slice is tracked as a real protocol
      liability and is withdrawable by a fixed, immutable `reserveRecipient` (treasury).
      No longer stranded cash. Documented trust beneficiary. ✅ Increment 1.
- [x] **P2. Real oracle adapter** — `ChainlinkPriceOracle` implementing `IPriceOracle`,
      with decimal normalization, staleness/heartbeat checks, positive-price and bounds
      validation; fail-closed on bad data. Mock aggregator for tests. ✅ Increment 2.
- [x] **P3. Configurable partial liquidations** — immutable `closeFactor` caps how much of
      a position one liquidation may repay; a protocol liquidation fee is routed to
      reserves; full-close path for dust/bad-debt positions. ✅ Increment 3.
- [x] **P4. Oracle circuit-breaker integration** — risk-sensitive actions (borrow,
      withdraw collateral, liquidate) fail closed when the oracle is stale/invalid
      ✅ (Increment 2); plus the optional, strictly-bounded pause guardian (immutable, may
      be address(0); pauses supply/borrow only, never exits) ✅ Increment 4.
- [x] **P5. Multi-market** — a `MarketFactory` + on-chain registry deploys isolated,
      individually-immutable markets. Creation is **permissionless** (no trust added); the
      `Ownable2Step` owner controls only an **advisory `isCurated` flag** with zero effect
      on market behavior or funds. Isolation documented (no cross-collateral). ✅ Increment 5.
- [x] **P6. Hardening sweep** — full NatSpec on all external/public surfaces, richer
      events, gas/storage optimization (packed slot), and a deeper invariant/fuzz suite
      (7 invariants incl. accounting consistency; liquidation-gate property test). ✅ Inc 6.
- [x] **P7. Docs & deploy** — `README.md` surfaces every trust assumption introduced;
      `architecture.md` reflects the full as-built production design (Parts I & II); deploy
      scripts cover the mock, Chainlink, and factory paths. ✅ Increment 6.

> **PRODUCTION-LEVEL REACHED.** All checklist items P1–P7 are complete; `forge build` is
> clean (via_ir) and `forge test` is fully green (140 tests, 7 stateful invariants over
> 128k calls each). Remaining gaps are the deliberately out-of-scope items documented in
> README "Known limitations" (no cross-margin across isolated markets; 18-decimal-only
> assets; bad debt can persist without an insurance fund; no flash loans / rate-model
> governance / upgradeability — immutable by design).

Each item below maps to one (or more) increments. Increments are small, logged here and in
`architecture.md` before building, tested, and committed individually.

---

## Increment log

### Increment 1 — Reserves & treasury (P1)  ·  STATUS: DONE ✅ (87 tests green)
**Decision.** Stop treating the `reserveFactor` slice of interest as stranded cash. Track
it as `totalReserves` (underlying units) and let a fixed `reserveRecipient` (set once in
the constructor, may be `address(0)` for a no-treasury fully-stranded market) withdraw up
to the liquid, reserved amount via `withdrawReserves`.

**Why production needs it.** A real protocol must be able to fund audits, insurance, and
operations from protocol revenue. Reserves that can never be collected are dead capital.

**New trust assumption.** `reserveRecipient` is a fixed beneficiary that can pull accrued
reserves (and ONLY reserves, capped at `totalReserves` and at liquid `cash`). It cannot
change parameters, pause, or touch supplier/borrower principal. It is immutable — chosen
at deploy and never changeable — so it is a bounded, documented trust seam, not an admin
key over the market. `address(0)` ⇒ reserves remain stranded (MVP behavior preserved).

**Conservation invariant (new).** `cash + totalBorrowAssets == totalSupplyAssets +
totalReserves` (modulo rounding). Reserve rounding remainder is assigned to reserves
(protocol-favorable). Solvency for suppliers (`cash + borrows >= supply`) still holds.

**Scope of change.** `LendingPool` constructor gains a `reserveRecipient` param;
`accrueInterest` increments `totalReserves`; add `withdrawReserves`, `accruedReserves()`
view, events. Update all deploy/test call sites.

**Correctness refinement found during build (kept).** Tracking reserves as a real
liability surfaced a latent rounding leak that the MVP's stranded reserves had masked:
crediting suppliers/reserves from a separately-floored `borrows·growth` could exceed the
*realized* increase in debt value by ~O(totalScaledBorrow/1e18) wei, so once the reserve
buffer is withdrawable the solvency invariant breaks by dust. Fixed by crediting interest
from the **realized borrow-value delta** (recompute debt value after bumping the index;
`interest = borrowsAfter − borrowsBefore`). Both invariants (`solvency`,
`reserveConservation`) now hold EXACTLY over 128k fuzz calls — no tolerance. Added a
`withdrawReserves` action to the invariant handler so the buffer is actively drained during
fuzzing.

### Increment 2 — Chainlink oracle adapter (P2)  ·  STATUS: DONE ✅ (+22 tests, 109 total)
**Decision.** Build `ChainlinkPriceOracle` implementing the existing `IPriceOracle` as a
drop-in for the mock. Quotient pricing (`collateral/USD ÷ borrow/USD`, borrow feed optional
⇒ USD-pegged), decimal normalization to 1e18, and fail-closed hardening: positive-answer,
complete-round, and per-feed `heartbeat` staleness checks, plus an optional immutable
`[minPrice,maxPrice]` band. Adapter is immutable (no owner). On bad data it reverts, so the
pool's price-reading actions (`borrow`/`withdrawCollateral`/`liquidate`/`healthFactor`)
halt while `supply`/`repay` keep working — this also advances P4's circuit-breaker.
**New dependency/trust:** Chainlink feed liveness + correctness + heartbeat tuning
(documented). **Files:** `AggregatorV3Interface`, `ChainlinkPriceOracle`,
`MockChainlinkAggregator`, tests. `LendingPool` untouched.

### Increment 3 — Configurable partial liquidations + liquidation fee (P3)  ·  STATUS: DONE ✅ (+11 tests, 120 total; via_ir enabled)
**Decision.** Immutable `closeFactor` caps each liquidation to `closeFactor·debt`
(`1e18` = MVP full-close); underwater positions (`collateralValue ≤ debt`) bypass the cap
for full close. Immutable `liquidationFee` takes a share of seized collateral into a new
`collateralReserves` (collateral-asset units), withdrawable by the same `reserveRecipient`
via `withdrawCollateralReserves`. Refactor the `LendingPool` constructor to a `Config`
struct (8→10 params; the factory will reuse it). No new trust assumption; all params stay
immutable. Strengthen the collateral-backing invariant to include `collateralReserves`.

### Increment 4 — Bounded pause guardian (P4 remainder)  ·  STATUS: DONE ✅ (+7 tests, 127 total)
**Decision.** Optional immutable `pauseGuardian` (`address(0)` ⇒ none ⇒ fully immutable).
`paused` blocks ONLY `supply`/`borrow`; it NEVER blocks `withdraw`/`withdrawCollateral`/
`repay`/`liquidate`, so the guardian can stop new risk-taking but can never trap funds or
change parameters. The oracle circuit-breaker half of P4 already shipped in Increment 2.
**Trust:** a non-zero guardian can pause the two entry points only. **Files:** LendingPool
(`pauseGuardian`, `paused`, `pause`/`unpause`, `whenNotPaused` on supply/borrow),
ILendingPool events, all Config call sites, pause tests, invariant handler pause action.

### Increment 5 — Multi-market factory + curated registry (P5)  ·  STATUS: DONE ✅ (+10 tests, 137 total)
**Decision.** `MarketFactory` with PERMISSIONLESS `createMarket(Config)` (records markets in
`allMarkets`/`isMarket`, emits `MarketCreated`); `Ownable2Step` owner controls only an
advisory `isCurated[pool]` flag (frontend signal, zero effect on markets/funds). Markets are
isolated and immutable. **Trust:** owner toggles a label only. **Files:** `MarketFactory.sol`
(+ OZ Ownable2Step), factory tests, `DeployFactory.s.sol`. LendingPool unchanged.

### Increment 6 — Hardening sweep (P6/P7)  ·  STATUS: DONE ✅ (140 tests, 7 invariants)
**Delivered.** Gas: packed `lastAccrualTime`(uint40)+`paused`(bool) into one slot. Deeper
invariants: per-actor scaled sums equal stored totals (supply & borrow). Property test:
HF≥1 ⇒ never liquidatable, HF<1 ⇒ always liquidatable (256 fuzz runs). NatSpec, README
repo-layout / Phase-2 summary / remaining-gaps, `.env.example` for all params. No new trust.
