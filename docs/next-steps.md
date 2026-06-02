# KinkPool — Production Roadmap (`next-steps.md`)

Live roadmap for **Phase 2 — Production Expansion**. Updated continuously. Phase 1 (MVP)
is complete: immutable single-market over-collateralized pool, standalone kinked rate
model, mock oracle, 75 passing tests.

---

## STOPPING CONDITION — "Production-level reached" checklist

Phase 2 is done when every box is checked, `forge build` is clean, and `forge test` is
fully green:

- [ ] **P1. Reserves & treasury** — interest reserve slice is tracked as a real protocol
      liability and is withdrawable by a fixed, immutable `reserveRecipient` (treasury).
      No longer stranded cash. Documented trust beneficiary.
- [ ] **P2. Real oracle adapter** — `ChainlinkPriceOracle` implementing `IPriceOracle`,
      with decimal normalization, staleness/heartbeat checks, positive-price and bounds
      validation; fail-closed on bad data. Mock aggregator for tests.
- [ ] **P3. Configurable partial liquidations** — immutable `closeFactor` caps how much of
      a position one liquidation may repay; a protocol liquidation fee is routed to
      reserves; full-close path for dust/bad-debt positions.
- [ ] **P4. Oracle circuit-breaker integration** — risk-sensitive actions (borrow,
      withdraw collateral, liquidate) fail closed when the oracle is stale/invalid;
      optional, opt-in, strictly-bounded pause guardian (set immutably, may be address(0)).
- [ ] **P5. Multi-market** — a permissioned `MarketFactory` + on-chain registry deploys
      isolated, individually-immutable markets. The factory owner can only CREATE markets,
      never alter or pause existing ones. Isolation documented (no cross-collateral).
- [ ] **P6. Hardening sweep** — full NatSpec on all external/public surfaces, richer
      events, gas/storage optimization, and a deeper invariant/fuzz suite covering every
      new feature.
- [ ] **P7. Docs & deploy** — `README.md` surfaces every trust assumption introduced;
      `architecture.md` reflects the full as-built production design; deploy scripts cover
      the Chainlink adapter and the factory path.

Each item below maps to one (or more) increments. Increments are small, logged here and in
`architecture.md` before building, tested, and committed individually.

---

## Increment log

### Increment 1 — Reserves & treasury (P1)  ·  STATUS: IN PROGRESS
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

### Remaining increments (planned)
- **Increment 2 — Chainlink oracle adapter (P2).**
- **Increment 3 — Configurable partial liquidations + liquidation fee (P3).**
- **Increment 4 — Oracle circuit-breaker + bounded pause guardian (P4).**
- **Increment 5 — Multi-market factory + registry (P5).**
- **Increment 6 — Hardening: NatSpec, gas, events, deeper invariants, docs/deploy (P6/P7).**
