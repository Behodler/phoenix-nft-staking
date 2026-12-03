# BatchNFTMinterMultiToken — Whitelist-Selected Multi-Token Nudge

Status: **implemented** — landed as the sibling contract `src/BatchNFTMinterMultiToken.sol`
(story 022, stages 0-7; reward-token selection moved from a caller-supplied
array to an owner-managed whitelist in story 025). The deployed
`src/BatchNFTMinter.sol` is frozen and unchanged.
Successor: `src/BatchNFTMinterNudgeDiscount.sol` (story 033) — see §9.
Successor to that: `src/BatchNFTMinterNudgeDiscountLockable.sol` (story 036) — see §10.
Supersedes: the owner-set single `nudgePaymentToken` model in
`src/BatchNFTMinter.sol` (which remains deployed and frozen; the new model
lives in `src/BatchNFTMinterMultiToken.sol`), and the story-022
caller-selected `rewardTokens` array (replaced in story 025 — the caller now
supplies only `minRewards`, ordered to match the on-chain whitelist view
`getNudgeTokens()`).

## 1. Motivation

Today the nudge reward is a single ERC20 chosen by the owner
(`nudgePaymentToken`), and a qualifying batcher receives the contract's entire
balance of that one token. Two consequences:

- The owner is a bottleneck on *what* the incentive is. Rotating the reward
  asset is an owner transaction.
- Any other ERC20 that lands on the contract is inert. It can only leave via
  `rescueERC20`.

The new model **keeps the owner in control of eligibility and of the SET of
reward assets, while funding stays permissionless**:

- `nudgeSize` still gates *who* qualifies (batch size >= threshold). Unchanged.
- The owner curates an on-chain whitelist of nudge tokens
  (`setNudgeTokenWhitelist`); the *caller* supplies only a per-token
  `minRewards` floor, ordered to match `getNudgeTokens()`.

So with USDC and WBTC whitelisted and 100 USDC + 10 WBTC sitting on the
contract, a caller reads `getNudgeTokens() == [USDC, WBTC]` and passes
`[100_000000, 1_00000000]`. The contract deals only in raw wei amounts, so
decimals are a UI concern, never a contract concern.

(Story 025 note: story 022 originally let the caller name arbitrary
reward-token addresses per call. That opened a weird-token attack surface on
attacker-chosen addresses and made the payment-token exclusion an
untrusted-input check; the owner-vetted whitelist removes both. Anything odd
that lands on the contract is now simply `rescueERC20` territory. The exclusion
itself no longer exists at all — story 029 removed its runtime half and story
032 its admin-time half; see §4.1.)

### Intended side effects (features, not accidents)

- **Permissionless top-up.** Anyone can seed the batch incentive with any
  whitelisted token by sending it to the contract. No owner action is required
  to fund — only to curate the whitelist.
- **Exogenous reward capture.** If the official UI doesn't surface a
  whitelisted token, a sophisticated user or bot can still enumerate
  `getNudgeTokens()` and the contract's balances and claim them. This is
  deliberate — unclaimed value should not be stranded.

### Why the "honeypot" framing does not apply

The pot is a *nudge*: a subsidy funded by yield derived from protocol-owned
capital, paid to whoever performs the `nudgeSize` qualifying mints. In normal
operation it is a fraction of the cost of those mints.

**That relation is an operating policy, not a construction.** Nothing in the
contract compares the pot to the cost of qualifying — `qualifies`
(`BatchNFTMinterMultiToken.sol:519`) tests `_nudgeSize != 0 && count >= _nudgeSize`
and nothing more. It never reads `paymentAmount`, `price`, `budget` or
`snapshot[i]`; no expression anywhere in the file relates the pot to the cost.
The pot *can* exceed one batch's cost, and if it does, a claimant profits in
isolation. Do not read the paragraph above as a bound the code enforces, and do
not "fix" the code to make it one.

That outcome is accepted and intended. Because the pot is funded from
externally-derived yield rather than from principal or user deposits, an
over-large pot is an **opportunity cost** — that yield could have gone directly
into liquidity growth — not a loss to the protocol. It is treated as a short-run
cost and as marketing spend: a visible profit opportunity attracts users, and
the deficit closes as the lowest-bidding marginal user takes the mint.
`NudgeStreamer` meters release so the market can find a clearing price against
the pot rather than racing a lump sum. *As of 2026-07, owner-reported (an
operating observation, not a repo-verified fact and not a bound): in live
operation the pot has not reached 50% of the qualifying cost before being
claimed.*

**What the contract does guarantee** (story 029, invariant-proven at 128,000
calls): the pot cannot leave through the refund path
(`refund <= budget <= paymentAmount`); a non-qualifying batch takes nothing; and
the minter's allowance is bounded at each mint's exact per-mint price. Those
three are constructions. The pot-versus-cost relation is not.

If someone erroneously over-funds the contract beyond the mint cost and a bot
snipes it, that is still correct behaviour — the error was in the sender, not in
`BatchNFTMinterMultiToken`. The contract makes no promise that arbitrary tokens sent to it
are recoverable, and the docstring must say so plainly.

Note the operational consequence (revised in story 025): for **whitelisted**
tokens, `rescueERC20` is still a race against watching bots — "pause first (or
unwhitelist first), then rescue" is the dependable sequence there. For
**non-whitelisted** tokens the race is gone: they can never be claimed through
`batchMint`, so `rescueERC20` is now the dependable escape hatch for anything
weird or unsupported that lands on the contract.

## 2. Interface change

```solidity
function batchMint(
    uint256 count,
    address recipient,
    uint256 paymentAmount,
    uint256[] calldata minRewards
) external whenNotPaused nonReentrant returns (uint256 totalPaid);

/// Owner-managed nudge-token whitelist (story 025). Hand-rolled enumerable
/// set (address[] + 1-based index mapping, swap-and-pop removal) because OZ
/// EnumerableSet requires solc ^0.8.24 and this repo pins 0.8.20.
function setNudgeTokenWhitelist(address token, bool allowed) external onlyOwner;
function getNudgeTokens() external view returns (address[] memory);
```

Removed (vs the frozen `BatchNFTMinter`):
- storage `address public nudgePaymentToken`
- `setNudgePaymentToken(address)` / `NudgePaymentTokenChanged`
- `error BatchMint__NudgeTokenMatchesPaymentToken` (replaced, see below)
- the scalar `uint256 minReward` parameter

Removed (vs the story-022 caller-selected shape):
- the `address[] calldata rewardTokens` parameter — the payout set is the
  on-chain whitelist, iterated in storage order

Retained unchanged:
- `nudgeSize`, `setNudgeSize`, `NudgeSizeChanged`
- `tokenMinter`, `dispatcherIndex` and their setters
- pauser wiring, `rescueERC20`, `DUST_THRESHOLD` refund threshold

Added:
```solidity
error BatchMint__PaymentBudgetExhausted(uint256 mintIndex, uint256 price, uint256 remaining); // story 029
error BatchMint__ArrayLengthMismatch(uint256 tokensLength, uint256 minsLength);
error BatchMint__RewardBelowMinimum(address token, uint256 minReward, uint256 actualReward);
// story 025 whitelist admin:
error BatchMint__ZeroNudgeToken();
error BatchMint__NudgeTokenAlreadyWhitelisted(address token);
error BatchMint__NudgeTokenNotWhitelisted(address token);

event NudgeTokenWhitelistChanged(address indexed token, bool allowed);
```
`NudgePaid(recipient, token, amount)` is emitted **once per token actually
transferred** (its signature is already per-token, so no ABI change).

`minRewards.length` must equal the FULL whitelist length. **Every entry's
floor is live, including one currently equal to the derived payment token**
(story 029 removed the runtime skip that used to ignore it — see §4.1). Since
story 032 such an entry can be created directly, by whitelisting the derived
payment token in one owner call, as well as by repointing
`tokenMinter`/`dispatcherIndex` under an existing entry; the floor behaves
identically either way. An empty whitelist therefore demands an empty `minRewards` and the
batch is a plain mint loop. `getNudgeTokens()` must be re-fetched immediately
before every call: unwhitelisting uses swap-and-pop, which REORDERS the list.

## 3. Execution order (normative)

The ordering below is the correctness backbone. Do not reorder.

1. Validate `count != 0`, `recipient != address(0)`,
   `minRewards.length == _nudgeTokens.length` (the FULL whitelist).
2. Resolve `tokenMinter`, `dispatcherIndex`, `dispatcher`, and derive
   `paymentToken = dispatcher.primeToken()`.
3. Compute `qualifies = (nudgeSize != 0 && count >= nudgeSize)`.
4. **Pre-loop snapshot pass** over the whitelist, in storage order. **No
   element is skipped** — including one equal to `paymentToken` (story 029,
   §4.1):
   - `snapshot[i] = qualifies ? IERC20(token).balanceOf(address(this)) : 0`;
   - revert `BatchMint__RewardBelowMinimum` if `snapshot[i] < minRewards[i]`.

   Failing the floor here (before the pull) rather than after the loop is a
   pure gas improvement over the current contract; the atomic-rollback
   guarantee is identical either way.

   **This pass MUST stay before step 5.** Because the caller's budget has not
   arrived yet, `paymentToken.balanceOf(address(this))` here is the
   uncontaminated pot, exactly as clean as any other whitelisted token's — and
   the caller's own money can never be paid back to them as a reward.
5. **Pull, and measure what arrived.**
   `before = paymentToken.balanceOf(address(this))`;
   `safeTransferFrom(msg.sender, address(this), paymentAmount)`;
   `budget = min(balanceOf(address(this)) - before, paymentAmount)`.

   The credit is **measured, not quoted**. `paymentAmount` is what the caller
   asked to send, not what the contract received: a fee-on-transfer payment
   token credits less, and a `budget` seeded with the quote refunds more than
   the caller ever contributed — with the difference necessarily coming out of
   `P`. The `min` keeps the measurement one-sided, so a token with a transfer
   callback cannot let a third party's funds land inside this window and be
   credited to `msg.sender`.

   **This is the ONLY place `balanceOf` may inform `budget`, and only as a
   difference across this one transfer.** `P` appears in both readings and
   cancels; `D` has not happened yet. Widen the bracket to span the mint loop
   and the measurement swallows `D`; take a single absolute reading anywhere
   after this point and it is the three-pool conflation of §4.1 again.
6 + 7. **Mint loop with a tracked budget.** Starting from that `budget`, for
   each of `count` iterations: re-read `(, price,,) = configs(dispatcherIndex)`;
   revert `BatchMint__PaymentBudgetExhausted(i, price, budget)` if
   `price > budget`; `forceApprove(minter, price)`; `budget -= price`; `mint`.
   The price is re-read every iteration because the minter charges
   `config.price` and *then* ramps it, so a pre-mint read is exactly what that
   mint will charge. Every `forceApprove` is an ABSOLUTE target, never a delta.
8. `forceApprove(minter, 0)` — absolute and idempotent, so it also zeroes any
   allowance a non-decrementing token left standing after the final mint.
9. **Budget refund**: `available = paymentToken.balanceOf(address(this))`;
   `refund = min(budget, available)`; transfer it to `msg.sender` if it clears
   `DUST_THRESHOLD`; `totalPaid = paymentAmount - refund`. This is a refund of
   the caller's UNSPENT BUDGET, **not** a balance sweep. `available` is now
   **belt-and-braces**: with `budget` measured at step 5 it is non-binding on
   every constructible path, and it is retained only so that an unforeseen
   shortfall degrades into a smaller refund rather than a revert. It can lower
   the refund, never raise it, and is never its source. It is emphatically not
   the fee-on-transfer defence — capping at the balance still lets the refund
   reach past the caller's credit and into `P`; only measuring the credit
   stops that.
10. **Payout pass**: for each `i` with `snapshot[i] != 0`,
    `safeTransfer(recipient, snapshot[i])` and emit `NudgePaid`.

**Steps 9 and 10 were swapped in story 029** (the refund used to be step 10 and
the payout step 9). The refund must precede the payout so that a payout can
never be funded out of a refund that is owed, and vice versa. Two ordering
constraints now hold `batchMint` up — snapshot-before-pull and
refund-before-payout — where there used to be one.

## 4. Invariants and the reasoning behind them

### 4.1 The payment token MAY be a reward token — refund path safe by construction (story 029)

> **Rewritten in story 029.** This section previously asserted a two-part
> "payment-token exclusion": an admin-time revert plus a runtime SKIP in the
> snapshot loop, and it listed "two distinct failures the pair prevents". The
> second of those — *perturbing the snapshot/refund accounting* — was
> **affirmatively false**, and yield-claim-nft submission `ycn19h1` (CONDITIONAL
> High) proved it: skipping the entry kept the payment token out of the
> **payout** but not out of the step-10 **balance sweep**, so the entire nudge
> pot left to any `count = 1` caller who paid one wei. 190 USDC out of a 200
> USDC pot, repeatable on every refill. That claim, and the list containing it,
> are deleted rather than qualified.

**The construct is now permitted, not forbidden. The refund path is safe by
construction; the payout path is governed by the funding policy in §1, not by a
code bound.** The mechanism is a swap of the refund's *source of truth*, plus a
bound on the minter's allowance. Story 029 established exactly those two
properties — `refund <= budget <= paymentAmount`, and the minter's allowance
held at each mint's exact price — and nothing wider. Read "safe by construction"
in this section as scoped to them.

**Why the old design could not be patched by reordering.** `batchMint` already
snapshotted before it pulled, so the *snapshot* was clean. The defect was the
refund: derived from `paymentToken.balanceOf(address(this))`, a single number
that after the mint loop conflates three pools no reordering can separate after
the fact.

| pool | belongs to | size |
|---|---|---|
| `P` — the standing nudge pot | the next qualifying batch | streamer-fed, unbounded |
| `A − C` — unspent caller budget | `msg.sender` | ≤ `paymentAmount` |
| `D` — this batch's own donations | the *next* claimant (§4.2) | per-batch |

Handing back `P + (A − C) + D` as "residual" is the whole bug.

**The two changes.**

1. **Budget tracking (steps 5-7).** `budget` starts at what the step-5 pull
   actually credited — `min(balance delta over that one transfer,
   paymentAmount)` — and is decremented by the authoritative price the minter is
   about to charge. It is the ONLY source of the refund. It never observes the
   pot and never observes this batch's own donations. Measuring the credit
   rather than trusting `paymentAmount` is what makes the pot-integrity claim
   below hold for a fee-on-transfer payment token instead of merely for a
   well-behaved one; the `min` is what stops the same measurement crediting the
   caller with someone else's mid-transfer donation.
2. **Absolute per-mint allowance.** The minter is approved for the EXACT price
   of the single mint it is about to make, re-asserted absolutely every
   iteration, instead of `type(uint256).max` for the whole loop. An under-funded
   batch can no longer top itself up out of the contract's balance; it reverts
   `BatchMint__PaymentBudgetExhausted`.

**Why it holds.** With `P`, `A`, `C`, `D` as above:

| step | payment-token balance |
|---|---|
| after flush + snapshot (`P` captured) | `P` |
| after pull of `A`, crediting `A'` | `P + A'` |
| after loop | `P + A' − C + D` |
| after refund of `A' − C` (step 9) | `P + D` |
| after payout of `P` (step 10, qualifying) | `D` |

`A'` is the **credited** amount, `A' ≤ A`, and `budget = A'`. For an ordinary
ERC20 `A' = A` and the table reads exactly as before. The distinction only
becomes visible for a token that skims its own transfers — and there it is the
whole ballgame, because refunding `A − C` out of a balance holding `A' − C` of
the caller's money takes the difference from `P`.

- **Solvency** — the refund needs `A' − C`; the balance holds
  `P + A' − C + D ≥ A' − C`. Always solvent.
- **Pot integrity** — `refund ≤ budget = A' ≤ A`. The pot can never leave through the
  refund, for any `count`, any `nudgeSize`, any dispatcher index. `totalPaid`
  consequently loses its `paymentAmount > remaining ? … : 0` floor guard:
  `paymentAmount - refund` is unconditionally safe now, and the guard's absence
  is the visible marker that the property holds. **Do not reinstate it.**
- **`ycn19h1` is dead** — `count = 1` does not qualify, so the snapshot is `0`
  and nothing is paid; the refund is `A − C`; the pot is untouched. The one-wei
  call reverts `BatchMint__PaymentBudgetExhausted(0, price, 1)`.
- **Donate-forward survives** — `D` arrives after the snapshot and is not part of
  `budget`, so it stays behind for the next claimant. Unchanged for the payment
  token and for every other whitelisted token.
- **No self-funding** — `A` arrives after the snapshot, so it can never be paid
  back to the caller as a reward.

**Consequences accepted.**

- The **runtime skip is gone.** The payment token is snapshotted, floor-checked
  and paid out like any other whitelisted token. Its `minRewards[i]` floor is
  now **live** instead of silently ignored — a strict improvement.
- The **admin-time revert has been removed** (story 032), per the plan story 029
  recorded for it. Story 029 kept `setNudgeTokenWhitelist` refusing the current
  derived payment token as defence in depth, so the admin surface and the
  runtime surface would change in separate releases; story 032 is that later
  release. `BatchMint__RewardTokenIsPaymentToken` no longer exists. The
  collision is now creatable by a single whitelist call as well as by repointing
  `tokenMinter`/`dispatcherIndex` under an existing entry, and `batchMint` is
  safe under both — nothing in the reasoning above depended on the admin check.
  Whether to build such a whitelist is an operating decision for the owner; it
  is not something the contract expresses an opinion about either way.
- **Gas.** One `configs` staticcall plus one `forceApprove` SSTORE per mint,
  replacing two SSTOREs per batch. Deliberate: this contract is a convenience
  wrapper, not a hot path, and the cost buys token-behaviour independence.
- **Under-quoting front-ends now revert loudly** rather than drawing silently on
  the contract's balance. This is the intended regression, and the reason
  `BatchMint__PaymentBudgetExhausted` carries the mint index, the price and the
  remaining budget.
- **Same-denomination arbitrage is accepted** (owner decision, 2026-07-25). Once
  cost and reward share a denomination, `pot > Σ(nudgeSize mint prices)` is
  arithmetic any bot can do in one `eth_call`. That is intended, but **not**
  because any code bound keeps the pot under the cost — none does (see §1). It
  is accepted because the pot is funded from externally-derived yield rather
  than from principal or user deposits, so a pot that outruns the cost is an
  opportunity cost and deliberate marketing spend, not a value leak; and because
  `NudgeStreamer` meters release, so the market discovers a clearing price
  against the pot instead of racing a lump sum. Making the comparison legible
  does not change the economics.

**Sub-threshold dust.** Payment-token residue below `DUST_THRESHOLD`, and any
third-party donation of payment token, are no longer swept to the next caller.
They are not that caller's budget, so they stay behind as pot — which is the
correct owner for them, and which is what the `DUST_THRESHOLD` floor was
achieving in spirit all along.

**Sub-threshold dust — disclosure.** Two consequences of that rule are worth
stating plainly, because neither is visible from the return value. First, a
sub-threshold refund is dropped **whole**, not trimmed: the `else` arm sets
`totalPaid = paymentAmount`, so the contract reports the caller spent their
entire `paymentAmount` when in fact `paymentAmount - cost` stayed behind. An
integrator reconciling `totalPaid` against an observed balance delta therefore
gets no signal that a forfeiture happened — the two figures simply disagree, by
an amount the caller cannot recover. Second, `DUST_THRESHOLD = 1e6` is a raw-wei
constant, and the NatSpec at the declaration describes it in 18-decimal terms
("~10^-12 of a unit"). On a **6-decimal** prime token — which `NudgeRatchet`'s
constructor *requires* — `1e6` is very nearly one whole token, not dust in that
sense at all. The forfeiture is triaged **won't-fix** (dust shuffling between
the caller and the next claimant is acceptable, and the residue lands with the
pot, which is the right owner); this paragraph is the disclosure half only, and
nothing about the behaviour changes.

**Story 032 — the whitelist add branch no longer derives the payment token.**
Removing the admin-time rejection also removed the `_resolvePaymentPath()` call
that fed it, which had two effects worth stating separately from the safety
argument above.

1. `setNudgeTokenWhitelist(token, true)` accepts the dispatcher's current prime
   token. `BatchMint__RewardTokenIsPaymentToken` is deleted; no other error or
   signature changes.
2. **Deployment ordering changed.** Because the add branch previously derived
   the payment path, it inherited `_resolvePaymentPath`'s reverts, so a token
   could not be whitelisted before **both** `setTokenMinter` and
   `setDispatcherIndex` had been set. That was an accident of where the check
   sat, not a designed invariant. It is gone: whitelist entries may now be added
   in any order relative to the minter/dispatcher configuration, which makes the
   add branch symmetric with the remove branch (which never derived anything, so
   that the owner could always shrink the whitelist while unconfigured).
   **Runbooks that encoded the old ordering as a requirement, or that asserted
   the payment-token rejection as a live tripwire, need revising.**

`batchMint` is byte-for-byte unchanged by story 032 — no change to the snapshot
loop, the budget tracking, the step 9/10 ordering, or `DUST_THRESHOLD`.
`registerStream`'s `isNudgeToken(token)` precondition is also unaffected, so the
**whitelist → registerStream → setNudgeStreamer** ordering remains mandatory.

### 4.2 Snapshot BEFORE the mint loop — LOAD-BEARING, DO NOT "SIMPLIFY"

> **Story 029: the substance of this section is UNCHANGED.** Donate-forward
> works exactly as it always did, and it now works for the payment token too —
> `D` arrives after the snapshot, is not part of `budget`, and is therefore
> neither refunded to the batcher nor paid to `recipient`. The only edits below
> are step renumbering (the payout is step 10, not step 9) and the note that the
> property is pinned for the colliding token as well, by
> `test_OwnDonationsDoNotRefundToBatcher_paymentTokenArm`. Nothing about the
> mechanism, the ordering constraint or the reasoning changed.

Balances are read in step 4 and paid out in step 10. The gap is the mint loop.

The dispatcher donates reward token into this contract on every mint. Reading
balances *before* the loop means the batcher is paid only the **prior
accumulated pot**; the donations generated by their own batch stay behind to
seed the next claimant. This is the "donate forward" mechanic, and it is the
only thing preventing a caller from **funding their own reward within a single
transaction** — a post-loop read would refund a batch's own donations straight
back to the batcher, collapsing the incentive to a no-op round-trip.

This is a trap for future refactors: reading the balance immediately before the
transfer looks obviously cleaner and is silently wrong. The implementation must
carry a comment saying so at both the snapshot site and the payout site, and
the property must be pinned by a dedicated test
(`test_OwnDonationsDoNotRefundToBatcher`) whose failure message names this
section.

### 4.3 Reentrancy guard — retained

Whitelisted nudge tokens are addresses the contract calls twice (`balanceOf`,
`transfer`). Under story 025 they are owner-vetted rather than caller-chosen,
which shrinks the surface from "arbitrary attacker code on every call" to "a
mistakenly whitelisted malicious or compromised token" — but the payout pass
is still an external-code hook, and an owner mistake must fail closed rather
than interleave.

The nested frame would re-snapshot balances the outer frame has already claimed
title to. In the current code shape that happens to fail closed (the outer
`safeTransfer` reverts on insufficient balance), but that is an accident of
ordering and of non-zero minimums, not a designed property.

Keep OpenZeppelin `ReentrancyGuard` (the non-transient variant, matching
`NFTStaker`) with `nonReentrant` on `batchMint`. Cheap, and it removes the
need to reason about the interleaving at all.

`ReentrancyGuardTransient` is present in `lib/immutable/openzeppelin-contracts`
and would cost ~200 gas instead of ~2-3k, but it requires solc >= 0.8.24 with
`evm_version = cancun` and this module is pinned to `0.8.20` in `foundry.toml`.
Not worth bumping the pragma for 2k gas (see §8).

### 4.4 Fee-on-transfer / rebasing tokens — undefended at *delivery*, defended at *custody credit*

There are **two different sites** where a fee-on-transfer token can bite, and the
project answers them differently. Read the line below before citing this section
in either direction; a reader who takes "documented, not defended" as a blanket
policy will mis-read the `collectNudge` measurement as a regression against a
recorded decision, and a reader who takes the credit-site measurement as policy
will "fix" the delivery site that story 022 deliberately left alone.

| Site | What is at stake | Answer |
|---|---|---|
| **Reward delivery** — `BatchNFTMinter*._payRewards`, the `minRewards[i]` floor | The *recipient* receives less than the floor they declared | **Documented, not defended** (below) |
| **Custody credit** — `NudgeStreamer.collectNudge`, and the payment-token pull at `BatchNFTMinterMultiToken.sol:584` | The *contract's own accounting* claims more than it holds | **Defended** — balance-delta, capped at the quoted amount |

The distinction is not squeamishness about cost, it is who bears the error. At
the delivery site the loser is the caller who chose the token, the fee goes to
the token's own sink, and nobody else is affected — so the honest answer is to
say so in NatSpec and let sophisticated callers decide. At the credit site the
loser is a **third party**. `NudgeStreamer` holds one pooled balance per token
across every `(batchMinter, token)` pair while `_accrued`'s cap is per stream,
so an over-credit on one pair lets it consume a sibling pair's backing; the
sibling's `pullPendingStream` then reverts, and because `batchMint` loops
`pullPendingStream` over the entire whitelist in one transaction with no
try/catch, that revert bricks minting for **every** reward token. That is audit
run-21 finding M-01, and it is exactly the "A's token choice costs an unrelated
B" path whose *absence* the earlier `_payRewards` triage rested on. Same token
class, different blast radius, different answer.

The two `balanceOf` calls the delivery-site decision declines to pay are paid
once per *donation* at the credit site, not once per token per *batch*, so the
cost argument below does not transfer either.

#### Reward delivery: documented, not defended

`minRewards[i]` is checked against the **pre-transfer snapshot**, not against
what `recipient` actually receives. For a fee-on-transfer or negatively-rebasing
token the recipient lands below the floor they declared.

Decision: **do not defend against this in code.** Measuring delivered amounts
(balance-delta on `recipient`) costs two extra `balanceOf` calls per token on
every batch to serve an asset class the protocol does not use. Instead:

- state it explicitly in the `batchMint` NatSpec, in the caller's own terms:
  *"`minRewards` is a floor on the contract's pre-transfer balance, not on the
  amount `recipient` receives. For fee-on-transfer or rebasing tokens the
  delivered amount will be lower. Whitelisting such a token is at the owner's
  discretion."*
- the official UI will not list known fee-on-transfer tokens, and the owner
  should not whitelist them.

Sophisticated callers read the source and decide whether the tax is worth it.

`test/mocks/MockFeeOnTransferERC20.sol` is this decision's witness — it exists so
that a future change which "fixes" the delivery site fails loudly. It is also
reused, deliberately, by the `NudgeStreamer` credit-site tests. That is not a
contradiction: it is the same adversary aimed at the other site, where the answer
is the opposite one. The test docstrings say so at both ends.

#### Custody credit: defended

`collectNudge` credits `min(balanceAfter - balanceBefore, amount)`, with the
snapshot taken **after** the settle and immediately before the pull so it
brackets exactly one transfer. The cap is as load-bearing as the measurement: a
bare delta would let a token that pushes a third party's balance in during the
pull credit that donation to the stream. Surplus above `amount` therefore stays
as uncredited idle balance, and a non-zero `amount` that delivers nothing reverts
with `NudgeStreamer__ZeroReceived()`. The invariant this establishes —
`Σ buffer_i <= balanceOf(streamer)` over every pair on one token — is what makes
the per-stream cap in `_accrued` affordable out of the pooled per-token balance.

This does **not** discharge the operational advice above. The owner still should
not whitelist a taxed nudge token: the streamer is now safe if one is whitelisted,
but stakers still receive less than the headline donation, and whether any given
token is taxed remains a pre-whitelist verification, not a contract guarantee.

### 4.5 Duplicates are structurally impossible; weird tokens are the owner's problem

Story 025 dissolves most of the old "malformed arrays" surface: the caller no
longer supplies token addresses at all, only `minRewards`, and the only
remaining caller-side validation is length equality against the whitelist.

- **Duplicates** (audit-21 M-02): the whitelist is a set —
  `setNudgeTokenWhitelist` reverts `BatchMint__NudgeTokenAlreadyWhitelisted`
  on a re-add — so duplicate reward entries cannot exist by construction. The
  story-022 fail-closed-duplicate behaviour (and story-024's proposed O(n²)
  dedupe scan) are both obsolete; no per-call scan runs.
- **Long lists**: whitelist growth is owner-gated; snapshot/payout gas is
  O(whitelist length) and paid by the caller, who opted in by qualifying.
- **Non-ERC20 / reverting addresses**: an owner who whitelists one bricks the
  qualifying path until it is unwhitelisted (`balanceOf` reverts roll the
  batch back). Whitelist curation is an owner responsibility — the same trust
  class as `tokenMinter` itself.
- **Wrong `minRewards` ordering**: the caller's problem, bounded by the floor
  semantics — at worst the batch reverts on a floor breach or the caller
  accepts a smaller floor than intended. Re-fetch `getNudgeTokens()` before
  every call (swap-and-pop reorders).

### 4.6 Preserved from the current contract

- Eligibility remains a pure `count >= nudgeSize` test against the
  owner-pinned minter and dispatcher, so qualifying still costs `nudgeSize`
  real mints at the ramping price (the drain vector closed by pinning
  `tokenMinter` stays closed).
- Whole-batch atomic rollback on a floor breach.
- `DUST_THRESHOLD` semantics and the `totalPaid` return value. (Story 029
  changed the refund's SOURCE from a balance sweep to the caller's tracked
  budget, and `totalPaid` lost its `>` floor guard as a result — see §4.1 — but
  the threshold behaviour and the meaning of `totalPaid` are unchanged.)
- `whenNotPaused` on `batchMint` only; setters and `rescueERC20` stay callable
  while paused.

## 5. MEV posture — unchanged, and deliberately so

This change does not alter the winner-take-all structure. Whoever qualifies
first takes the entire balance of every token they list. `minRewards` protects
the *loser* (they don't pay mint costs for a pot that was sniped) but does
nothing to help them *win*.

That is acceptable on the grounds set out in §1 — and note carefully what those
grounds are **not**. Nothing in the contract requires a winner to pay more into
the protocol than the pot is worth; `qualifies` tests a count and nothing else,
so a bot that wins a pot larger than one batch's cost profits in isolation. The
acceptance does not rest on a code-enforced bound, because there is none.

It rests on the funding source and on release metering. The pot is funded from
yield derived from protocol-owned capital, so an over-large pot paid out to a
racing bot is an **opportunity cost** — yield that could have gone to liquidity
growth — rather than a leak of principal or of user deposits. And `NudgeStreamer`
meters release so the market discovers a clearing price against a stream instead
of racing a lump sum, which is what keeps the spend near the intended subsidy
level in practice. Both are operating policy, not construction: see §1 for what
the contract *does* guarantee, and do not add a value-aware cap to the payout on
the strength of this section.

Per-mint accrual accounting would be the fix if fairness among claimants ever
became a goal; it is explicitly out of scope.

## 6. Test plan (TDD — red first)

New file `test/BatchNFTMinterMultiTokenNudge.t.sol`. The two original suites were
copied to `test/BatchNFTMinterMultiTokenNudgeCore.t.sol` and
`test/BatchNFTMinterMultiTokenCore.t.sol` and ported to the new signature
(the latter needing only mechanical call-site updates — empty arrays);
`test/BatchNFTMinterNudge.t.sol` and `test/BatchNFTMinter.t.sol` remain as the
regression suites for the frozen deployed contract.

Mocks needed beyond the existing set: `MockFeeOnTransferERC20`,
`MockReentrantERC20` (reenters `batchMint` from `transfer`).

> **Story 025 note:** the plan below is the historical story-022 test plan
> for the caller-selected model. Story 025 re-targeted the suites to the
> whitelist API: the payment-token exclusion tests became whitelist-admin
> reverts plus runtime-skip tests (**story 029 in turn replaced the runtime-skip
> tests with the payment-token-as-nudge-token suite — see §4.1 — and added
> `test/PoC_PaymentTokenCollision.t.sol`,
> `test/BatchNFTMinterMultiTokenBudget.t.sol` and
> `test/BatchNFTMinterMultiTokenBudgetInvariant.t.sol`**),
> `test_DuplicateRewardTokenFailsClosed`
> became `test_DuplicateNudgeTokensStructurallyImpossible` (duplicates now
> revert at admin time), "empty arrays" became "empty whitelist", and a full
> `setNudgeTokenWhitelist` admin suite (add/remove/swap-and-pop
> reorder/re-add/zero-address/already-whitelisted/not-whitelisted/
> payment-token/unconfigured-path/non-owner/while-paused) was added in
> `BatchNFTMinterMultiTokenNudgeCore.t.sol`, along with
> `test_MinRewardsOrderTracksGetNudgeTokens` for ordering correspondence.

Payment-token exclusion
1. `test_RevertWhen_RewardTokenIsPaymentToken` — single element.
2. `test_RevertWhen_RewardTokenIsPaymentTokenAmongOthers` — third of three.
3. `test_RevertWhen_RewardTokenIsPaymentToken_EvenWhenNotQualifying` —
   `count < nudgeSize`; must still revert.
4. `test_PaymentTokenDustNotClaimableAsReward` — leave sub-threshold dust, prove
   it survives a batch and is swept normally.

> **Story 032 note (2026-07-30), on items 1-3 above.** The exclusion those three
> items were planned against no longer exists, so no test in the repo carries
> those names. Story 029 deleted the runtime half; story 032 deleted the
> admin-time half and the `BatchMint__RewardTokenIsPaymentToken` error with it.
> The live coverage of the payment-token-as-nudge-token construct is now:
> `test_WhitelistingPaymentTokenSucceeds`,
> `test_PaymentTokenDustIsNotSweptIntoTheRefund` and
> `test_PaymentTokenDustBecomesNudgePotWhenWhitelisted` (§4.1 anchors, in
> `BatchNFTMinterMultiTokenNudge.t.sol`); `test_whitelist_acceptsPaymentToken`,
> `test_whitelist_derivedPrimeTokenPotPaysOutAndIsNeverRefunded` and the three
> `test_whitelist_addWorksWhen…` unconfigured-path tests (in
> `BatchNFTMinterMultiTokenNudgeCore.t.sol`); plus the whole of
> `BatchNFTMinterMultiTokenBudget.t.sol`,
> `BatchNFTMinterMultiTokenBudgetInvariant.t.sol` and
> `PoC_PaymentTokenCollision.t.sol`. Item 4 survives in substance as the two
> dust tests. The list above is left in place as the story-022/025 record.

Snapshot-before-loop (§4.2)
5. `test_OwnDonationsDoNotRefundToBatcher` — dispatcher donates during the loop;
   assert payout == pre-loop balance exactly and the donation remains.
6. `test_SecondBatcherReceivesFirstBatchersDonations` — two sequential batches.

Reentrancy
7. `test_RevertWhen_RewardTokenReentersBatchMint`.

Multi-token payout
8. `test_PaysAllRequestedTokens` — USDC + WBTC, both balances delivered.
9. `test_PaysOnlyRequestedTokens` — a third token on the contract is untouched.
10. `test_EmptyArraysMintWithoutReward`.
11. `test_ZeroBalanceTokenIsNoOp` — listed, empty, `min == 0`, no transfer/event.
12. `test_EmitsNudgePaidPerToken`.

Floors
13. `test_RevertWhen_AnyMinRewardExceedsBalance` — first / middle / last.
14. `test_ZeroMinRewardsNeverRevert`.
15. `test_FloorCheckedBeforePaymentPull` — assert caller's payment-token balance
    is untouched on revert.
16. `test_RevertWhen_ArrayLengthMismatch`.

Eligibility
17. `test_NoRewardWhenCountBelowNudgeSize` — arrays supplied, nothing paid.
18. `test_NoRewardWhenNudgeSizeZero`.

Documented-behaviour witnesses (these encode §4.4/§4.5 so a future change that
"fixes" them fails loudly and forces a docs update)
19. `test_FeeOnTransferDeliversBelowMinReward`.
20. `test_DuplicateRewardTokenFailsClosed`.

Fuzz
21. `testFuzz_TotalPaidAccounting` — arbitrary `count`, `paymentAmount`, and
    reward-array shape; assert the §4.6 sweep/`totalPaid` invariant holds.

## 7. Implementation order

1. Port existing tests to the new signature (red).
2. Write the new test file (red).
3. Implement: remove `nudgePaymentToken` state + setter, add `ReentrancyGuard`,
   restructure `batchMint` per §3.
4. Write the NatSpec — §4.1, §4.2, §4.4, §4.5 and the "tokens sent here may be
   claimed by anyone" warning are all contract-level comments, not just doc
   material. Re-frame `rescueERC20`'s docstring per §1.
5. `forge fmt`, full `forge test`, gas snapshot diff (see §8 for what the diff
   should look like).
6. Update `CLAUDE.md` if the nudge is described there.

## 8. Gas

The payout path becomes **O(n)** in the whitelist length, where the frozen
contract is O(1). That is inherent to paying out n tokens. The one shape that
would have made it O(n²) — a dedupe pass — is ruled out in §4.5 (story 025:
by set construction rather than by policy).

### Per reward token

| Cost | Gas |
| --- | --- |
| `balanceOf` staticcall (cold account + cold slot) | ~5k |
| `safeTransfer` — token account already warmed by the snapshot; recipient slot zero -> nonzero | ~25k |
| ... same, recipient already holds the token (nonzero -> nonzero) | ~8k |
| `NudgePaid` event | ~2k |
| calldata, one `address` + one `uint256` | ~0.5k |
| memory for the snapshot array | negligible below ~700 words |

**~30k first-time, ~15k warm, per token.** The transfer dominates and is
irreducible — that is simply what moving an ERC20 costs.

### Why this does not matter in practice

The relevant comparison is the mint loop that a qualifying caller has already
committed to. Rewards only pay out when `count >= nudgeSize`, and each
`ITokenMinterV2.mint` is an ERC1155 mint plus a dispatcher price-ramp SSTORE
plus a payment transfer — on the order of 100k gas. With `nudgeSize = 5` the
batch is already >= ~500k gas before any reward logic runs, so two or three
reward tokens is single-digit-percent noise. A caller who lists twenty tokens
pays ~600k of rewards overhead on top of a multi-million-gas batch, out of their
own pocket, having opted in explicitly (§4.5).

### Three properties worth preserving

1. **The empty-array path is free.** One length comparison and a zero-iteration
   loop. Callers who want no reward pay nothing for the feature, which is what
   keeps the `BatchNFTMinterMultiTokenCore.t.sol` port mechanical.
2. **The revert path gets cheaper than today's.** Moving the floor check ahead
   of the payment pull (§3 step 4) means a breached floor aborts before
   `safeTransferFrom` and before `count` mints, rather than after both.
3. **`nonReentrant` is the only unconditional new cost** — ~2-3k on every
   `batchMint`, paid even by empty-array callers. Accepted; see §4.3 for why the
   transient variant is not an option at solc 0.8.20.

### Acceptance check

Take a `forge snapshot` before the change and diff after. Expected shape:

- existing single-token nudge cases: **+2-3k** (the guard) and otherwise flat;
- no-reward cases: **+2-3k**, no other movement;
- new multi-token cases: **~+30k per additional token**, roughly linear.

A superlinear trend across increasing array lengths means a dedupe or nested
loop crept in — treat that as a bug against §4.5, not as a tuning problem.

## 9. Successor: BatchNFTMinterNudgeDiscount (story 033)

`src/BatchNFTMinterNudgeDiscount.sol` replaces `BatchNFTMinterMultiToken` for new
deployments. It implements **design revision 2**, agreed with the owner on 2026-10-27. Both
`BatchNFTMinterMultiToken` and `BatchNFTMinter` are deployed and frozen and are not modified.
Deployment and cutover belong to phStaging2 (stories 118/119), not to this repo.

### 9.1 The loophole

Under the multi-token minter, a whale whose earlier mints earned large NFTStaker phUSD
rewards could sell that phUSD to fund a qualifying `nudgeSize` batch (40 NFTs) and take the
winner-take-all USDC pot. That extracted the pot without bringing in new liquidity. The
"pot is yield-funded, so over-funding is only an opportunity cost" argument in §1 and §5
assumed the pot was a marketing subsidy. A self-funding loop that drains it repeatedly
breaks that assumption.

### 9.2 The rev 2 model

The USDC pot no longer pays cash to anyone. It **sets a discrete discount batch**, and the
pot itself is **reserved** to buy phUSD later.

- `P0` is the next-NFT price at batch start: `configs(dispatcherIndex).price`, in 18dp USDS.
- `potUSDC = discountToken.balanceOf(this) - pendingBuyUSDC`. The reserve is not pot.
- `potUSD` is converted with the PSM's own sell maths:
  `gross = potUSDC * to18ConversionFactor`, then `potUSD = gross - gross * tin / 1e18`.
- `potFree = potUSD / P0` (floor). `free = min(potFree, maxFreePerBatch)` (audit-27 M-01,
  §9.9). It is 0 when `discountPercent == 0`.
- `effective = min(discountPercent + boost, 99)`, where `boost` is the overflow boost of
  §9.9 (0 at or below the cap, and 0 while `maxBoost == 0`).
- `total = ceilDiv(free * 100, effective)`. This rounds **up**, so the discount never
  exceeds `effective`. The spec's literal floor gives the same result for every worked
  example below. Because `effective <= 99`, `total > free`, so **`paid >= 1` always**.
- `paid = total - free`.
- `paidCost` is the sum of the `paid` rising prices from `P0`, term for term with
  NFTMinterV2's ramp (`price + price * growthBasisPoints / 10000`).
- `owed = free * P0 * mintDebtHook.ratio() / 100`, with the ratio read live.

The caller cannot choose the count. They pass the previewed `expectedTotal`, and a mismatch
reverts `TotalMismatch`. `maxPayment` caps their spend. Batch minting is disabled when
`free == 0` or `discountPercent == 0` (`NoDiscountAvailable`). `discountPercent` is either 0
or in `[MIN_DISCOUNT_PERCENT, 99]` = `[50, 99]` (audit-27 M-01 and L-04).

Worked examples (d = `discountPercent`, P0 = 10e18, tin = 0, conversion factor 1e12):

| d | Pot (USDC 6dp) | free | paid | total | Reserved | Owed (ratio 50) |
|---|---|---|---|---|---|---|
| 50 | 10e6 | 1 | 1 | 2 | 10e6 | 5e18 |
| 50 | 15e6 | 1 | 1 | 2 | **15e6** (the whole pot) | 5e18 |
| 50 | 20e6 | 2 | 2 | 4 | 20e6 | 10e18 |
| 50 | 100e6 | 10 | 10 | 20 | 100e6 | 50e18 |
| 75 | 30e6 | 3 | 1 | 4 | 30e6 | 15e18 |
| 99 | 20e6 | 2 | 1 | 3 | 20e6 | 10e18 |
| 50, cap 5 | 150e6 | 5 | 5 | 10 | **50e6** (the rest stays pot) | 25e18 |

With pot 100 the batch **must** be 20 NFTs, so nobody can mint one NFT and drain a large pot.
Even at the maximum percent, 99, one NFT is paid for. The last row is capped (§9.9):
`maxFreePerBatch = 5`, so only `5 * P0` of the pot is reserved and 100e6 stays as live pot,
with an overflow of 10.

`previewBatch()` runs the same maths through the same internal helper, with the cap and the
**live** boost. Its pot also counts `NudgeStreamer.pendingStream(this, discountToken)`. It
returns `nextStepUSDC`: the additional USDC, rounded up and with `tin` inverted, that lifts
the **uncapped** `potFree` by exactly one. Below the cap that means "USDC until `free + 1`".
At or above the cap `free` stays at `maxFreePerBatch`, so it means "USDC until
`overflowFree + 1`"; one boost point takes `overflowNFTsPerBoostPoint` such steps. The
companion `previewBoost()` returns `(overflowFree, boost, effectivePercent, reservedUSDC)`
from the same `_preview()` call. A caller passes `previewBatch().total` as `expectedTotal` and
`previewBoost().boost` as `quotedBoost`.

The preview is an **estimate**, because stream accrual and front-runs can change the pot
between preview and mint. That is why `expectedTotal`, `quotedBoost` and `maxPayment` exist.
When the contract is misconfigured or `free == 0`, both previews return zeros for the batch
fields instead of reverting.

### 9.3 Free NFTs come from `mintFor`

Paid NFTs go through `ITokenMinterV2.mint` exactly as before: full price to the dispatcher,
price growth, and mint-debt accrual on the gross price. Free NFTs come from
`INFTMinterV2.mintFor(dispatcherIndex, recipient)`, so this contract must be an authorised
minter on NFTMinterV2. `mintFor` takes no payment, does not dispatch, and **does not raise
the price**, which the owner explicitly wants.

### 9.4 The reserve and the deferred `buyAndBurn`

`batchMint` moves no USDC. It reserves the pot the batch consumes: `pendingBuyUSDC +=
reservedUSDC` and `pendingStakerPhUSD += owed`. At or below the cap `reservedUSDC` is the
whole pot, partial-step remainder included. Above the cap it is only the USDC backing
`maxFreePerBatch * P0`, rounded **up** in the protocol's favour
(`ceil(potUSDC * free * P0 / potUSD)`, never more than `potUSDC`). The rest stays live,
unreserved pot: it feeds the overflow boost and is rescuable. The owed portion balances the
books for the mint-debt hook that the free NFTs skipped. It is phUSD **bought** on the open
market, not minted, so it adds no new supply.

A swap inside the user's own transaction could be sandwiched. The buy is therefore a
separate step, called only by an authorised buyer with an off-chain floor (the MEV rule in
phase-2-staging `docs/NFT/UniV2PriceTilting.md`, mirroring `UniPoolerV2.pool`):

```
buyAndBurn(usdcIn, minPhusdOut, deadline)   // usdcIn <= pendingBuyUSDC; partial buys allowed
  USDC --PSM.sellGem--> USDS --sUSDS.deposit--> sUSDS --UniV2 [sUSDS, phUSD]--> phUSD
```

Every allowance is exact and is reset to 0 afterwards. `phusdOut` is a balance delta taken
around the swap alone, because phUSD is also a bonus token held on this contract. The split:

- `toStakerOwed = min(phusdOut, pendingStakerPhUSD)`, paid to NFTStaker first.
- `extra = phusdOut - toStakerOwed`.
- `burned = extra * burnPercent / 100`. This floors, so burn dust goes to NFTStaker.
- The rest of `extra` also goes to NFTStaker.
- `phusdOut == toStaker + burned` exactly. No bought phUSD stays on the contract.

phUSD's burn is allowance-based, so the contract approves **itself** for exactly `burned`
on each call. If phUSD has rallied and the buy returns less than the owed amount, all of it
goes to NFTStaker and the shortfall carries forward in `pendingStakerPhUSD`.

Buyer authorisation copies UniPoolerV2. `authVersion` starts at **1**, because the mapping
default is 0 and a zero `authVersion` would authorise every address. `incrementAuthVersion`
mass-revokes all buyers. `buyAndBurn` is not pause-gated: pausing stops new reservations
but still lets the reserve drain.

The reserve and the live pot share one USDC balance. Every pot read subtracts the reserve.
`rescueERC20` cannot take reserved USDC (`Rescue__ReservedFunds`). `setDiscountToken`
reverts while a reserve is pending. The active discount token cannot be unwhitelisted.
That guard keeps the discount token on the whitelist; it does **not** keep the bonus order
stable. A removal followed by an add, or a `setDiscountToken` switch between two whitelisted
tokens, still reorders `getBonusTokens()` without changing its length. `batchMint`'s
`bonusTokens` check (§9.5 step 4) is what makes that drift fail closed (audit-27 L-01).
Reserved USDC leaves **only** through `buyAndBurn`. If the route ever breaks permanently,
the owner must repoint it with `setPSM`, `setSUSDS` or `setSwapRoute`. There is deliberately
no owner escape for the reserve.

### 9.5 Execution order (normative)

`batchMint(expectedTotal, quotedBoost, recipient, maxPayment, bonusTokens, bonusMinRewards)`:

1. Validate: non-zero recipient, `expectedTotal > 0`, then
   `bonusTokens.length == getBonusTokens().length` and
   `bonusMinRewards.length == getBonusTokens().length`, each checked on its own so
   `ArrayLengthMismatch(bonusCount, length)` names the array length that was wrong.
2. Resolve the payment path. The payment token is the dispatcher's `primeToken()`.
3. Flush `pullPendingStream` for **all** whitelisted tokens, the discount token included.
4. Walk the bonus tokens in live order. At each slot `j`, revert
   `BonusTokenMismatch(j, bonusTokens[j], live)` unless `bonusTokens[j]` is the live token,
   then snapshot its balance and check `bonusMinRewards[j]` against it. Each floor is
   therefore bound to the token the caller named, not merely to a position (audit-27 L-01).
5. Read the pot and check the config: `discountToken`, `psm` and `mintDebtHook` must be set,
   and `psm.gem() == discountToken`.
6. Do the maths at `discountPercent + quotedBoost` (clamped to 99). Revert, in this order,
   `NoDiscountAvailable`, `BoostNotAvailable` (`quotedBoost` above the live boost),
   `TotalMismatch` or `MaxPaymentExceeded`.
7. Reserve: `pendingBuyUSDC += reservedUSDC` (capped, §9.4) and
   `pendingStakerPhUSD += owed`.
8. Pull the caller's payment as a measured delta capped at `maxPayment` (§4.1). Never
   skipped: `paid >= 1` always.
9. Run the paid mint loop. The price is re-read on every iteration, and the approval is the
   exact price.
10. Revoke the minter allowance.
11. Run the free mint loop (`mintFor`).
12. Refund from `budget` only.
13. Emit `BatchMinted` (its `potReservedUSDC` is `reservedUSDC`), then
    `TempDiscountApplied(overflowFree, boost, effectivePercent)` when the applied boost is
    non-zero.
14. Pay out the step-4 snapshot.

Load-bearing orderings:

- **(a)** The bonus snapshot comes before the pull (inherited, §4.2).
- **(b)** The refund comes before the bonus payout (inherited).
- **(c)** The flush comes before the pot read, so the pot includes the accrued stream.
- **(d)** The pot read, the maths, and the `quotedBoost`, `expectedTotal` and `maxPayment`
  checks all come before any value moves, so a front-run caller reverts cleanly.
- **(e)** The reserve is written before the external mint calls. `nonReentrant` also
  covers this.
- **(f)** The paid mints come before the free mints. `mintFor` does not move the price, but
  it also checks neither NFTMinterV2's `paused` flag nor the per-index `disabled` flag. The
  first paid `mint` checks both, so this order is what makes an NFTMinterV2 halt stop every
  batch before any free mint (§9.8). It is load-bearing, not cosmetic.

### 9.6 `nudgeSize` is removed; bonuses are paid on every batch

There is no qualification threshold. The bonus tokens are every whitelisted token except the
discount token, listed in `getBonusTokens()` order. That order is not stable: swap-and-pop
removal followed by an add, or a `setDiscountToken` switch, reorders it without changing its
length. Callers pass `bonusTokens` and `bonusMinRewards` from the same `getBonusTokens()`
read, and a stale or pending call whose order has drifted reverts `BonusTokenMismatch`
(§9.5 step 4) instead of binding a floor to the wrong token. Every
successful batch receives their **entire** pre-pull balance. Every batch contains at least
one free NFT, so a bonus always accompanies a discounted mint. The discount token stays on
the whitelist, because `NudgeStreamer.registerStream` requires it, but it is never paid out.

### 9.7 §5's "no value-aware cap" stance

- **Superseded for the discount token.** The USDC pot is never paid out at all. Its only
  exit is `buyAndBurn`.
- **Still holds for bonus tokens.** They are paid out in full, with no value-aware cap,
  for the same reasons as before.

### 9.8 Audit-critical: `mintFor` power

This contract holds unlimited free-mint power over its dispatcher index, bounded only by
its own logic.

- `NFTMinterV2.mintFor` ignores the NFTMinter pause and the per-index `disabled` flag. Free
  mints are still halted by either, because every batch has `paid >= 1` and the paid loop
  runs first (ordering (f)); `NFTMinterV2.mint` reverts on the first paid mint. Before
  audit-27 L-04, `discountPercent = 100` made `paid == 0` and opened a free-mint path
  against a halted NFTMinterV2; 100 is now rejected and the effective percent is clamped
  to 99. The kill switches for free mints are therefore: this contract's own pause, an
  NFTMinterV2 pause or index disable, and revoking the authorisation below.
- When this minter is retired, revoke its authorisation with
  `NFTMinterV2.setAuthorizedMinter(batch, false)`.
- Staked free NFTs raise NFTStaker's `totalStaked × latestPrice` without raising the price.
  The owner accepts this.
- `pendingStakerPhUSD` can carry over while phUSD trades above roughly `$1 / (ratio/100)`.
  The owner monitors it through the public getter.

### 9.9 Cap and overflow boost (audit-27 M-01)

Without a cap, `free = potUSD / P0` is unbounded and the caller must take exactly the
pot-sized batch. Once the pot is large enough, the only batch the contract accepts needs more
than the EIP-7825 per-transaction gas cap (2^24), and batch minting stops for everyone
(audit-27 M-01, measured on a fork at block 26,389,634: 138 free at d = 50 with the
UniPoolerV2 donation leg off). The fix has two parts.

**The cap.** `free = min(potFree, maxFreePerBatch)`. A capped batch reserves only the USDC
backing `maxFreePerBatch * P0` (§9.4); the rest stays pot for the next batch. A boost only
removes paid mints, so a cap that is gas-safe at `MIN_DISCOUNT_PERCENT` is gas-safe at every
boosted percent. The owner can lower `discountPercent` to 50 at any time, so the cap must be
sized at 50 whatever the operating percent is.

**The overflow boost.** A pot that sits past the cap means buyers do not find the discount
enticing. The boost raises the discount as the overflow grows:

```
overflowFree = potFree > cap ? potFree - cap : 0
liveBoost    = min(maxBoost, overflowFree / overflowNFTsPerBoostPoint)
effective    = min(discountPercent + boost, 99)
```

It is a pure function of current state: no timestamp, keeper or marking call. Stream inflow is
the clock, so a languishing pot keeps getting more attractive until somebody claims. A capped
batch consumes only `cap * P0`, so a large backlog **drains** the boost claim by claim instead
of resetting it. `batchMint` emits `TempDiscountApplied(overflowFree, boost,
effectivePercent)` whenever the applied boost is non-zero; those events are the data for
retuning the parameters.

**The quoted boost.** A boost that rises between preview and inclusion would change `total`
and revert the user exactly when the pot is most attractive. The caller therefore passes the
boost they previewed as `quotedBoost`. The batch is computed at `discountPercent +
quotedBoost`, so stream inflow in flight cannot hurt them. A quote above the live boost
reverts `BatchMint__BoostNotAvailable(quoted, live)` before `TotalMismatch`; that happens when
the overflow fell in flight (a front-running claim, an owner `rescueERC20`, a P0 rise from
direct NFTMinterV2 mints, or a parameter change). A quote below live is honoured at the quoted
terms.

**Donation constraint (Safeguard 4).** Anyone can transfer USDC to the minter and raise the
overflow. One boost point must therefore cost more overflow than it saves on the paid half.
One point at effective percent `e` cuts `total` by about `cap * 100 / e^2` NFTs, so the
binding case is `e = discountPercent` and the condition is approximately
`overflowNFTsPerBoostPoint > cap * 100 / discountPercent^2`, scaled up by the paid-price ramp.
`boostDonationSafe()` evaluates it conservatively in integers at the current parameters:
`perPoint * d^2 * 10_000 > cap * 100 * rampBps`, with `rampBps` the growth compounded (rounded
up) over a full batch's paid mints. Because `overflowFree` floors, a tiny donation just below
a step boundary can still buy a whole point early; that saving would have reached the next
claimant through natural inflow anyway, so under P-006 it is accepted as opportunity cost.

**Recirculation (audit-27 L-02).** Each paid mint dispatches `P` to UniPoolerV2, which streams
`batchDonationSize`% (`s`) back into this pot. The loop gain is `k = s (100 - d) / (100 d)`;
with `d >= 50` it is below 1 for every `s < 100`, so the floor alone keeps the loop
contracting, and the cap bounds any single batch regardless.

**Parameters.**

| parameter | meaning | bound | default |
|---|---|---|---|
| `maxFreePerBatch` | gas-safe cap on free NFTs per batch | non-zero | 50 |
| `overflowNFTsPerBoostPoint` | overflow free-equivalents per boost point | non-zero; `boostDonationSafe()` | 3 |
| `maxBoost` | boost ceiling, in points | 0..49 | 0 (boost disabled) |
| `MIN_DISCOUNT_PERCENT` | lowest non-zero `discountPercent` | constant | 50 |

Parameter table, from the run-27 fork measurements (block 26,389,634, P0 about 18.46 USDS):
8,734 gas per free mint, 110,529 per paid mint with the donation leg off, 262,254 with it on
(`batchDonationSize = 10`; the PSM and streamer cost barely depends on the size), and a fixed
overhead of 263,917. Gas is `263,917 + cap * 8,734 + paid * gPaid`, with
`paid = ceil(cap * 100 / d) - cap`, against `2^24 - ~24,000` intrinsic. "Gas margin" is the
headroom left below that; it must stay at or above 10%. "Donation margin" is how far the
minimum safe `overflowNFTsPerBoostPoint` sits above the Safeguard-4 threshold at growth 1 bp.

| leg | d | `maxFreePerBatch` | paid | gas | gas margin | Safeguard-4 threshold | min `overflowNFTsPerBoostPoint` | donation margin |
|---|---|---|---|---|---|---|---|---|
| **on** | 50 | 25 | 25 | 7.04M | 58.0% | 1.005 | 2 | 99% |
| **on** | 50 | 40 | 40 | 11.10M | 33.7% | 1.613 | 2 | 24% |
| **on** | 50 | **50** | 50 | 13.81M | **17.5%** | 2.020 | **3** | 49% |
| **on** | 75 | 25 | 9 | 2.84M | 83.0% | 0.445 | 1 | 125% |
| **on** | 75 | 40 | 14 | 4.28M | 74.4% | 0.713 | 1 | 40% |
| **on** | 75 | 50 | 17 | 5.16M | 69.2% | 0.892 | 1 | 12% |
| off | 50 | 25 | 25 | 3.25M | 80.6% | 1.005 | 2 | 99% |
| off | 50 | 40 | 40 | 5.03M | 69.9% | 1.613 | 2 | 24% |
| off | 50 | 50 | 50 | 6.23M | 62.8% | 2.020 | 3 | 49% |
| off | 75 | 50 | 17 | 2.58M | 84.6% | 0.892 | 1 | 12% |

The largest cap with 10% headroom at d = 50 is 54 free with the donation leg on and 124 with
it off. The d = 75 rows show the extra margin at that operating percent, but the cap must
still pass the d = 50 row, because the owner can lower the percent at any time. If the
donation leg is ever made cheaper (a UniPoolerV2 rewrite), the cap can be raised with
`setMaxFreePerBatch` alone, with no redeploy.

`maxBoost` is not a gas or donation parameter: both constraints hold at every boost, because
the 99 clamp and the amortised constraint apply at every reachable percent. Choose it from
demand, so the boost reaches a meaningful level (around 10–15 points) after a few days of
inflow past the cap. It ships at 0, so the boost is off until the phStaging2 cutover sets
modelled values. That cutover must re-measure gas on a fork at the broadcast block and
`batchDonationSize`, assert `boostDonationSafe()`, and set non-zero parameters in the deploy
script; that gate lives in phStaging2, not here. `test/fork/BatchNFTMinterNudgeDiscountGas.t.sol`
re-proves the cap's gas headroom on a fork when `RPC_MAINNET` is set.

## 10. Successor: BatchNFTMinterNudgeDiscountLockable (story 036)

`src/BatchNFTMinterNudgeDiscountLockable.sol` is a hand-maintained copy of
`BatchNFTMinterNudgeDiscount` (§9) with one new capability: an owner-settable **step-lock gate**
that lets one address reserve upcoming discount steps by burning protocol NFTs. The gate itself
(`StepLockGate`, nft-staking:037) is a separate contract behind `src/interfaces/IStepLockGate.sol`.
The design source is phase-2-staging `docs/NudgeLock/step-lock-plan.md` (§3.1–§3.3); deployment
and cutover belong to phStaging2, not to this repo. `BatchNFTMinterNudgeDiscount` stays deployed
and frozen and is not modified. Everything in §9 applies unchanged except as listed here.

### 10.1 Deltas

1. **`lockGate`** (`IStepLockGate`), set by `setLockGate(address)` (`onlyOwner`, emits
   `LockGateSet(previous, current)`, callable while paused). `address(0)` means no lock: the gate
   is not called, the lock cap is `type(uint256).max`, and the contract behaves exactly like its
   predecessor. The gate reads this getter back through `IStepLockMinter.lockGate()` and refuses
   new locks and `enable()` unless it names that gate (story 039, audit run 29 M-01 `pns29m1`; see
   §11.3 and §11.4), so wire the minter first, then `enable()` the gate. An unset or repoint makes
   the old gate refuse new locks on its own. The five predecessor suites are copied as
   `test/BatchNFTMinterNudgeDiscountLockable{,Boost,Buy,Stream,Invariant}.t.sol` and run with the
   gate unset to prove that.
2. **`authorize` inside `batchMint`.** In §9.5 steps 5 + 6, after the flush and the metered credit
   (step 3) and the pot read, the minter computes the uncapped **metered**
   `potSteps = floor(netUSD(min(streamedPotUSDC, potUSDC)) / P0)` with the same PSM maths and calls
   `cap = lockGate.authorize(msg.sender, potSteps)` (story 038, §12; before it, `potSteps` was the
   raw `floor(potUSD / P0)`, which audit run 29 H-01 showed a donation could inflate). The batch
   maths below still use the **raw** pot, so payouts are unchanged. This is load-bearing ordering
   **(g)**: the call comes before `NoDiscountAvailable`, `BoostNotAvailable`, `TotalMismatch`,
   `MaxPaymentExceeded`, the step-7 reserve, the pull and every mint. A refusing gate (e.g.
   `Locked(holder, reserved)`) reverts the whole batch with nothing moved, and the revert
   propagates unwrapped. A batch that reverts later rolls the gate's own state change back with
   it, so a holder's failed batch (including `free == 0`) leaves the lock intact.
3. **The lock cap in the maths.** It is a separate input, not a replacement for `maxFreePerBatch`:

   ```
   potFree   = potUSD / P0                                           (uncapped)
   overflow  = potFree > maxFreePerBatch ? potFree - maxFreePerBatch : 0   // lock cap NEVER feeds this
   free      = min(potFree, maxFreePerBatch, lockCap)
   reserved  = (free < potFree || lockCap != type(uint256).max)
                 ? ceil(potUSDC * free * P0 / potUSD)                // mulDiv branch
                 : potUSDC                                           // §9.4 whole-pot branch
   ```

   The boost derives from `overflow` only. With `lockCap == type(uint256).max` this is exactly
   §9's maths. A lock cap of 0 gives `free == 0`, i.e. `NoDiscountAvailable`.
4. **`potSteps()`**, an external view: the uncapped **metered** whole steps the next batch would
   hand the gate (story 038). It computes `min(metered, pot)`, where `pot` is
   `balance - pendingBuyUSDC` plus the un-flushed discount-token stream
   (`pendingStream(this, discountToken)`) and `metered` is `streamedPotUSDC` plus the
   not-yet-credited `totalStreamed` delta plus the same un-flushed stream. A read before the
   transaction therefore equals the in-batch figure after the flush and credit (pinned by
   `test_Authorize_receivesMsgSender_andPostFlushPotSteps` and
   `test_PotStepsView_agreesWithInBatch_thirdPartySettle_unflushed_donation`). It is **not** capped by
   `maxFreePerBatch`, so a reservation larger than the cap can still lapse. It returns 0 when not
   computable (no discount token or PSM, no NFT minter, dispatcher index or dispatcher, or
   `P0 == 0`). The gate uses it to test for a lapse outside a batch.
5. **`previewBatchFor(address caller)`** returns `previewBatch()`'s seven fields computed with
   the caller's cap from `lockGate.previewCap(caller, potSteps)`, fed the same metered figure as
   `potSteps()` (no cap when the gate is unset),
   plus a trailing `bool lockedOut`. When `lockedOut` is true the batch fields read zero; `potUSD`
   and `nextStepUSDC` are still returned. `previewBatch()` keeps its predecessor ABI and stays
   lock-unaware, so existing off-chain consumers are unaffected; a lock-aware UI uses
   `previewBatchFor`. Because the lock cap never moves the overflow, `previewBoost().boost` is
   still the `quotedBoost` to pass for a holder (its `reservedUSDC` is the unlocked figure).
6. **`sweepUnmetered()` and `batchPotSteps()`** (story 041, audit run 30 M-01 `pns30m1`; both on
   `IStepLockMinter`; story 042 renamed `rawPotSteps()` to `batchPotSteps()`). `sweepUnmetered()`
   (permissionless, `nonReentrant`, never reverts) moves any unmetered pot of at least
   `SWEEP_FLOOR_USDC` (1 USDC raw, story 042) into the `NudgeStreamerV2` stream; `batchMint` runs
   the same private helper first, after input validation and the payment-path resolution and
   before the flush and the pull (load-bearing ordering **(h)**). The previews model it with the
   same predicate. `batchPotSteps()` is the whole steps the next batch would size from (§10.6): the
   gate's admission backstop. See §11.1.
7. **Batches size from the metered pot** (story 042, audit run 32 M-01 `pns31f2`). See §10.6.

### 10.2 Holder-batch reservation (decision D3)

`authorize`, `potSteps()` and the previews all pass the **metered** figure (story 038). Since story
042, with a streamer set, the batch itself (free count, reserve, payouts) is computed from that
same **metered** pot too; only with no streamer is it the **raw** pot (§10.6). The table below
reads "pot" as the batch-sizing pot. A lock is live only while
the metered `potSteps <= reserved`, so in a live-lock batch fed only by the streamer the cap almost
never cuts whole steps; it matters for the fractional remainder. When direct transfers have pushed
the raw pot past the reservation, the holder's batch takes `reserved` free NFTs out of it and the
rest stays pot for the next public batch. Any batch with a lock cap therefore reserves
only `free * P0`-worth of USDC, rounded up in the protocol's favour, never the whole pot. The
fractional remainder (and anything above the cap) stays as ordinary, unreserved, rescuable pot for
the next public batch, and is never counted as `overflowFree`. A public batch (cap
`type(uint256).max`) reserves exactly as in §9.4.

| Pot (USDC 6dp, P0 = 10e18) | lock cap | free | reserved | stays pot |
|---|---|---|---|---|
| 100e6 | none | 10 | 100e6 | 0 |
| 105e6 | none | 10 | **105e6** (whole pot, §9.4) | 0 |
| 105e6 | 50 (holder) | 10 | **100e6** | 5e6 |
| 100e6 | 3 (holder) | 3 | 30e6 | 70e6, overflow 0 |
| 150e6, `maxFreePerBatch` 5 | 3 (holder) | 3 | 30e6 | 120e6, overflow 10 (from the cap of 5 only) |

### 10.3 Every batch calls the gate

Once a gate is set, every batch, public or holder, makes one extra external call. That is how a
lapsed lock ends (and, story 046, how a lapse starts the relock cooldown) without a keeper. The
gate is an owner-set, trusted contract; `batchMint` stays `nonReentrant`, so a gate that calls
back into `batchMint` reverts (`test_ReentrantGate_cannotReenterBatchMint`).

### 10.4 The holder must call directly

The gate matches the holder against `msg.sender` of `batchMint`. A holder who batch-mints through a
helper contract (a router, a multicall wrapper or a smart wallet module that changes `msg.sender`)
is not recognised and is refused like anyone else during a live lock. The UI must call the minter
directly.

### 10.5 Size

Runtime size under phStaging2's build profile (solc 0.8.20, optimizer on, 10,000 runs, via_ir):
20,617 bytes at story 036, 21,743 bytes after story 038's metered pot, and **22,842 bytes after
story 041's sweep (`sweepUnmetered`, the shared sweep predicate, the sweep-modelling previews and the
`rawPotSteps` view)**, and **23,047 bytes after story 042** (`SWEEP_FLOOR_USDC`, metered batch
sizing, `_sizingPotUSDCView`, `batchPotSteps` replacing `rawPotSteps`, unmetered-first rescue),
and **24,140 bytes after story 045** (pause-aware metering: try/catch credit in `pause()`,
fail-closed settle in `unpause()`, `BatchMint__UnpauseSettleFailed`), against the EIP-170 limit of
24,576 (**436 bytes of margin**, down from 1,529: the next change to this minter must budget for it;
the predecessor measures 19,258 with the same command). `NudgeStreamerV2` measured 3,291 bytes at story 038 (V1:
3,211) and 4,523 bytes after story 040's restart minimum and rescues. `StepLockGate` measured 8,600
bytes before the story 043 escrow rework, 16,117 bytes after story 045 (the first deploy-profile
figure since 043/044), and **16,397 bytes after story 046's relock cooldown** (8,179 bytes of
margin). The minter is unchanged by story 046 (24,140 bytes re-measured). Measured with `forge build --sizes --optimize --optimizer-runs 10000 --via-ir`. This repo's
own `foundry.toml` stays on legacy codegen with the optimizer off.

### 10.6 Batch sizing: the metered pot (story 042)

Audit run 32 M-01 `pns31f2` (carryover M-02 `da921118de14`, fix-pending `pns30m1`): story 041's
sweep floor was one step, and `_prepareBatch` sized `free` from the raw pot. When a metered
sub-step remainder `m` sat in the pot, an attacker donated `d = liveStep - m` (less than a step, so
unswept) and called `batchMint` in the same transaction: the donation completed a step and the
batch took the whole bonus basket. Story 042 is the full fix (owner rulings 2026-11-28):

- **(A) 1 USDC raw sweep floor.** `SWEEP_FLOOR_USDC = 1e6` (hardcoded, no setter). An unmetered
  excess of `1e6` raw USDC or more is swept; anything below it is left in place. The comparison is
  on the RAW amount, independent of the PSM `tin`, and lines up with the deployment's
  `NudgeStreamerV2.setMinRestart(USDC, 1e6)`, so every sweep restarts the stream window.
  **Config coupling:** `minRestart(USDC)` must be `<= SWEEP_FLOOR_USDC`; above it, sweeps in
  `[1e6, minRestart)` would only extend the buffer at the old (possibly dust) rate.
- **(B) Metered sizing.** With `nudgeStreamer` set, `_prepareBatch` sizes `c.potUSDC` from
  `min(streamedPotUSDC, raw)` after the entry sweep, flush and credit, so an unswept donation of
  any size never counts toward a batch in its own transaction. The previews, `potSteps()` and
  `batchPotSteps()` share one figure (`_sizingPotUSDCView`), so preview == outcome.
- **Fallback.** With `nudgeStreamer == address(0)` (predecessor mode) the raw pot sizes batches,
  exactly as before. With a streamer set but the discount-token stream unregistered, nothing is
  batchable (fail-closed: `NoDiscountAvailable`) until the owner registers it; the parked USDC is
  then swept and metered back. phStaging2 must never batch between `setNudgeStreamer` and
  `registerStream`.
- **Backstop.** `batchPotSteps()` replaces `rawPotSteps()`. With a streamer set it equals
  `potSteps()`, so parked sub-floor dust never trips the lock-admission backstop (closes run-32
  L-01 `pns32l1`); with no streamer it is the raw pot, keeping the `pns30m1` backstop.
- **Exact debit.** With a streamer set, `reservedUSDC <= c.potUSDC <= streamedPotUSDC`, so a
  batch debits the metered pot exactly and never touches parked dust (`raw - metered <
  SWEEP_FLOOR_USDC` after every batch and sweep). `rescueERC20` on the discount token spends the
  UNMETERED part first (`_debitStreamed(amount > U ? amount - U : 0)`, `U = unreserved -
  metered`), so dust can be rescued without eating metered value or resetting lapse progress.
  Story 045: USDC delivered while the minter is paused is never metered (§11.4), so until the next
  sweep returns it to the stream it is UNMETERED raw balance and is the first thing a discount-token
  `rescueERC20` spends (no code change; operational rule: never rescue to the owner EOA).
- **Accepted:** dust transfers can force an extra sweep / `collectNudge` per action (gas grief,
  owner ruling 2026-11-28). No-streamer mode keeps raw semantics, so never hold a bonus basket
  with `nudgeStreamer == 0`.

Pinned by `test/StepLockGateSweepFloorRegression.t.sol` (the run-32 PoC with its exploit
assertions flipped, the sub-$1 residual, liveness, preview == outcome, fallback, L-01, exact debit,
`minRestart` coupling, unmetered-first rescue) and the invariant suite's
`invariant_FreeNeverExceedsMeteredSteps`, `invariant_DonationNeverCompletesStep` and
`invariant_RawMinusMeteredBelowSweepFloor`.

## 11. StepLockGate (story 037; escrow rework story 043)

`src/StepLockGate.sol` is the gate §10 consults. A holder **escrows** protocol NFTs (EYE / SCX /
FLX, indices 1 / 2 / 3) with the gate to reserve upcoming discount steps of the lockable minter. One
NFT burns at lock time; on a claim the holder pays exactly one NFT per free NFT delivered and gets
the rest back; on a lapse the whole escrow is forfeited (§11.6). Design source: phase-2-staging
`docs/NudgeLock/step-lock-plan.md` §3.1, §5, §6; escrow design decided with the human on
2026-11-30 (story 043).

### 11.1 Lifecycle

A lock is `{holder, reserved}`, where `reserved` counts the lock's whole steps, the compulsory
burned NFT included (its escrow is `reserved - 1`). It is made by **transferring** accepted
protocol NFTs to the gate (`nftToken.safeTransferFrom` / `safeBatchTransferFrom`, any mix of
indices); the ERC1155 receive hook does the rest (§11.6). There is no `lock(index, steps)` any
more. It is **live** while `potSteps <= reserved` and **lapsed** once the
pot holds one whole step more (`potSteps >= reserved + 1`). Lapse is computed from the pot every
time the gate is asked, never stored: no timestamp, keeper or poke.

**Lapse is defined on the METERED pot** (story 038, audit run 29 H-01 `pns29h1` / F-01
`pns29f1`): `potSteps` counts `min(streamedPotUSDC, pot)`, i.e. only USDC that reached the minter
through `NudgeStreamerV2`'s linear release (§12), whoever triggered the settle. Before story 038 it
counted the raw balance, so a contract could `transfer` USDC to the minter and `batchMint` in one
transaction, lapse a live lock and mint every step the holder had reserved. Now:

- Direct transfers **never advance a lapse in the transaction they land**. A non-holder's
  `transfer + batchMint` in one transaction reverts `StepLock__Locked(holder, reserved)`
  (`0x6c799e2d`); pinned by `test/StepLockGateH01Regression.t.sol`. (Story 041: the transfer is
  swept into the stream at that batch's entry, then the whole transaction reverts with it.)
- The only accepted sniping race is the **natural** one: once the streamed pot passes `reserved`
  by one whole step (the grace step), the public, the former holder included, may mint the whole
  pot. A large real `collectNudge` deposit raises the stream rate and so speeds the metered lapse;
  that is metered, costly (the deposit funds the pot for others) and accepted.
- **Direct transfers are public subsidy delivered over the stream window** (story 041, audit run
  30 M-01 `pns30m1` / F-01 `pns30f1`; amends story 038, which accepted "the owner can `clearLock()`
  or rescue the unreserved pot"). Story 038 left unmetered USDC (a gift, the remainder of a
  metered-first rescue, a `setDiscountToken` reset, streamer-switch residue) sitting in the raw pot,
  where the gate could not see it: one burned NFT could then lock the public out of an arbitrarily
  large pot until the stream metered `reserved + 1` steps, which never happens with an empty stream
  buffer. Now the minter keeps one notion of pot. `sweepUnmetered()` pushes any unmetered excess
  into the `NudgeStreamerV2` discount-token stream with `collectNudge`, where it is metered back out
  to the public. It runs at the entry of every `batchMint` (before the flush and before the
  payment pull, so a payment token equal to the discount token is never streamed) and at the start
  of every lock (the receive hook), and anyone may call it. A larger unmetered pot therefore makes the next lock
  lapse **sooner**, instead of freezing under it.
  - **1 USDC raw floor** (story 042; story 041's floor was one step, `netUSD(excess) < P0`).
    Unmetered excess below `SWEEP_FLOOR_USDC = 1e6` raw is left in place, whatever the PSM `tin`.
    With a streamer set it never counts toward a batch (§10.6), so it cannot complete a step or
    support a lock. The floor is not owner-configurable. A swept deposit below the streamer's
    `minRestart` (story 040) is credited without restarting the window, which is why
    `minRestart(USDC)` must be `<= SWEEP_FLOOR_USDC`.
  - **Skip, never revert.** No streamer, no discount token, an unregistered stream, no excess, or an
    unpriceable step: the sweep is a no-op, so it can never brick `batchMint` or a lock.
  - **Previews model the sweep.** `previewBatch`, `previewBoost` and `previewBatchFor` use the
    same batch-sizing pot as `batchMint` (story 042: metered with a streamer set), so quotes match
    outcomes.
  - **Mistaken transfers** are swept on the next batch or lock and refunded from the streamer with
    `NudgeStreamerV2.rescueFromStream` (story 040), **never to the owner**. The minter's
    `rescueERC20` is no longer the remedy for a lock taken over an unmetered pot: after a sweep
    there is no unmetered pot of 1 USDC or more. Story 042: `rescueERC20` spends unmetered USDC
    first, so rescuing parked dust leaves the metered pot (and lapse progress) untouched. A `rescueFromStream` while a lock is live shrinks the buffer the
    lapse depends on and so extends that lock; prefer `clearLock()` first.
  - `setDiscountToken` with the **current** token is a no-op (it used to zero `streamedPotUSDC`,
    so the next sweep re-streamed the whole pot and delayed the subsidy by a window).
- **Batch-sizing admission backstop** (story 041, mitigation 2; story 042 `batchPotSteps`). After
  the sweep, a lock also refuses a reservation below the whole steps the next batch would size
  from: `batchPotSteps() > reserved` reverts `StepLock__WouldBeLapsed(steps, reserved)`, before the
  existing metered check. Story 041's `rawPotSteps()` measured the raw, unswept pot, so parked
  sub-step dust that floor rounding lifted over a step boundary made it fire spuriously (run-32
  L-01 `pns32l1`). Story 042: with a streamer set batches size from the metered pot, so
  `batchPotSteps() == potSteps()` and it never fires spuriously; with no streamer it is the raw
  pot (unreserved balance plus the un-flushed stream), so it still stops a lock being born over
  unmetered steps a batch could pay out. It applies to extensions too. Lapse (`authorize`) is unchanged and stays
  metered, so H-01 stays closed: forcing a lapse within time `t` costs roughly
  `(reserved + 1) * stepUSDC * duration / t` (10-day window, 1-step lock, $10.50 a step: ~$5,000
  for a 1-hour lapse), and that money goes to the public through the stream buffer, not back to the
  searcher. Pinned by `test/StepLockGateSweepRegression.t.sol` (the run-30 PoC with its exploit
  assertions flipped, the cost bound and the guards; story 042 amended its backstop-alone section:
  with a streamer set a bypassed sweep now fails closed).
- With the minter's `nudgeStreamer` unset the metered pot only shrinks, so a live lock cannot
  lapse naturally; `clearLock()` is the exit. The sweep is skipped then, batches size from the raw
  pot, and the `batchPotSteps()` backstop (raw in that mode) stops a new lock being born over
  unmetered steps.

A lock calls `minter.sweepUnmetered()`, then reads the minter's `potSteps()` view (which includes
the un-flushed stream) and `batchPotSteps()` for the backstop; `authorize` uses the post-flush figure
the minter passes. §10 pins the two equal. The reentrancy chain on a lock is gate guard → minter
guard → streamer guard; nothing calls back into the gate.

| Call | Live lock | No live lock |
|---|---|---|
| transfer to the gate by the holder | extend: `reserved += Σ amounts`, all escrowed, nothing burned | — |
| transfer to the gate by anyone else | revert `StepLock__Locked(holder, reserved)` (the transfer reverts) | new lock, if no lock is recorded and the relock cooldown has run (§11.2): one NFT of `ids[0]` burned, the rest escrowed |
| `authorize` for the holder (claim) | cap `reserved`; `k - 1` escrow to `pendingBurn`, rest owed; lock ends; `lockEndedAt = block.timestamp`; `_settle()` | — |
| `authorize` for anyone else | revert `StepLock__Locked(holder, reserved)` | cap `type(uint256).max`; a recorded (lapsed) lock ends, its whole escrow goes to `pendingBurn` and `lockEndedAt = block.timestamp` (no lock recorded: nothing written); `_settle()` |

- **The gate only ever burns from `address(this)`.** NFTMinterV2's `burn(holder, ...)` checks no
  approval and no pause, so no function takes a holder / from address to burn from, and a third
  party's NFTs are never touched (pinned for every entry point by
  `test_Security_everyEntryPoint_thirdPartiesUntouched`). Before story 043 the rule was "only ever
  from `msg.sender`"; the gate now burns only NFTs that were already transferred to it.
- Every reservation (new or extended) must be `<= maxReservedSteps` and `< maxFreePerBatch` (read
  live from the minter), and must be live at birth: the hook reverts `StepLock__WouldBeLapsed`
  rather than escrow into a lock the pot has already passed. Any revert in the hook reverts the
  holder's transfer, so a refused lock never strands NFTs.
- Minting early ends the lock: the holder pays one NFT per free NFT delivered and the undelivered
  steps' NFTs are refunded (§11.6), but the undelivered steps themselves are forfeit to the public.
  A holder batch that reverts (`NoDiscountAvailable` below one step, `TotalMismatch`, ...) rolls back
  the gate's claim and its accounting, so the lock and its escrow survive.
- At a (metered) lapse the public, the former holder included, may mint the whole pot (accepted
  natural sniping race, see above), and the lapsed lock's **whole escrow is forfeited and burned**.
- `clearLock()` (owner) ends a recorded lock and sets `lockEndedAt` (starting the relock cooldown,
  §11.2). A **live** lock
  (`potSteps() <= reserved`) **refunds its escrow** to the holder (owed, collected with `withdraw`;
  the compulsory NFT stays burned). A **lapsed** lock (`potSteps() > reserved`) **forfeits** its
  whole escrow, exactly as a public batch would (story 044), but only when the holder could have
  claimed (story 045, below).
- **Could-have-claimed rule (story 045, human ruling 2026-12-01).** Escrow is forfeited only when the
  lapse is PROVEN and the holder COULD have claimed; anything unknown or blocked refunds. On the batch
  path a minter pause **freezes the lapse figure** (§11.4), so time spent paused can never lapse a
  lock: a lock live at the pause is live at the unpause, and the holder's first post-unpause batch
  is a claim. On the clear path `clearLock()` forfeits only when `minter.potSteps()` succeeds and is
  `> reserved`, `!minter.paused()`, `minter.lockGate() == address(this)` and `!nftMinter.paused()`;
  otherwise it refunds (§11.6). Audit pns29l4, pns35l1, pns35f1, pns31l1 (clear path).

### 11.2 Relock cooldown (story 046; replaced the gap rule D2)

After **any** lock ends, by the holder's claim, by a public batch that ends a lapsed lock, or by
`clearLock()`, the gate records `lockEndedAt = block.timestamp`. A **new** lock, by anyone (the
previous holder included), reverts `StepLock__RelockCooldown(allowedAt)` while
`block.timestamp < allowedAt`, where `allowedAt = relockAllowedAt() = lockEndedAt +
relockCooldownHours * 1 hours`; it succeeds at exactly `allowedAt`. `relockAllowedAt()` is 0 before
the first lock end, and the first-ever lock is never blocked. A public batch with no lock recorded
writes nothing. The check sits in the admission sequence exactly where the gap rule's did (after
`LockRecorded`, new locks only), so **extending a live lock is never blocked**. A lapsed lock still
stays recorded, and `lock` reverts `StepLock__LockRecorded` until a public batch or `clearLock`
ends it.

The owner sets `relockCooldownHours` in whole hours within `[MIN_RELOCK_COOLDOWN_HOURS,
MAX_RELOCK_COOLDOWN_HOURS]` = `[1, 168]` (`setRelockCooldownHours`, `RelockCooldownSet(previous,
current)`, `StepLock__RelockCooldownOutOfRange(hours_)`); it is a constructor argument too (the
deploy default is 1). 0 is refused because it would restore same-transaction claim-and-relock; 168
(one week) refuses typos. The setter is not gated by pause or `enabled`. A change applies at once,
including to a cooldown already running: the gate stores `lockEndedAt`, not a deadline, so
shortening opens a running cooldown early and lengthening extends it (beta tuning, R3). The
cooldown is global, not per holder, because a per-holder cooldown falls to a second wallet (claim
from A, relock from B in the same bundle) (R4). A lapse starts it too, so the rule is uniform (R2).

**This closes audit run 29 L-01 (`pns29l1`).** The gap rule it replaced never stopped a holder from
claiming and relocking in one transaction: a contract could claim, top the raw pot up so its own
next batch was public, run that "public" batch (clearing the flag) and lock again, all atomically.
Because the cooldown is time-based and is at least one hour, no new lock can happen in the
transaction, or the block, that ended a lock. Pinned by
`StepLockGateRelockCooldownRegressionTest` (`test_SmartWallet_claimAndRelock_sameTx_revertsRelockCooldown`,
`test_Pns29l1_claimTopUpPublicBatchRelock_sameTx_revertsRelockCooldown`,
`test_SameBlock_secondWallet_revertsRelockCooldown`) and the escrow invariant
`invariant_6_newLockRespectsRelockCooldown`.

**Accepted residual risks (not fixed):** the reopening at `allowedAt` becomes a priority-fee race
that the UI and every bot can aim at (the time is public); no public step is guaranteed between two
locks if one party keeps winning that race (raising the cooldown is the lever); `block.timestamp`
drift of seconds is negligible against a cooldown of at least one hour.

### 11.3 `enable()` guard (§6, D8)

`enabled` is false at deploy and every lock (transfer to the gate) reverts `StepLock__NotEnabled` until the owner calls
`enable()`, which reverts unless, over the accepted indices' `configs(i).price`:

- at least one index is accepted (`StepLock__NoAcceptedIndices`);
- `min > 0` and `(max - min) * 10_000 <= maxPriceSpreadBps * min` (`StepLock__PriceSpread`);
- the step price `configs(minter.dispatcherIndex()).price` is strictly above `max * 1e12`
  (`StepLock__NoMargin`);
- last, the minter consults this gate: `minter.lockGate() == address(this)`, else
  `StepLock__NotActiveGate(active)` (story 039, `pns29m1`). Call `setLockGate(gate)` on the minter
  before `enable()`.

The protocol NFTs are priced in USDC (6 dp) and the step in USDS (18 dp), hence the `1e12`
normalisation. The scale is a constant: re-pointing a protocol index to a dispatcher with other
prime-token decimals would need a new gate. The price checks run only at `enable()`, never on a
lock; a `disable()` / `enable()` cycle re-checks. The active-gate check is the exception: it runs
at `enable()` and on every lock (§11.4). `disable()` is never checked, so an unwired gate can
always be switched off.

### 11.4 Admin state never bricks the minter

`authorize` is minter-only and NOT gated by pause or `enabled`: pausing (PauserV2 hybrid, the
receive hooks only, i.e. new locks and extensions) or disabling the gate stops new locks but keeps
enforcing a live lock and lets every batch through otherwise. `settle()` and `withdraw()` are not
paused by the gate's own pause. To stop all batches, pause the minter; to drop lock enforcement,
`clearLock()` or `setLockGate(address(0))` on the minter.

**Minter pause freezes the lapse (story 045, audit pns29l4).** `batchMint` is `whenNotPaused`, but
`NudgeStreamerV2` keeps metering into the pot during a minter pause, and PauserV2's `pause()` is
permissionless for a 1000 EYE burn. Before story 045 anyone could therefore pause the minter, wait
for the stream to pass a live reservation, and have the first post-unpause batch (or an owner
`clearLock`) forfeit an innocent holder's escrow. Now:

- `pause()` first credits pre-pause delivery (flush the discount-token stream, credit
  `totalStreamed`), each call in its own try/catch, so `pause()` can never revert because of the
  streamer (PauserV2 does not catch a `pause()` failure). A skipped credit (streamer revert, gas
  starvation by the caller of `PauserV2.pause()`) leaves that delivery unmetered: the lapse figure
  only gets lower, which favours the holder (and delays the public subsidy; accepted).
- While paused, `_creditStreamed()` advances the checkpoint WITHOUT crediting, and the metered view
  is `(streamedPotUSDC, 0)`. So `potSteps()`, `batchPotSteps()` and the `previewBatchFor` gate input
  are constant through the pause, whatever third parties do (`collectNudge`, `sweepUnmetered`,
  `rescueFromStream`, `setNudgeStreamer`, `setDiscountToken`, `rescueERC20` all keep the accounting
  consistent: nothing delivered while paused is ever metered).
- `unpause()` settles the paused-period stream to the minter (`pullPendingStream`) and re-checkpoints
  to `totalStreamed` without crediting; settling first keeps `totalStreamed >= checkpoint`. Metering
  resumes from that moment. The paused-period USDC is unmetered raw balance, which the next
  `sweepUnmetered` (>= 1 USDC, run by every `batchMint` and lock) returns to the stream, restarting its
  window: delayed, not lost. If either call fails, `unpause()` reverts
  `BatchMint__UnpauseSettleFailed` (fail closed: PauserV2's try/catch emits `UnpauseFailed` and the
  minter stays paused), because unpausing over an un-settled paused-period stream would let the next
  batch credit it. Recovery: the owner repoints or unsets `nudgeStreamer` while paused, then unpauses.
- No new storage: everything keys off OZ `paused()`.
- **Residual (not covered on the batch path).** An NFTMinterV2 pause, a per-index `disabled` flag or a
  dispatcher pause also blocks `batchMint`, but the Lockable minter never observes those transitions,
  so the lapse figure keeps rising through them and the first post-resume public batch can still
  forfeit. `clearLock()` refunds while `nftMinter.paused()` (covered); `disabled` and dispatcher
  pauses are not. **Safe config:** PauserV2 must pause the Lockable minter together with NFTMinterV2
  and the dispatchers, so any operational halt also freezes the lapse. Transition hooks in contracts
  this repo does not own were rejected; an evaluation-time `INFTMinterV2.paused()` check in the
  credit path was not added (it cannot recover the interval already spent paused, so it would only
  half-fix the case and costs bytes in a minter near EIP-170).

**Unset and repoint (story 039, audit run 29 M-01 `pns29m1`).** Before story 039 the gate never
checked that the minter consults it: after `setLockGate(address(0))` or a repoint to a new gate, the
old gate stayed enabled and kept burning NFTs for reservations nobody enforced, and the next public
batch took the reserved steps. Now a lock reverts `StepLock__NotActiveGate(active)` unless
`minter.lockGate() == address(this)`, checked right after `enabled` (so `StepLock__NotEnabled` takes
precedence) and before any state change or burn. An unset or repoint therefore makes the old gate
refuse new locks on its own. `authorize` carries no such check: the minter only ever calls its active
gate.

- **Good practice:** still `disable()` (or `pause()`) the old gate when unwiring it, so its own state
  says it is closed and front-ends reading `enabled()` / `paused()` stop offering it.
- **Stale-lock caveat:** a lock the old gate recorded BEFORE the unset/repoint stays recorded there,
  with its escrow.
  The new gate does not enforce it, so its holder's reservation is lost; and if the minter is later
  pointed BACK to the old gate, that record is enforced again (it may lock out the public, or lapse,
  against the pot at that time). Resolve any live lock first, through the holder's claim or
  `clearLock()`, before unwiring a gate. Story 045 (pns31l1, clear path): `clearLock()` of a stale
  lock on a gate the minter no longer consults always REFUNDS, since the holder cannot claim through
  it.

### 11.5 Parameters

All owner parameters are constructor arguments (no silent defaults): the ERC1155 `nftToken`
(story 043; production passes the NFTMinterV2 address, since NFTMinterV2 is itself the ERC1155,
and the phStaging2 deploy must assert `nftToken == nftMinter`; tests pass a separate mock), accepted
indices (rejecting 0 and the step index), `maxReservedSteps` (below `maxFreePerBatch`; lowering it
keeps an existing reservation but blocks extension), `maxPriceSpreadBps`, and (story 046, the LAST
argument) `relockCooldownHours_` within `[1, 168]` (§11.2). The plan's D1 values are 1/2/3, 10 and
10, and the relock-cooldown plan's deploy value is 1 hour; the phStaging2 deploy scripts pass them. Runtime size in this repo's build
(optimizer off): 21,235 bytes after story 046's relock cooldown (3,341 bytes of margin; 20,825 after
story 045, 20,291 after story 044's lapsed-clear forfeit, 19,773 after story 043's
escrow, 11,335 after story 039). Deploy profile (optimizer on, 10,000 runs, via_ir): 16,397 bytes
after story 046 (16,117 after story 045) (§10.5).

### 11.6 Escrow, claim / lapse / clear accounting, settle, withdraw (story 043)

**Why escrow, and why only a claim refunds.** Before story 043 a lock burned all `steps` NFTs at
deposit: locking 10 and claiming when the pot held 2 burned 10 NFTs for 2 discounted ones. Escrow
fixes that for the holder who claims. A lapse must NOT refund, though: if it did, a holder could lock
the maximum for the cost of one NFT, let it lapse, and race the public for the whole `reserved + 1`
pot, so lapsing would be strictly cheaper than claiming and protocol burns per lapse would fall from
`n` to 1. With lapse-forfeit a lapse is the holder's worst outcome, so holders claim. Blocking other
lockers still costs about one NFT per step the lock holds back. A lapse refunds nothing, whether a
public batch or `clearLock` ends it (story 044): otherwise an owner clear of a lapsed lock would
hand the holder the refund the lapse already took away.

**Lock (receive hooks).** `onERC1155Received` / `onERC1155BatchReceived` (OZ `ERC1155Holder`,
`whenNotPaused`, `nonReentrant`) route to one internal lock, in this order:

1. `msg.sender == nftToken`, else `StepLock__WrongToken(msg.sender)`. Anyone can call a hook
   directly with a forged `from`; this check is what stops a fake lock.
2. `from != address(0)` (`StepLock__MintRejected`: a mint to the gate is never a lock) and
   `operator == from` (`StepLock__OperatorNotHolder`: an approved operator, a marketplace or helper,
   cannot lock someone else's NFTs). The holder is `from`.
3. Every id accepted (`StepLock__IndexNotAccepted`), every amount non-zero and `Σ amounts > 0`
   (`StepLock__ZeroSteps`).
4. Story 037's admission sequence, unchanged: `enabled`, active gate (039), `sweepUnmetered` (041),
   live/extend vs new (`Locked`, `LockRecorded`, `RelockCooldown` (story 046, new locks only; it
   took the gap rule's slot)), `ExceedsMaxReserved`,
   `ExceedsMaxFreePerBatch`, the `batchPotSteps` backstop (041/042), the metered `WouldBeLapsed`.
5. Effects: the lock and the escrow.
6. A **new** lock burns one NFT of `ids[0]` from the gate's own balance; this burn must succeed, or
   the whole transfer reverts. The UI therefore chooses which index pays the compulsory burn. An
   **extension** escrows everything and burns nothing.

**Claim.** The holder's own `batchMint` delivers `k` free NFTs. In `authorize` the gate moves
`k - 1` NFTs from escrow to `pendingBurn`, in **ascending index order** (EYE before SCX before FLX,
so FLX, index 3, is burned last and refunded most), and the rest of the escrow to
`owed[holder][id]`. With the compulsory NFT that makes exactly `k` burned. `LockClaimed(holder,
reserved, potSteps, k, refunded)`.

**k rule.** The minter never reports `free` back to the gate, so the gate reproduces it:
`k = min(minter.batchPotSteps(), reserved, minter.maxFreePerBatch())`, read inside `authorize` (after
the batch's sweep, flush and credit). The minter mints `free = min(potFree, maxFreePerBatch,
lockCap = reserved)`, and `batchPotSteps()` is exactly the pot `potFree` is sized from: the metered
pot with a streamer set (where it equals the `potSteps` argument, story 042) and the **raw** pot with
no streamer (where the metered `potSteps` can be smaller than `potFree`). Including
`maxFreePerBatch` covers the owner lowering it below a live reservation. The integration tests pin
`k == free` in all three cases (`test_KPin_a/b/c_*`), so no no-streamer lock guard and no minter
change was needed.

**Lapse.** A public batch that ends a lapsed lock moves the **whole** escrow to `pendingBurn`
(`LockLapsed(holder, reserved, potSteps, forfeited)`). Nothing is owed.

**Clear.** `clearLock()` reads `minter.potSteps()` in a try/catch and uses the same live/lapsed
test as `lockInfo()` and the hooks (`potSteps == reserved` is live). It **forfeits only if all** of
these hold (story 045, could-have-claimed rule): the `potSteps()` read succeeded and is `> reserved`;
`!minter.paused()`; `minter.lockGate() == address(this)`; `!nftMinter.paused()`. Otherwise it
**refunds**: the whole escrow moves to `owed[holder]` (`LockCleared(holder, reserved, refunded)`) and
the compulsory NFT stays burned. That covers a live lock (the holder did nothing wrong), a reverting
`potSteps()` (**refund-on-revert**, human ruling 2026-12-01, settling story 044's open Concern and
audit F-01 pns35f1 / L-01 pns35l1: `potSteps()` can revert on dependencies unrelated to lapse such as
`psm.gem()` or `mintDebtHook.ratio()`), the `potSteps()` 0 sentinel (reads as live; pns29l2
deliberately untouched), a paused minter or NFTMinterV2 (the holder cannot claim; this includes a
lock that lapsed BEFORE the pause, since an unpaused public batch still forfeits it later), and an
unwired or repointed gate. A forfeit moves the whole escrow to `pendingBurn`, emits `LockLapsed(holder,
reserved, potSteps, forfeited)` (with the `potSteps` that proved the lapse) and then
`LockCleared(holder, reserved, 0)`, and `_settle()` tries the burns in the same transaction. A
failed burn stays pending (`BurnDeferred`) for `settle()`, and the clear never reverts on it. A
broken minter view refunds rather than bricking the owner's lever; `paused()` / `lockGate()` /
`nftMinter.paused()` are plain getters on immutable contracts, called directly (their failure would
revert the clear, never forfeit). Accepted: the owner can force a refund of a genuinely lapsed lock
(e.g. gas-starving the `potSteps()` call); owner-only, holder-favouring, nobody gains. `lockInfo()`
still reverts whenever `potSteps()` reverts (consumers depend on its shape); `clearLock` is safe
regardless. `clearLock` is `nonReentrant` (shared guard). Both branches set `lockEndedAt`, starting
the relock cooldown (story 046; before it, both set the gap-rule flag). No event signature changed.

**Settle.** `authorize` only does accounting and then runs an internal `_settle()` that tries each
pending index's `nftMinter.burn(address(this), id, amount)` in its own try/catch. Success zeroes it
(`Settled(id, amount)`); failure leaves it pending (`BurnDeferred(id, amount)`), so a failing burn,
e.g. the gate's burner right revoked, can never block a mint. It is deliberately NOT
`try this.settle()`: `authorize` holds the reentrancy guard, so that self-call would always fail
and be swallowed. `settle()` is the same routine, public, permissionless and idempotent (a no-op with
nothing pending), and burns only the gate's own balance, so the caller has no influence over what is
burned. Pending burns carry over: a lapse whose burn was deferred is burned by whichever later
`authorize` or `settle()` succeeds first, e.g. inside the next holder's claim transaction. The loops
are bounded by the distinct ids escrowed or pending (the small accepted set); an id stays pending
even after it is un-accepted.

**Withdraw.** `withdraw(ids)` pays `msg.sender` everything owed for `ids` in one
`safeBatchTransferFrom` (owed zeroed and `totalOwed` decremented first; `StepLock__NothingOwed` when
nothing is owed; a duplicated id pays once). It is **pull only**: no function ever pushes NFTs to a
holder, because the receiver hook is attacker code. A holder contract whose hook reverts blocks only
its own withdrawal. Hooks, `authorize`, `settle` and `withdraw` share one reentrancy guard.

**Accounting and rescue.** For every id, at all times, `balanceOf(gate, id) == escrow + pendingBurn
+ totalOwed` (view `accounting(id)`; other views: `escrow()`, `escrowOf(id)`, `owed(holder, id)`,
`pendingBurn(id)`, `pendingBurnIndices()`, `totalOwed(id)`). Pinned by the handler-based invariant
suite `test/StepLockGateEscrowInvariant.t.sol` (per-id accounting; deposited == burned + escrow +
pending + owed + withdrawn; a claim burns exactly the `free` it delivered and a lapse refunds
nothing; no actor's balance moves except by their own transfers). There is **no NFT rescue of any
kind**: every NFT the gate holds is escrow, pending burn or owed, and the hooks reject everything
that is not a valid lock, so stray NFTs cannot arrive. `rescueERC20(token, to, amount)` (owner,
`SafeERC20`) exists for stray ERC20s only and rejects `to == address(0)` and `to == owner()`.

**Worked examples.** Lock 1: 1 burned. Lock 2, claim in period 1: 1 burned, 1 returned. Lock 4,
claim in period 2: 2 burned, 2 returned. Lock 10 and lapse: 10 burned. A previous holder lapsed 5
(its 4 forfeits deferred), you lock 7 and claim 7: your claim transaction's settle burns the old 4
and your 6, 12 in total across both locks.

**UI impact.** Locking is `nft.safeBatchTransferFrom(user, gate, ids, amounts, "")` (put the index
that should pay the compulsory burn first) instead of `gate.lock(index, steps)`, plus
`gate.withdraw(ids)` after an early claim or a `clearLock` of a live lock (a lapsed lock that is
cleared owes nothing: it shows `LockLapsed` then `LockCleared(..., 0)`).

## 12. NudgeStreamerV2 (story 038)

`src/NudgeStreamerV2.sol` is a hand-maintained copy of `NudgeStreamer` (deployed
on mainnet at `0xF7e26179D6971985107AF66b078932D6484eBEAA`, frozen: `src/NudgeStreamer.sol` and
`src/INudgeStreamer.sol` are not modified) with one addition, exposed through
`src/INudgeStreamerV2.sol`:

```solidity
mapping(address => mapping(address => uint256)) public totalStreamed; // batchMinter => token => cumulative
```

`_settle` increments `totalStreamed[recipient][token]` by the settled amount, before the transfer.
`_settle` is the single choke point for every outbound stream transfer, reached from
`pullPendingStream`, from a **permissionless** `collectNudge` (which settles to the minter before
the deposit) and from the owner's `registerStream`. The counter never decreases.

**Why it exists (audit run 29 H-01).** §11.1 defines lapse on metered inflow. Measuring the
minter's balance around its own `pullPendingStream` would miss settles triggered by a donor's or a
griefer's `collectNudge`, so lapse would run late, and a holder could keep a lock alive indefinitely
with repeated `collectNudge(minter, usdc, 1 wei)` calls. Checkpointing the counter meters exactly,
whoever triggers the settle.

**How the lockable minter uses it.**

- `streamedPotUSDC` is the metered pot. `_creditStreamed()` runs in `batchMint` right after the
  flush: `streamedPotUSDC += totalStreamed(this, discountToken) - checkpoint`, then re-checkpoints.
  `rescueERC20` on the discount token credits too, before its debit.
- Debits saturate: after a batch by `reservedUSDC` (story 042: exact with a streamer set, since the
  batch is sized from the metered pot; it can only saturate in no-streamer mode), and on a
  discount-token rescue by the part of `amount` above the unmetered pot (story 042: unmetered USDC
  is rescued first; it was metered first). `buyAndBurn` moves only the reserve and leaves it unchanged.
  `streamedPotUSDC <= availablePotUSDC()` always holds
  (`invariant_StreamedPotNeverExceedsPot`), and the lapse read takes `min()` with the pot anyway.
- `setDiscountToken` resets `streamedPotUSDC` to 0 and re-checkpoints to the new token. With the
  current token it is a no-op (story 041, guard (e)).
- **The sweep (story 041, `pns30m1`).** Unmetered pot `balance - pendingBuyUSDC - metered` of at
  least `SWEEP_FLOOR_USDC` (story 042: 1 USDC raw; was one step) is deposited into this streamer with `collectNudge(minter, discountToken, excess)`
  by `sweepUnmetered()` (at `batchMint` entry, at the start of every `StepLockGate` lock, or by anyone).
  `collectNudge`'s own settle pays the minter first and advances `totalStreamed`, which the minter
  credits before and after the deposit, so nothing is double-counted. The sweep reads the new
  `streams(minter, token)` getter (story 040) to skip an unregistered stream rather than revert.
  Afterwards raw and metered pots differ by less than `SWEEP_FLOOR_USDC`, and batches never spend
  the difference (`invariant_RawMinusMeteredBelowSweepFloor`, story 042). Mistakenly transferred USDC is refunded from the
  stream buffer with `rescueFromStream` (never to the owner), not from the minter.
- `setNudgeStreamer` credits whatever the old streamer settled, then checkpoints the new
  streamer's current `totalStreamed` **without crediting that jump** (that jump, and any old-streamer
  residue, is unmetered pot that the next sweep moves into the new streamer's stream). It probes the new streamer for
  `totalStreamed`, so a V1 `NudgeStreamer` reverts at configuration time rather than inside every
  `batchMint`. `address(0)` stays allowed (streams off).

**The lockable minter requires V2.** V1 stays live for the other minters that use it; nothing about
V1 changes. Deploying V2, registering streams, repointing donors and migrating the buffer still held
by V1 for the old minter (routed through V2's `collectNudge` so it counts as metered as it streams
out) are phase-2-staging's job (phStaging2:141/142), not this repo's.

The ported suite `test/NudgeStreamerV2.t.sol` reruns every V1 behaviour test against V2 and adds
the counter tests. V2 keeps the `NudgeStreamer__` error names and the event set unchanged, so donors
decode reverts and indexers read events identically against either version.
