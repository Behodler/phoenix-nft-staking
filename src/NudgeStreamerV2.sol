// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {INudgeStreamerV2} from "./INudgeStreamerV2.sol";

/// @dev Minimal local view of the multi-token BatchMinter's nudge whitelist.
///      `registerStream` calls `isNudgeToken` on the target to enforce, in one
///      check, both "the token is on that batchMinter's whitelist" and "the
///      target is actually a MultiToken batchMinter" (a non-multitoken address
///      does not implement this and the call reverts).
interface IMultiTokenNudgeWhitelist {
    function isNudgeToken(address token) external view returns (bool);
}

/// @title  NudgeStreamerV2
/// @notice Hand-maintained copy of `NudgeStreamer` (deployed, frozen source) with
///         these additions:
///
///         1. `totalStreamed`, a cumulative per-`(batchMinter, token)` counter
///            incremented in `_settle` — the single choke point for every
///            stream transfer to a minter. It exists for audit run 29 H-01
///            (`pns29h1`): `BatchNFTMinterNudgeDiscountLockable` decides step-lock
///            lapse from METERED inflow only, and a balance bracket around its own
///            `pullPendingStream` would miss settles triggered by a third-party
///            `collectNudge` or an owner `registerStream`. Checkpointing this
///            counter meters exactly, whoever triggers the settle.
///
///         2. A per-token RESTART MINIMUM, `minRestart[token]` (audit run 30 M-01
///            `pns30m1` guard (b); closes L-01 `pns30l1`). `collectNudge` always
///            credits a deposit to the buffer, but recomputes `rewardPerSecond`
///            (restarting the window) only when the deposit is at least
///            `minRestart[token]`, or through one of two escapes: the stream is
///            idle (`rewardPerSecond == 0`), or the buffer was empty before the
///            deposit (a drained stream keeps its stale rate). A sub-minimum
///            deposit into a live stream is released at the CURRENT rate, so the
///            stream simply runs longer. Without this, anyone could call
///            `collectNudge(minter, token, 1)` repeatedly and turn linear release
///            into exponential decay. Default `0` restarts on every deposit, the
///            original behaviour.
///
///         3. `hasStream[token]`, set in `registerStream` and never cleared, and
///            two owner rescues (`pns30m1` guard (d)). `rescueFromStream` refunds
///            part of one named stream's undistributed buffer, e.g. a mistaken
///            transfer the Lockable minter swept into the stream; it settles
///            first and never recomputes the rate, so the stream just ends
///            sooner. `rescueERC20` recovers tokens that have NEVER been streamed
///            here and reverts for any `hasStream` token, so a streamed token
///            leaves only through a stream or through `rescueFromStream` against a
///            named buffer, and a rescue can never take a sibling stream's
///            backing. Neither rescue will ever pay `owner()`. A
///            `rescueFromStream` while a step-lock is live shrinks the buffer that
///            lock's lapse depends on, so it EXTENDS the lock; prefer `clearLock()`
///            first.
///
///         Everything else (buffer cap, `min(received, amount)` crediting,
///         snapshot placement, the original errors and events) is unchanged; the
///         `NudgeStreamer__` error prefix is kept on purpose so donors decode
///         reverts identically against either version.
///
///         Original `NudgeStreamer` description follows.
///
///         Buffers bursty donations per `(batchMinter, token)` and streams them
///         linearly to zero over a configured `duration`, so that whoever calls
///         `batchMint` right after a burst can no longer capture a
///         disproportionate share of the reward pot.
///
///         The linear-depletion math is ported from phlimbo's `PhlimboV2`
///         (`collectReward`/`_updatePool`), dropping the per-share accumulator —
///         a stream here is a flat per-`(batchMinter, token)` buffer, not a
///         pool of shares. The load-bearing invariant carried over from V2 is
///         **recompute-`rewardPerSecond`-on-deposit-only**: the rate is
///         recomputed solely in `collectNudge` (a deposit; in V2 only at or above
///         `minRestart` or via its two escapes) and `registerStream`,
///         and NEVER on a flush/settle (`pullPendingStream`) or a view read.
///         V1's bug was resetting the streaming window on every touch; doing so
///         here would stretch depletion indefinitely.
///
///         Two flows, with distinct `msg.sender` semantics:
///         - `collectNudge(recipientBatchMinter, token, amount)` — a DONOR
///           (`msg.sender`) replaces its old `transfer(batchMinter, amount)`:
///           the streamer settles any accrued stream to the recipient, pulls
///           `amount` into the buffer, and recomputes the rate (subject to
///           `minRestart`).
///         - `pullPendingStream(token)` — a BATCHMINTER (`msg.sender`, which is
///           also the implicit recipient) flushes its own accrued stream just
///           before it snapshots its balances. No rate recompute.
///
/// @dev    `PRECISION = 1e18` is an internal fixed-point multiplier, NOT a
///         decimal normalization. It cancels out
///         (`rewardPerSecond = buffer * 1e18 / duration`, then
///         `accrued = rewardPerSecond * elapsed / 1e18 = buffer * elapsed / duration`)
///         so every buffer value and transfer is in the token's NATIVE units;
///         6-dp (USDC) and 18-dp tokens both work unchanged. The scaling exists
///         only to stop `buffer / duration` truncating to zero for small-decimal
///         tokens over long windows. Integer division floors settled amounts;
///         leftover dust stays in the buffer and streams out later — dust always
///         accrues in the protocol's favour.
///
///         That direction holds at the credit site too, and by construction
///         rather than by convention. `collectNudge` credits the MEASURED
///         receipt capped at the quoted amount, so a taxed token credits less
///         than was sent (never more), and a token that pushes extra balance in
///         during the pull leaves the surplus as uncredited idle balance. The
///         resulting invariant — `Σ buffer_i <= balanceOf(this)` over every
///         pair on one token — is what makes the per-stream cap in `_accrued`
///         affordable out of the pooled per-token balance.
contract NudgeStreamerV2 is INudgeStreamerV2, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Internal fixed-point multiplier for the per-second rate. See the
    ///         contract-level note: this is NOT decimal normalization.
    uint256 public constant PRECISION = 1e18;

    /// @notice One buffer per `(batchMinter, token)`.
    /// @param duration        Streaming window in seconds. `0` == unregistered.
    /// @param buffer          Undistributed tokens held for this pair (native units).
    /// @param rewardPerSecond Depletion rate, scaled by `PRECISION`.
    /// @param lastUpdate      Timestamp of the last settle.
    struct Stream {
        uint256 duration;
        uint256 buffer;
        uint256 rewardPerSecond;
        uint256 lastUpdate;
    }

    /// @notice `batchMinter => token => Stream`.
    mapping(address => mapping(address => Stream)) public override streams;

    /// @notice `batchMinter => token => cumulative amount settled to batchMinter`.
    ///         Never decreases. Incremented in `_settle` before the transfer.
    mapping(address => mapping(address => uint256)) public override totalStreamed;

    /// @notice `token => minimum deposit (native units) that restarts the window`.
    ///         Smaller deposits are credited in full but leave `rewardPerSecond`
    ///         unchanged, unless the stream is idle or its buffer was empty.
    ///         Default `0` == restart on every deposit (legacy behaviour). Set
    ///         per deployment by the owner, e.g. `1e6` (1 USDC) for USDC.
    mapping(address => uint256) public override minRestart;

    /// @notice `token => true` once any stream has been registered for it. Never
    ///         cleared. Bars `rescueERC20` for that token.
    mapping(address => bool) public override hasStream;

    error NudgeStreamer__NotRegistered();
    error NudgeStreamer__ZeroDuration();
    error NudgeStreamer__ZeroAmount();
    /// @notice A non-zero `amount` delivered nothing into custody (100%-tax or
    ///         confiscatory token). Deliberately distinct from
    ///         `NudgeStreamer__ZeroAmount` — that is a caller passing zero,
    ///         this is a token that ate the whole transfer. Different operator
    ///         mistakes, different remedies.
    error NudgeStreamer__ZeroReceived();
    error NudgeStreamer__NotWhitelisted(address batchMinter, address token);
    /// @notice A rescue named `address(0)` as recipient.
    error NudgeStreamer__ZeroRecipient();
    /// @notice A rescue named `owner()` as recipient. The owner never receives funds.
    error NudgeStreamer__RecipientIsOwner();
    /// @notice `rescueFromStream` asked for more than the stream's (settled) buffer.
    error NudgeStreamer__ExceedsBuffer(uint256 amount, uint256 buffer);
    /// @notice `rescueERC20` on a token that has (or had) a registered stream.
    error NudgeStreamer__StreamedToken(address token);

    /// @notice Emitted when a stream is (re-)registered for a `(batchMinter, token)`.
    event StreamRegistered(
        address indexed batchMinter, address indexed token, uint256 duration, uint256 rewardPerSecond
    );

    /// @notice Emitted whenever accrued stream is settled and transferred to the batchMinter.
    event Streamed(address indexed batchMinter, address indexed token, uint256 amount);

    /// @notice Emitted when a donor tops up a stream's buffer.
    event NudgeCollected(
        address indexed batchMinter,
        address indexed token,
        address indexed donor,
        uint256 amount,
        uint256 rewardPerSecond
    );

    /// @notice Emitted when the owner sets a token's restart minimum.
    event MinRestartSet(address indexed token, uint256 minRestart);

    /// @notice Emitted when the owner refunds part of a stream's buffer.
    event StreamRescued(address indexed batchMinter, address indexed token, address indexed to, uint256 amount);

    /// @notice Emitted when the owner recovers a never-streamed token.
    event ERC20Rescued(address indexed token, address indexed to, uint256 amount);

    constructor(address initialOwner) Ownable(initialOwner) {}

    /// @notice Register (or re-register) the stream for `(batchMinter, token)`.
    /// @dev    `onlyOwner`. Requires `duration > 0` and that `token` is on
    ///         `batchMinter`'s nudge whitelist — the `isNudgeToken` call also
    ///         reverts for non-multitoken targets, which is the structural
    ///         "only MultiToken batchMinter can be registered" guard. Any
    ///         pre-existing accrual is settled at the OLD rate before the window
    ///         is reset, mirroring phlimbo's `setDepletionDuration`.
    function registerStream(address batchMinter, address token, uint256 duration) external override onlyOwner {
        if (duration == 0) revert NudgeStreamer__ZeroDuration();
        if (!IMultiTokenNudgeWhitelist(batchMinter).isNudgeToken(token)) {
            revert NudgeStreamer__NotWhitelisted(batchMinter, token);
        }

        Stream storage s = streams[batchMinter][token];
        // Set before any buffer can exist for `token`: no deposit is possible
        // until a stream is registered (`collectNudge` reverts NotRegistered).
        hasStream[token] = true;

        // Settle any accrued stream (re-registration) at the OLD rate first.
        _settle(s, batchMinter, token);

        s.duration = duration;
        // Recompute the rate over the FULL new window from now. This is one of
        // the only two recompute sites (the other is `collectNudge`).
        s.rewardPerSecond = (s.buffer * PRECISION) / duration;
        s.lastUpdate = block.timestamp;

        emit StreamRegistered(batchMinter, token, duration, s.rewardPerSecond);
    }

    /// @notice Donor-facing deposit (`msg.sender` = donor). Settles the accrued
    ///         stream to `recipientBatchMinter` at the OLD rate, pulls `amount`
    ///         from the donor into the buffer, then recomputes the rate.
    /// @dev    `nonReentrant`. Checks-effects-interactions: the settle updates
    ///         `buffer`/`lastUpdate` before its transfer, and the deposit pulls
    ///         funds before recomputing the rate. Mirrors phlimbo's
    ///         `collectReward` (which calls `_updatePool` before adding funds).
    function collectNudge(address recipientBatchMinter, address token, uint256 amount) external override nonReentrant {
        Stream storage s = streams[recipientBatchMinter][token];
        if (s.duration == 0) revert NudgeStreamer__NotRegistered();

        // Settle at the OLD rate before the new funds land.
        _settle(s, recipientBatchMinter, token);
        // Measured AFTER the settle: a stream that drained inside `_settle` has
        // an empty buffer here even though its stale rate is non-zero.
        uint256 bufferBeforeDeposit = s.buffer;

        if (amount == 0) revert NudgeStreamer__ZeroAmount();

        // --- Credit what ARRIVED, not what was quoted. ---
        //
        // The streamer holds ONE pooled balance per token across every
        // `(batchMinter, token)` pair, while `_accrued`'s cap is per stream.
        // Crediting the quoted `amount` for a fee-on-transfer / taxed /
        // reflection token therefore pushes `Σ buffer_i` above
        // `balanceOf(this)`: whichever pair settles first is paid its full
        // over-stated buffer out of the shared balance and a sibling pair's
        // `pullPendingStream` reverts — which bricks `batchMint`, since it
        // loops `pullPendingStream` over the whole whitelist in one tx.
        //
        // SNAPSHOT PLACEMENT IS LOAD-BEARING. `heldBefore` is read HERE, after
        // `_settle` and immediately before the pull. `_settle` performs an
        // OUTBOUND `safeTransfer` when anything has accrued, so a snapshot
        // taken at function entry would span two transfers in opposite
        // directions and net them against each other. Bracketing exactly one
        // transfer is what makes the difference a measurement of that transfer
        // and nothing else. Pinned by
        // `test_collectNudge_snapshotIsTakenAfterSettleNotAtEntry`.
        //
        // The cap is the other half. A bare delta defends only the fee
        // direction; a token that pushes a third party's balance INTO the
        // streamer during the pull (see `test/mocks/MockDonatingOnPullERC20.sol`)
        // would otherwise have that donation credited to this stream.
        // `min(received, amount)` keeps any surplus as uncredited idle balance,
        // which accrues in the protocol's favour. This is the same measurement,
        // for the same two reasons, as the payment-token pull at
        // `BatchNFTMinterMultiToken.sol:584-611`.
        uint256 heldBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(token).balanceOf(address(this)) - heldBefore;
        if (received > amount) received = amount;
        // Distinct from the `amount == 0` check above: that is a caller passing
        // zero, this is a token that delivered nothing from a non-zero request.
        if (received == 0) revert NudgeStreamer__ZeroReceived();

        // Always credited, whatever its size: a sub-minimum deposit is never
        // reverted and never lost.
        s.buffer += received;

        // Canonical recompute site #1: reset the window over the full duration,
        // but only for a deposit of at least `minRestart[token]`, or when the
        // stream is idle (rate 0) or was empty (stale rate over a zero buffer).
        // Otherwise the deposit releases at the CURRENT rate and the stream runs
        // longer by `received / rate` (pns30m1 guard (b), pns30l1).
        // Reads `s.buffer` — do NOT add a parallel derivation from `received`;
        // correcting the credit is what corrects the rate.
        if (received >= minRestart[token] || s.rewardPerSecond == 0 || bufferBeforeDeposit == 0) {
            s.rewardPerSecond = (s.buffer * PRECISION) / s.duration;
        }

        // `amount` carries the CREDITED receipt, which is the value
        // `rewardPerSecond` is derived from. No fifth field: adding one is an
        // event-ABI change that would force downstream indexer regeneration.
        emit NudgeCollected(recipientBatchMinter, token, msg.sender, received, s.rewardPerSecond);
    }

    /// @notice BatchMinter-facing flush (`msg.sender` = batchMinter = recipient).
    ///         Settles the accrued stream and transfers it to `msg.sender`.
    ///         Unregistered streams are a cheap no-op so `batchMint` can loop
    ///         blindly over `getNudgeTokens()`.
    /// @dev    `nonReentrant`. NO rate recompute (mirrors phlimbo's
    ///         `_updatePool`, which never resets the window).
    function pullPendingStream(address token) external override nonReentrant {
        Stream storage s = streams[msg.sender][token];
        if (s.duration == 0) return; // not registered -> no-op

        _settle(s, msg.sender, token);
    }

    /// @notice Set the restart minimum for `token` (native units). `onlyOwner`.
    ///         `0` restores restart-on-every-deposit. Changing it never affects
    ///         what a deposit credits, only whether it restarts the window.
    ///         Story 042 (config coupling): for the discount token of a
    ///         `BatchNFTMinterNudgeDiscountLockable`, `minRestart` MUST be `<=`
    ///         that minter's `SWEEP_FLOOR_USDC` (1 USDC, `1e6`), so every sweep
    ///         restarts the window. Above it, sweeps in `[floor, minRestart)`
    ///         only extend the buffer at the old (possibly dust) rate.
    function setMinRestart(address token, uint256 amount) external override onlyOwner {
        minRestart[token] = amount;
        emit MinRestartSet(token, amount);
    }

    /// @notice Refund `amount` of the undistributed buffer of `(batchMinter, token)`
    ///         to `to` — e.g. a mistaken transfer that the minter swept into the
    ///         stream. `onlyOwner`, `nonReentrant`. Never to `owner()`.
    /// @dev    Settles first: what has already accrued belongs to the minter's pot
    ///         and is paid to it (advancing `totalStreamed`). Then debits the
    ///         buffer, which keeps `Σ buffer_i <= balanceOf(this)`, and can never
    ///         reach a sibling stream's backing. Does NOT recompute the rate —
    ///         that would restart the window (pns30l1); the stream just ends
    ///         sooner. Touches no minter state. A rescue while a step-lock is live
    ///         shrinks the buffer the lock's lapse depends on and so extends the
    ///         lock; prefer `clearLock()` first.
    function rescueFromStream(address batchMinter, address token, address to, uint256 amount)
        external
        override
        onlyOwner
        nonReentrant
    {
        if (to == address(0)) revert NudgeStreamer__ZeroRecipient();
        if (to == owner()) revert NudgeStreamer__RecipientIsOwner();
        Stream storage s = streams[batchMinter][token];
        _settle(s, batchMinter, token);
        uint256 buffer = s.buffer;
        if (amount > buffer) revert NudgeStreamer__ExceedsBuffer(amount, buffer);
        s.buffer = buffer - amount;
        IERC20(token).safeTransfer(to, amount);
        emit StreamRescued(batchMinter, token, to, amount);
    }

    /// @notice Recover `amount` of a token that has NEVER had a stream registered
    ///         here. `onlyOwner`. Never to `owner()`.
    /// @dev    Reverts for any `hasStream` token, so a streamed token (USDC etc.)
    ///         leaves only through a stream or `rescueFromStream`. Accepted cost:
    ///         a streamed token sent straight to this address, not via
    ///         `collectNudge`, is unrecoverable.
    function rescueERC20(IERC20 token, address to, uint256 amount) external override onlyOwner {
        if (to == address(0)) revert NudgeStreamer__ZeroRecipient();
        if (to == owner()) revert NudgeStreamer__RecipientIsOwner();
        if (hasStream[address(token)]) revert NudgeStreamer__StreamedToken(address(token));
        token.safeTransfer(to, amount);
        emit ERC20Rescued(address(token), to, amount);
    }

    /// @notice Accrued-but-unsettled amount for `(batchMinter, token)`, capped by
    ///         the remaining buffer. UI reports this as already landed in the pot.
    /// @dev    View only — never recomputes the rate.
    function pendingStream(address batchMinter, address token) external view override returns (uint256) {
        Stream storage s = streams[batchMinter][token];
        return _accrued(s);
    }

    /// @dev Settle accrued stream for `s` and transfer it to `recipient`.
    ///      Effects (buffer/lastUpdate) precede the interaction (transfer).
    ///      NEVER recomputes `rewardPerSecond`.
    function _settle(Stream storage s, address recipient, address token) private {
        uint256 settled = _accrued(s);
        s.lastUpdate = block.timestamp;
        if (settled > 0) {
            s.buffer -= settled;
            totalStreamed[recipient][token] += settled; // effect before interaction
            IERC20(token).safeTransfer(recipient, settled);
            emit Streamed(recipient, token, settled);
        }
    }

    /// @dev `min(rewardPerSecond * elapsed / PRECISION, buffer)`.
    ///
    ///      READ THE SCOPE OF THIS CAP CAREFULLY. It is a PER-STREAM cap: it
    ///      bounds a single `(batchMinter, token)` pair's payout by that pair's
    ///      own buffer, and it is what stops a large `elapsed` over-accruing.
    ///      It says NOTHING on its own about pooled custody, because the
    ///      streamer holds one balance per token shared across every pair on
    ///      that token. What makes the payout actually affordable is the
    ///      separate invariant
    ///
    ///          Σ buffer_i  <=  IERC20(token).balanceOf(address(this))
    ///
    ///      summed over every `(batchMinter, token)` pair on one token. That
    ///      invariant is established at ONE site — the balance-delta credit in
    ///      `collectNudge`, which credits `min(received, amount)` measured
    ///      across the pull. Credit a quoted amount there instead and the sum
    ///      exceeds custody for any fee-on-transfer token, a first-settling
    ///      pair consumes a sibling's backing, and this cap does not catch it.
    function _accrued(Stream storage s) private view returns (uint256) {
        uint256 elapsed = block.timestamp - s.lastUpdate;
        uint256 accrued = (s.rewardPerSecond * elapsed) / PRECISION;
        uint256 buffer = s.buffer;
        return accrued > buffer ? buffer : accrued;
    }
}
