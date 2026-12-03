// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {ERC1155Holder} from "@openzeppelin/contracts/token/ERC1155/utils/ERC1155Holder.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPausable} from "pauser/interfaces/IPausable.sol";
import {IStepLockGate} from "./interfaces/IStepLockGate.sol";
import {IStepLockMinter} from "./interfaces/IStepLockMinter.sol";

/// @title StepLockGate
/// @notice Escrow protocol NFTs (EYE / SCX / FLX) to reserve upcoming discounted NFTs (story 037,
///         reworked to escrow by story 043).
///
///         LOCK. A holder transfers protocol NFTs of any accepted indices (any mix) to the gate with
///         `nftToken.safeTransferFrom` / `safeBatchTransferFrom`. The receive hook records a lock of
///         `reserved = Σ amounts` upcoming discount steps of the lockable batch minter
///         (`BatchNFTMinterNudgeDiscountLockable`). On a NEW lock exactly one NFT (of `ids[0]`) is
///         burned at once, the anti-griefing cost; the rest is held in ESCROW. An extension by the
///         live holder adds everything to escrow and burns nothing. While the lock is LIVE
///         (`potSteps <= reserved`) only the holder may batch-mint; their batch is capped at
///         `reserved`, and claiming ends the lock. When the pot holds one whole step more than the
///         reservation (`potSteps > reserved`) the lock has LAPSED and the public (the former holder
///         included) may mint the whole pot. Lapse is computed from the pot, never stored.
///
///         CLAIM (the holder's own `batchMint` delivers `k` free NFTs): `k` NFTs are burned in total,
///         the compulsory one plus `k - 1` from escrow, taken in ASCENDING index order. The rest of
///         the escrow is owed back to the holder and collected with `withdraw(ids)` (pull only).
///         LAPSE (a public batch ends a lapsed lock): the WHOLE escrow is forfeited and burned. Only
///         a claim refunds; a lapse refunding would make lock-the-maximum-and-race-the-lapse cheaper
///         than claiming. `clearLock()` (owner) refunds a LIVE lock's escrow (the holder did
///         nothing wrong); a LAPSED lock forfeits, whether a public batch or `clearLock` ends it
///         (story 044).
///
///         COULD-HAVE-CLAIMED RULE (story 045, human ruling 2026-12-01; audit pns29l4, pns35l1,
///         pns35f1, pns31l1): escrow is forfeited only when the lapse is PROVEN and the holder COULD
///         have claimed. Anything unknown or blocked refunds. On the batch path a minter pause
///         FREEZES the lapse figure (nothing streamed while the minter is paused is ever metered),
///         so time spent paused can never lapse a lock. `clearLock()` forfeits only when
///         `minter.potSteps()` succeeds and exceeds `reserved`, the minter is not paused, the
///         minter still consults this gate and NFTMinterV2 is not paused; otherwise it refunds.
///
///         `authorize` (the minter, inside `batchMint`) does ACCOUNTING only: it moves escrow into
///         `pendingBurn` and `owed`, then attempts every pending burn with a per-call try/catch, so
///         a failing burn (e.g. the gate's burner right revoked) can never block a mint. A
///         permissionless, idempotent `settle()` burns whatever is still pending.
///
///         `potSteps` is the minter's METERED figure (story 038, audit run 29 H-01 `pns29h1`):
///         `min(streamedPotUSDC, pot)`, counting only USDC delivered by `NudgeStreamerV2`'s linear
///         release. A direct transfer to the minter never advances a lapse in the transaction it
///         lands.
///
///         Story 041 (audit run 30 M-01 `pns30m1`): a lock first calls `minter.sweepUnmetered()`,
///         which pushes any unmetered pot of at least 1 USDC (story 042's raw `SWEEP_FLOOR_USDC`)
///         into the stream. It then checks admission against the minter's BATCH-SIZING pot as a
///         backstop (`minter.batchPotSteps() > reserved` reverts `StepLock__WouldBeLapsed`), so no
///         lock is born over steps a batch could pay out but the metered lapse test cannot see.
///         Story 042 (audit run 32 M-01 `pns31f2`): with a streamer set batches size from the
///         metered pot, so `batchPotSteps() == potSteps()`; with no streamer it is the raw pot.
///         Lapse (`authorize`) stays on the metered figure (H-01 stays closed).
///
///         k RULE (story 043): the minter never reports the delivered `free` back, so the gate
///         reproduces it: `k = min(minter.batchPotSteps(), reserved, minter.maxFreePerBatch())`,
///         read inside `authorize`, where `batchPotSteps()` is exactly the pot `free` is sized
///         from (metered with a streamer, raw without) and `maxFreePerBatch` covers an owner
///         lowering it below a live reservation. The minter computes
///         `free = min(potFree, maxFreePerBatch, reserved)`, so `k == free`.
///
///         RELOCK COOLDOWN (story 046; replaces the hardcoded gap rule D2): after ANY lock ends (the
///         holder's claim, a lapse-ending public batch, or `clearLock`), nobody, previous holder or
///         anyone else, may open a NEW lock until `lockEndedAt + relockCooldownHours * 1 hours`
///         (`relockAllowedAt()`). The owner sets the duration in whole hours within
///         `[MIN_RELOCK_COOLDOWN_HOURS, MAX_RELOCK_COOLDOWN_HOURS]` = `[1, 168]`; a change applies at
///         once, to a cooldown already running too (the gate stores `lockEndedAt`, not a deadline).
///         Extending a live lock is never blocked. The cooldown is time-based, so no relock can
///         happen in the transaction (or block) that ended a lock: this closes audit run 29 L-01
///         `pns29l1` (atomic claim, raw top-up, own public batch, relock), which the gap rule never
///         did. Accepted residuals: the reopening becomes a priority-fee race; no public step is
///         guaranteed between locks if one party keeps winning it (raise the cooldown); timestamp
///         drift of seconds is negligible against >= 1 hour. A lapsed lock still stays recorded (and
///         blocks new locks) until a public batch or `clearLock` ends it.
///
///         `enable()` refuses to switch the gate on until every accepted protocol NFT is priced
///         within `maxPriceSpreadBps` of the others and the step price exceeds the highest of them
///         (decimals-normalised, D8).
///
/// @dev    Design source: phase-2-staging `docs/NudgeLock/step-lock-plan.md` §3.1, §5, §6; escrow
///         design decided 2026-11-30 (nft-staking story 043).
///
///         SECURITY: the gate is an authorised burner on NFTMinterV2, whose `burn(holder, ...)`
///         checks NO approval and NO pause. The gate therefore ONLY ever burns from
///         `address(this)`, never from a holder or any other address, and no function takes a
///         holder / from address to burn from. The receive hooks trust ONLY `nftToken` as their
///         `msg.sender` (anyone can call a hook directly with a forged `from`), reject mints
///         (`from == address(0)`) and require `operator == from` (an approved operator cannot lock
///         someone else's NFTs). NFTs never leave the gate except by burn or by the holder's own
///         `withdraw` (pull: no function ever pushes NFTs to a holder, whose receive hook is
///         attacker code). There is NO NFT rescue: every NFT the gate holds is escrow, pending burn
///         or owed, and for every id `balanceOf(gate, id) == escrow + pendingBurn + totalOwed`
///         (`accounting(id)`). `rescueERC20` exists for stray ERC20s only, never to `owner()`.
///
///         PAUSE scope: pausing (or disabling) THIS gate stops new locks and extensions (the hooks)
///         only. `authorize`, `settle` and `withdraw` are never paused by the gate's own pause. To
///         stop batches, pause the minter: that also freezes the lapse figure (story 045), so a
///         live lock stays live through the pause, and `clearLock()` while the minter is paused
///         refunds. To drop lock enforcement, the owner can `clearLock()` or unset the minter's
///         `lockGate`.
///
///         ACTIVE-GATE BINDING (story 039, audit run 29 M-01 `pns29m1`): a lock and `enable()`
///         revert `StepLock__NotActiveGate(active)` unless `minter.lockGate() == address(this)`.
///         Stale-lock caveat: a lock recorded BEFORE the minter is unset / repointed stays recorded
///         here, with its escrow. `clearLock()` of such a stale lock always REFUNDS (story 045: the
///         holder cannot claim through a gate the minter no longer consults), but prefer resolving
///         any lock (the holder's claim, or `clearLock()`) before unwiring a gate.
///
///         Reentrancy: the hooks, `authorize`, `settle`, `withdraw` and `clearLock` share one guard.
///
///         Pausing uses the PauserV2 hybrid pattern (OZ `Pausable` + `IPausable` with a settable
///         `pauser`), as the minter does.
contract StepLockGate is IStepLockGate, Ownable, Pausable, ReentrancyGuard, ERC1155Holder, IPausable {
    using SafeERC20 for IERC20;

    /// @notice Protocol NFTs per reserved step. Hardcoded 1 (plan §2). Also the number of NFTs a
    ///         NEW lock burns at once (the compulsory, anti-griefing burn).
    uint256 public constant NFTS_PER_STEP = 1;
    /// @notice Scale from the protocol NFTs' USDC price (6 dp) to the step's USDS price (18 dp) (D8).
    uint256 public constant PRICE_SCALE = 1e12;
    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;
    /// @notice Lower bound of `relockCooldownHours` (story 046, R1). 0 would restore same-transaction
    ///         claim-and-relock.
    uint256 public constant MIN_RELOCK_COOLDOWN_HOURS = 1;
    /// @notice Upper bound of `relockCooldownHours` (story 046, R1): one week; refuses typos.
    uint256 public constant MAX_RELOCK_COOLDOWN_HOURS = 168;

    /// @notice The live lock. "Recorded" means `holder != address(0)`. `reserved` is the lock's
    ///         total steps, INCLUDING the compulsory NFT burned at lock time (escrow = reserved - 1).
    struct Lock {
        address holder;
        uint256 reserved;
    }

    /// @notice The lockable batch minter: sole caller of `authorize`, source of `potSteps`.
    IStepLockMinter public immutable minter;
    /// @notice NFTMinterV2; the gate is an authorised burner on it and burns only its own balance.
    INFTMinterV2 public immutable nftMinter;
    /// @notice The ERC1155 holding the protocol NFTs: the only accepted `msg.sender` of the receive
    ///         hooks and the token `withdraw` pays out. In production it IS `nftMinter` (NFTMinterV2
    ///         is the ERC1155); deploy scripts must assert `nftToken == nftMinter`.
    IERC1155 public immutable nftToken;

    /// @notice Protocol NFT indices that may be escrowed to lock.
    mapping(uint256 => bool) public acceptedIndex;
    uint256[] private _acceptedIndices;

    /// @notice Cap on a lock's reserved steps (new locks and extensions). Always below the
    ///         minter's `maxFreePerBatch` when set.
    uint256 public maxReservedSteps;
    /// @notice Price-spread tolerance for `enable()`, in basis points of the lowest price.
    uint256 public maxPriceSpreadBps;
    /// @notice Whether locking is open. `false` at deploy; only `enable()` sets it.
    bool public enabled;
    /// @notice Relock cooldown in whole hours (story 046), within `[1, 168]`. Owner-set; applies
    ///         to a running cooldown at once.
    uint256 public relockCooldownHours;
    /// @notice `block.timestamp` of the most recent lock end (claim, lapse-ending public batch or
    ///         `clearLock`); 0 until the first lock ends.
    uint256 public lockEndedAt;
    /// @notice Address authorised to pause/unpause via the global pauser.
    address public pauser;

    Lock private _lock;

    /// @notice Escrow of the CURRENT lock, per index.
    mapping(uint256 => uint256) private _escrow;
    uint256[] private _escrowIds;
    mapping(uint256 => bool) private _escrowListed;

    /// @notice NFTs of `id` queued for burning (claim burns, lapse forfeits), burned by `_settle`.
    mapping(uint256 => uint256) public pendingBurn;
    uint256[] private _pendingIds;
    mapping(uint256 => bool) private _pendingListed;

    /// @notice NFTs of `id` owed back to `holder` (claim remainder, `clearLock` refund).
    mapping(address => mapping(uint256 => uint256)) public owed;
    /// @notice Sum of `owed[*][id]` over all holders.
    mapping(uint256 => uint256) public totalOwed;

    error StepLock__Locked(address holder, uint256 reserved);
    error StepLock__NotEnabled();
    error StepLock__IndexNotAccepted(uint256 index);
    error StepLock__ZeroSteps();
    error StepLock__ExceedsMaxReserved(uint256 requested, uint256 max);
    error StepLock__ExceedsMaxFreePerBatch(uint256 requested, uint256 maxFreePerBatch);
    /// @notice A new lock inside the relock cooldown; `allowedAt` is the first admitting timestamp.
    error StepLock__RelockCooldown(uint256 allowedAt);
    /// @notice `relockCooldownHours` outside `[MIN_RELOCK_COOLDOWN_HOURS, MAX_RELOCK_COOLDOWN_HOURS]`.
    error StepLock__RelockCooldownOutOfRange(uint256 hours_);
    error StepLock__LockRecorded(address holder);
    error StepLock__WouldBeLapsed(uint256 potSteps, uint256 reserved);
    error StepLock__NotMinter();
    error StepLock__NotPauser();
    error StepLock__NoLock();
    error StepLock__PriceSpread(uint256 minPrice, uint256 maxPrice);
    error StepLock__NoMargin(uint256 stepPrice, uint256 maxScaled);
    error StepLock__NoAcceptedIndices();
    error StepLock__InvalidIndex(uint256 index);
    error StepLock__ZeroAddress();
    /// @notice A lock / `enable()` on a gate the minter does not consult: `active` is the
    ///         minter's current `lockGate()` (`address(0)` when unset). Story 039 (`pns29m1`).
    error StepLock__NotActiveGate(address active);
    /// @notice A receive hook called by anything other than `nftToken`.
    error StepLock__WrongToken(address caller);
    /// @notice A mint (`from == address(0)`) to the gate: never a lock.
    error StepLock__MintRejected();
    /// @notice The transfer's `operator` is not its `from`: only a holder may lock their own NFTs.
    error StepLock__OperatorNotHolder(address operator, address from);
    /// @notice `rescueERC20` to `owner()` (no funds ever touch the owner wallet).
    error StepLock__RecipientIsOwner();
    /// @notice `withdraw` found nothing owed to the caller for the given ids.
    error StepLock__NothingOwed();

    /// @notice A new lock: `holder` escrowed `amounts` of `ids` (one NFT of `ids[0]` burned) and
    ///         reserved `reserved` steps.
    event Locked(address indexed holder, uint256[] ids, uint256[] amounts, uint256 reserved, uint256 potSteps);
    /// @notice The live holder escrowed `amounts` more of `ids`; the reservation is now `reserved`.
    event LockExtended(address indexed holder, uint256[] ids, uint256[] amounts, uint256 reserved, uint256 potSteps);
    /// @notice The holder batch-minted with a live lock, ending it: `k` NFTs burned in total
    ///         (compulsory one included), `refunded` owed back.
    event LockClaimed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 k, uint256 refunded);
    /// @notice A lapsed lock ended (by a public batch, or by `clearLock` when the could-have-claimed
    ///         rule holds, story 045); the whole escrow (`forfeited`) goes to burn. `potSteps` is the
    ///         figure that proved the lapse (always `> reserved`).
    event LockLapsed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 forfeited);
    /// @notice The owner ended a recorded lock with `clearLock`. Live lock: the escrow (`refunded`)
    ///         is owed back. Lapsed lock: `refunded` is 0, preceded by `LockLapsed` (forfeit).
    event LockCleared(address indexed holder, uint256 reserved, uint256 refunded);
    /// @notice `amount` pending NFTs of `id` were burned from the gate's own balance.
    event Settled(uint256 indexed id, uint256 amount);
    /// @notice The burn of `amount` pending NFTs of `id` failed; they stay pending for `settle()`.
    event BurnDeferred(uint256 indexed id, uint256 amount);
    /// @notice `holder` collected `amounts` of `ids` they were owed.
    event Withdrawn(address indexed holder, uint256[] ids, uint256[] amounts);
    /// @notice The owner moved a stray ERC20 out.
    event ERC20Rescued(address indexed token, address indexed to, uint256 amount);
    /// @notice `enable()` passed its price checks.
    event Enabled(uint256 minPrice, uint256 maxPrice, uint256 stepPrice);
    /// @notice `disable()` closed locking.
    event Disabled();
    /// @notice `index` was accepted or removed as a lock currency.
    event AcceptedIndexSet(uint256 indexed index, bool accepted);
    /// @notice `maxReservedSteps` changed.
    event MaxReservedStepsSet(uint256 previous, uint256 current);
    /// @notice `maxPriceSpreadBps` changed.
    event MaxPriceSpreadBpsSet(uint256 previous, uint256 current);
    /// @notice `relockCooldownHours` changed (constructor: `previous` is 0). Whole hours.
    event RelockCooldownSet(uint256 previous, uint256 current);
    /// @notice `pauser` changed.
    event PauserChanged(address indexed previousPauser, address indexed newPauser);

    modifier onlyMinter() {
        if (msg.sender != address(minter)) revert StepLock__NotMinter();
        _;
    }

    modifier onlyPauser() {
        if (msg.sender != pauser) revert StepLock__NotPauser();
        _;
    }

    /// @param initialOwner       Owner (setters, `enable`/`disable`, `clearLock`, `rescueERC20`).
    /// @param minter_            The lockable batch minter.
    /// @param nftMinter_         NFTMinterV2 (the gate must be authorised as a burner on it).
    /// @param nftToken_          The protocol NFTs' ERC1155 (NFTMinterV2 itself in production).
    /// @param acceptedIndices_   Initial lock currencies; each non-zero and not the minter's
    ///                           `dispatcherIndex()`. Duplicates are listed once.
    /// @param maxReservedSteps_  Must be below the minter's `maxFreePerBatch()`.
    /// @param maxPriceSpreadBps_ `enable()` spread tolerance.
    /// @param relockCooldownHours_ Relock cooldown in whole hours, within `[1, 168]` (story 046;
    ///                           deploy default 1). No default in the contract.
    constructor(
        address initialOwner,
        IStepLockMinter minter_,
        INFTMinterV2 nftMinter_,
        IERC1155 nftToken_,
        uint256[] memory acceptedIndices_,
        uint256 maxReservedSteps_,
        uint256 maxPriceSpreadBps_,
        uint256 relockCooldownHours_
    ) Ownable(initialOwner) {
        if (address(minter_) == address(0) || address(nftMinter_) == address(0) || address(nftToken_) == address(0)) {
            revert StepLock__ZeroAddress();
        }
        minter = minter_;
        nftMinter = nftMinter_;
        nftToken = nftToken_;
        for (uint256 i; i < acceptedIndices_.length; ++i) {
            _setAcceptedIndex(acceptedIndices_[i], true);
        }
        _setMaxReservedSteps(maxReservedSteps_);
        _setMaxPriceSpreadBps(maxPriceSpreadBps_);
        _setRelockCooldownHours(relockCooldownHours_);
    }

    // =====================================================================
    // Lock: ERC1155 receive hooks
    // =====================================================================

    /// @notice Lock (or extend) by `safeTransferFrom(holder, gate, id, amount, "")` on `nftToken`.
    /// @dev    See `_lockFrom`. Paused → `EnforcedPause`. Any revert reverts the transfer, so a
    ///         refused lock never strands NFTs.
    /// @return The `onERC1155Received` selector.
    function onERC1155Received(address operator, address from, uint256 id, uint256 amount, bytes memory)
        public
        override
        whenNotPaused
        nonReentrant
        returns (bytes4)
    {
        uint256[] memory ids = new uint256[](1);
        uint256[] memory amounts = new uint256[](1);
        ids[0] = id;
        amounts[0] = amount;
        _lockFrom(operator, from, ids, amounts);
        return this.onERC1155Received.selector;
    }

    /// @notice Lock (or extend) by `safeBatchTransferFrom(holder, gate, ids, amounts, "")` on
    ///         `nftToken`. Any mix of accepted indices; the compulsory burn of a NEW lock is one
    ///         NFT of `ids[0]`, so the caller chooses which index pays it.
    /// @dev    See `_lockFrom`.
    /// @return The `onERC1155BatchReceived` selector.
    function onERC1155BatchReceived(
        address operator,
        address from,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes memory
    ) public override whenNotPaused nonReentrant returns (bytes4) {
        _lockFrom(operator, from, ids, amounts);
        return this.onERC1155BatchReceived.selector;
    }

    /// @dev The lock, in order: (1) `msg.sender == nftToken`; (2) not a mint, `operator == from`;
    ///      (3) every id accepted, every amount non-zero, `steps = Σ amounts > 0`; (4) the
    ///      admission sequence of story 037's `lock()` (`_admit`); (5) effects: the lock and the
    ///      escrow; (6) a NEW lock burns one NFT of `ids[0]` from the gate's own balance (must
    ///      succeed); an extension burns nothing; (7) the event.
    function _lockFrom(address operator, address from, uint256[] memory ids, uint256[] memory amounts) private {
        if (msg.sender != address(nftToken)) revert StepLock__WrongToken(msg.sender);
        if (from == address(0)) revert StepLock__MintRejected();
        if (operator != from) revert StepLock__OperatorNotHolder(operator, from);
        uint256 steps;
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            if (!acceptedIndex[ids[i]]) revert StepLock__IndexNotAccepted(ids[i]);
            if (amounts[i] == 0) revert StepLock__ZeroSteps();
            steps += amounts[i];
        }
        if (steps == 0) revert StepLock__ZeroSteps();

        (bool extending, uint256 reserved, uint256 p) = _admit(from, steps);

        _lock = Lock({holder: from, reserved: reserved});
        for (uint256 i; i < n; ++i) {
            _addEscrow(ids[i], amounts[i]);
        }

        if (extending) {
            emit LockExtended(from, ids, amounts, reserved, p);
        } else {
            _escrow[ids[0]] -= NFTS_PER_STEP;
            emit Locked(from, ids, amounts, reserved, p);
            nftMinter.burn(address(this), ids[0], NFTS_PER_STEP);
        }
    }

    /// @dev Story 037's admission sequence, unchanged in order: `enabled`; active gate (039);
    ///      `minter.sweepUnmetered()` (041); live/extend vs new (`Locked`, `LockRecorded`,
    ///      `RelockCooldown` (story 046, new locks only: extensions never reach it; it took the gap
    ///      rule's slot)); `ExceedsMaxReserved`; `ExceedsMaxFreePerBatch`; the `batchPotSteps`
    ///      backstop (041/042); the metered `WouldBeLapsed`.
    function _admit(address holder, uint256 steps) private returns (bool extending, uint256 reserved, uint256 p) {
        if (!enabled) revert StepLock__NotEnabled();
        address active = minter.lockGate();
        if (active != address(this)) revert StepLock__NotActiveGate(active);

        // Story 041 (`pns30m1`, mitigation 1): sweep unmetered pot into the stream BEFORE the pot
        // read (story 042: unmetered USDC of 1 USDC or more).
        minter.sweepUnmetered();
        p = minter.potSteps();
        Lock memory l = _lock;
        if (l.holder != address(0) && p <= l.reserved) {
            if (holder != l.holder) revert StepLock__Locked(l.holder, l.reserved);
            extending = true;
            reserved = l.reserved + steps;
        } else {
            if (l.holder != address(0)) revert StepLock__LockRecorded(l.holder);
            uint256 ended = lockEndedAt;
            if (ended != 0) {
                uint256 allowedAt = ended + relockCooldownHours * 1 hours;
                if (block.timestamp < allowedAt) revert StepLock__RelockCooldown(allowedAt);
            }
            reserved = steps;
        }

        uint256 maxReserved = maxReservedSteps;
        if (reserved > maxReserved) revert StepLock__ExceedsMaxReserved(reserved, maxReserved);
        uint256 maxFree = minter.maxFreePerBatch();
        if (reserved >= maxFree) revert StepLock__ExceedsMaxFreePerBatch(reserved, maxFree);
        // Story 041 backstop, story 042 sizing figure (metered with a streamer, raw without).
        uint256 sizing = minter.batchPotSteps();
        if (sizing > reserved) revert StepLock__WouldBeLapsed(sizing, reserved);
        if (p > reserved) revert StepLock__WouldBeLapsed(p, reserved);
    }

    // =====================================================================
    // authorize / settle / withdraw
    // =====================================================================

    /// @inheritdoc IStepLockGate
    /// @dev    Minter only. NOT gated by pause or `enabled`. Live lock: a non-holder reverts
    ///         `StepLock__Locked(holder, reserved)`. The holder's CLAIM: `k` (the k rule, see the
    ///         contract header) NFTs burn in total, so `k - 1` move from escrow to `pendingBurn` in
    ///         ascending index order and the remainder to `owed[holder]`; the lock ends,
    ///         `lockEndedAt` is set (the relock cooldown starts, story 046) and `reserved` is
    ///         returned. No live lock: a recorded (lapsed) lock is ended, its WHOLE escrow moves to
    ///         `pendingBurn` and `lockEndedAt` is set (R2); with no lock recorded nothing is written.
    ///         Either way `type(uint256).max` is returned (a public batch).
    ///         Finally `_settle()` tries every pending burn; it never reverts. A batch that reverts
    ///         later rolls all of this back.
    function authorize(address caller, uint256 potSteps) external onlyMinter nonReentrant returns (uint256 cap) {
        Lock memory l = _lock;
        if (l.holder != address(0) && potSteps <= l.reserved) {
            if (caller != l.holder) revert StepLock__Locked(l.holder, l.reserved);
            uint256 k = _claimK(l.reserved);
            delete _lock;
            lockEndedAt = block.timestamp;
            (, uint256 refunded) = _releaseEscrow(l.holder, k == 0 ? 0 : k - NFTS_PER_STEP);
            emit LockClaimed(l.holder, l.reserved, potSteps, k, refunded);
            _settle();
            return l.reserved;
        }
        if (l.holder != address(0)) {
            delete _lock;
            lockEndedAt = block.timestamp;
            (uint256 forfeited,) = _releaseEscrow(address(0), type(uint256).max);
            emit LockLapsed(l.holder, l.reserved, potSteps, forfeited);
        }
        _settle();
        return type(uint256).max;
    }

    /// @notice Burn every pending NFT the gate holds. Permissionless and idempotent: with nothing
    ///         pending (or every burn still failing) it is a no-op, never a revert. It burns only the
    ///         gate's own balance, so the caller has no influence over what is burned. Not paused.
    function settle() external nonReentrant {
        _settle();
    }

    /// @notice Collect the NFTs owed to `msg.sender` for `ids` (claim remainder, `clearLock`
    ///         refund) in one `safeBatchTransferFrom`. Pull only; never paused. Reverts
    ///         `StepLock__NothingOwed` when nothing is owed for any of `ids`. A duplicated id pays
    ///         once (its later entries carry 0).
    /// @param  ids Indices to collect.
    function withdraw(uint256[] calldata ids) external nonReentrant {
        uint256 n = ids.length;
        uint256[] memory amounts = new uint256[](n);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            uint256 a = owed[msg.sender][id];
            if (a != 0) {
                owed[msg.sender][id] = 0;
                totalOwed[id] -= a;
                amounts[i] = a;
                total += a;
            }
        }
        if (total == 0) revert StepLock__NothingOwed();
        emit Withdrawn(msg.sender, ids, amounts);
        nftToken.safeBatchTransferFrom(address(this), msg.sender, ids, amounts, "");
    }

    /// @inheritdoc IStepLockGate
    /// @dev    Same branches as `authorize`, no state change: non-holder during a live lock →
    ///         `(0, true)`; holder → `(reserved, false)`; otherwise `(type(uint256).max, false)`.
    function previewCap(address caller, uint256 potSteps) external view returns (uint256 cap, bool lockedOut) {
        Lock memory l = _lock;
        if (l.holder != address(0) && potSteps <= l.reserved) {
            if (caller != l.holder) return (0, true);
            return (l.reserved, false);
        }
        return (type(uint256).max, false);
    }

    /// @notice Owner emergency lever: end the recorded lock. The escrow is FORFEITED (story 044,
    ///         exactly as a public batch would) only when the holder could have claimed (story 045):
    ///         `minter.potSteps()` succeeds and is `> reserved`, AND `!minter.paused()`, AND
    ///         `minter.lockGate() == address(this)`, AND `!nftMinter.paused()`. In every other case,
    ///         a live lock, a reverting `potSteps()` (refund-on-revert, human ruling 2026-12-01), a
    ///         paused minter, an unwired / repointed gate or a paused NFTMinterV2, the whole escrow is
    ///         REFUNDED (owed back; the compulsory NFT stays burned).
    /// @dev    Sets `lockEndedAt` in both cases (story 046), so the relock cooldown separates two
    ///         locks. Reverts `StepLock__NoLock` when no lock is recorded. A forfeit emits `LockLapsed`
    ///         then `LockCleared(holder, reserved, 0)` and tries the burns at once (`_settle()` never
    ///         reverts; a failed burn stays pending for `settle()`). Un-brickable: `potSteps()` is
    ///         read in a try/catch, so a broken minter view refunds instead of reverting. `paused()`,
    ///         `lockGate()` and `nftMinter.paused()` are plain storage getters on immutable contracts
    ///         and are called directly (a failure there reverts the clear; it can never forfeit).
    ///         Accepted consequence: the owner can force a refund of a genuinely lapsed lock (e.g. by
    ///         gas-starving the `potSteps()` call); owner-only and holder-favouring.
    function clearLock() external onlyOwner nonReentrant {
        Lock memory l = _lock;
        if (l.holder == address(0)) revert StepLock__NoLock();
        bool lapsed;
        uint256 p;
        try minter.potSteps() returns (uint256 steps) {
            p = steps;
            lapsed = steps > l.reserved && !minter.paused() && minter.lockGate() == address(this)
                && !nftMinter.paused();
        } catch {}
        delete _lock;
        lockEndedAt = block.timestamp;
        if (lapsed) {
            (uint256 forfeited,) = _releaseEscrow(address(0), type(uint256).max);
            emit LockLapsed(l.holder, l.reserved, p, forfeited);
            emit LockCleared(l.holder, l.reserved, 0);
            _settle();
        } else {
            (, uint256 refunded) = _releaseEscrow(l.holder, 0);
            emit LockCleared(l.holder, l.reserved, refunded);
        }
    }

    /// @notice Move a stray ERC20 out. Never to `address(0)` or `owner()`. There is NO NFT rescue:
    ///         every NFT the gate holds is escrow, pending burn or owed.
    /// @param  token  The ERC20.
    /// @param  to     Recipient.
    /// @param  amount Amount.
    function rescueERC20(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert StepLock__ZeroAddress();
        if (to == owner()) revert StepLock__RecipientIsOwner();
        token.safeTransfer(to, amount);
        emit ERC20Rescued(address(token), to, amount);
    }

    // =====================================================================
    // Views
    // =====================================================================

    /// @notice The first timestamp at which a NEW lock is admitted (story 046):
    ///         `lockEndedAt + relockCooldownHours * 1 hours`, or 0 before any lock has ended. Tracks
    ///         owner changes to `relockCooldownHours` at once. Extensions are never blocked.
    function relockAllowedAt() external view returns (uint256) {
        uint256 ended = lockEndedAt;
        return ended == 0 ? 0 : ended + relockCooldownHours * 1 hours;
    }

    /// @notice The recorded lock and whether it is live at the minter's current `potSteps()`.
    /// @return holder   The holder (`address(0)` when no lock is recorded).
    /// @return reserved The reserved steps (compulsory burned NFT included).
    /// @return live     True while `potSteps() <= reserved` (a recorded lock that is not live has
    ///                  lapsed and is ended by the next public batch).
    /// @dev    Reverts when `minter.potSteps()` reverts (e.g. a PSM or mint-debt hook outage); left so
    ///         deliberately (consumers depend on its shape). `clearLock()` is safe regardless: it
    ///         refunds on a revert (story 045). `live` ignores pauses: a lock read as lapsed while the
    ///         minter or NFTMinterV2 is paused, or after the gate was unwired, still refunds on
    ///         `clearLock()`.
    function lockInfo() external view returns (address holder, uint256 reserved, bool live) {
        Lock memory l = _lock;
        holder = l.holder;
        reserved = l.reserved;
        live = holder != address(0) && minter.potSteps() <= reserved;
    }

    /// @notice The current lock's escrow (`reserved - 1` in total), per index, unsorted.
    /// @return ids     Escrowed indices.
    /// @return amounts Escrowed amounts.
    function escrow() external view returns (uint256[] memory ids, uint256[] memory amounts) {
        uint256 n = _escrowIds.length;
        ids = new uint256[](n);
        amounts = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = _escrowIds[i];
            amounts[i] = _escrow[ids[i]];
        }
    }

    /// @notice The current lock's escrow of `id`.
    function escrowOf(uint256 id) external view returns (uint256) {
        return _escrow[id];
    }

    /// @notice Indices with pending burns (order not significant).
    function pendingBurnIndices() external view returns (uint256[] memory) {
        return _pendingIds;
    }

    /// @notice Per-id accounting check: `balance == accounted` must hold for every id at all times.
    /// @return balance   `nftToken.balanceOf(gate, id)`.
    /// @return accounted `escrow + pendingBurn + totalOwed` of `id`.
    function accounting(uint256 id) external view returns (uint256 balance, uint256 accounted) {
        balance = nftToken.balanceOf(address(this), id);
        accounted = _escrow[id] + pendingBurn[id] + totalOwed[id];
    }

    /// @notice The accepted lock-currency indices (order not significant).
    function acceptedIndices() external view returns (uint256[] memory) {
        return _acceptedIndices;
    }

    // =====================================================================
    // enable / disable (plan §6)
    // =====================================================================

    /// @notice Open locking. Reverts unless there is at least one accepted index and, over the
    ///         accepted prices `p_i = nftMinter.configs(i).price` (USDC, 6 dp):
    ///         `(max - min) * 10_000 <= maxPriceSpreadBps * min` with `min > 0`, and the step price
    ///         `nftMinter.configs(minter.dispatcherIndex()).price` (USDS, 18 dp) is strictly greater
    ///         than `max * PRICE_SCALE`. Last, the minter must already consult this gate
    ///         (`minter.lockGate() == address(this)`), else `StepLock__NotActiveGate(active)`.
    /// @dev    The price checks run only here, never on a lock. The active-gate check runs here AND
    ///         on every lock; `disable()` stays unchecked so an unwired gate can always be closed.
    function enable() external onlyOwner {
        uint256 n = _acceptedIndices.length;
        if (n == 0) revert StepLock__NoAcceptedIndices();
        uint256 minPrice = type(uint256).max;
        uint256 maxPrice;
        for (uint256 i; i < n; ++i) {
            (, uint256 price,,) = nftMinter.configs(_acceptedIndices[i]);
            if (price < minPrice) minPrice = price;
            if (price > maxPrice) maxPrice = price;
        }
        if (minPrice == 0 || (maxPrice - minPrice) * BPS > maxPriceSpreadBps * minPrice) {
            revert StepLock__PriceSpread(minPrice, maxPrice);
        }
        (, uint256 stepPrice,,) = nftMinter.configs(minter.dispatcherIndex());
        uint256 maxScaled = maxPrice * PRICE_SCALE;
        if (stepPrice <= maxScaled) revert StepLock__NoMargin(stepPrice, maxScaled);
        address active = minter.lockGate();
        if (active != address(this)) revert StepLock__NotActiveGate(active);
        enabled = true;
        emit Enabled(minPrice, maxPrice, stepPrice);
    }

    /// @notice Close locking. An existing lock keeps working through `authorize`.
    function disable() external onlyOwner {
        enabled = false;
        emit Disabled();
    }

    // =====================================================================
    // Setters (all callable while paused)
    // =====================================================================

    /// @notice Accept or remove `index` as a lock currency. Accepting rejects index 0 and the
    ///         minter's own `dispatcherIndex()` (the step index). Removing an index does not touch
    ///         escrow, pending burns or owed NFTs of it.
    function setAcceptedIndex(uint256 index, bool accepted) external onlyOwner {
        _setAcceptedIndex(index, accepted);
    }

    /// @notice Set `maxReservedSteps`; must be below the minter's `maxFreePerBatch()`. Lowering it
    ///         does not shrink an existing lock; it constrains new locks and extensions.
    function setMaxReservedSteps(uint256 newMax) external onlyOwner {
        _setMaxReservedSteps(newMax);
    }

    /// @notice Set the `enable()` spread tolerance in basis points.
    function setMaxPriceSpreadBps(uint256 newBps) external onlyOwner {
        _setMaxPriceSpreadBps(newBps);
    }

    /// @notice Set the relock cooldown in whole hours, within `[1, 168]` (story 046). Applies at
    ///         once, to a running cooldown too (shortening opens it early, lengthening extends it).
    ///         Not gated by pause or `enabled`.
    function setRelockCooldownHours(uint256 newHours) external onlyOwner {
        _setRelockCooldownHours(newHours);
    }

    /// @notice Set the pauser. `address(0)` disables pausing.
    function setPauser(address newPauser) external onlyOwner {
        emit PauserChanged(pauser, newPauser);
        pauser = newPauser;
    }

    /// @notice Pause new locks and extensions. Pauser only. `authorize`, `settle` and `withdraw`
    ///         are unaffected.
    function pause() external override onlyPauser {
        _pause();
    }

    /// @notice Resume locking. Pauser only.
    function unpause() external override onlyPauser {
        _unpause();
    }

    // =====================================================================
    // Internal
    // =====================================================================

    /// @dev The k rule: the free NFTs the holder's batch delivers, `min(batchPotSteps, reserved,
    ///      maxFreePerBatch)`, mirroring the minter's `free = min(potFree, maxFreePerBatch,
    ///      lockCap)`. Read inside `authorize`, after the batch's sweep, flush and credit, so
    ///      `batchPotSteps()` is exactly the pot the batch sizes `free` from.
    function _claimK(uint256 reserved) private view returns (uint256 k) {
        k = minter.batchPotSteps();
        if (k > reserved) k = reserved;
        uint256 maxFree = minter.maxFreePerBatch();
        if (k > maxFree) k = maxFree;
    }

    function _addEscrow(uint256 id, uint256 amount) private {
        if (!_escrowListed[id]) {
            _escrowListed[id] = true;
            _escrowIds.push(id);
        }
        _escrow[id] += amount;
    }

    function _addPending(uint256 id, uint256 amount) private {
        if (!_pendingListed[id]) {
            _pendingListed[id] = true;
            _pendingIds.push(id);
        }
        pendingBurn[id] += amount;
    }

    /// @dev Empty the current escrow in ASCENDING index order: the first `burnBudget` NFTs go to
    ///      `pendingBurn`, the rest is owed to `holder`. Lapse (public batch or a lapsed
    ///      `clearLock`) passes `type(uint256).max` (all burned, `holder` unused); `clearLock` of a
    ///      live lock passes 0 (all owed).
    function _releaseEscrow(address holder, uint256 burnBudget) private returns (uint256 burned, uint256 refunded) {
        uint256[] memory ids = _escrowIds;
        uint256 n = ids.length;
        // Insertion sort: bounded by the distinct ids escrowed (the small accepted set).
        for (uint256 i = 1; i < n; ++i) {
            uint256 v = ids[i];
            uint256 j = i;
            while (j > 0 && ids[j - 1] > v) {
                ids[j] = ids[j - 1];
                --j;
            }
            ids[j] = v;
        }
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            uint256 amount = _escrow[id];
            _escrow[id] = 0;
            _escrowListed[id] = false;
            uint256 toBurn = amount < burnBudget ? amount : burnBudget;
            if (toBurn != 0) {
                burnBudget -= toBurn;
                burned += toBurn;
                _addPending(id, toBurn);
            }
            uint256 rest = amount - toBurn;
            if (rest != 0) {
                owed[holder][id] += rest;
                totalOwed[id] += rest;
                refunded += rest;
            }
        }
        delete _escrowIds;
    }

    /// @dev Try every pending burn, from `address(this)` only, each in its own try/catch: success
    ///      zeroes it and emits `Settled`, failure leaves it pending and emits `BurnDeferred`. NEVER
    ///      reverts. Not `try this.settle()`: the caller holds the reentrancy guard, so the
    ///      self-call would always fail and be swallowed.
    function _settle() private {
        uint256 n = _pendingIds.length;
        uint256 i;
        while (i < n) {
            uint256 id = _pendingIds[i];
            uint256 amount = pendingBurn[id];
            bool done = amount == 0;
            if (!done) {
                try nftMinter.burn(address(this), id, amount) {
                    pendingBurn[id] = 0;
                    done = true;
                    emit Settled(id, amount);
                } catch {
                    emit BurnDeferred(id, amount);
                }
            }
            if (done) {
                _pendingListed[id] = false;
                _pendingIds[i] = _pendingIds[n - 1];
                _pendingIds.pop();
                --n;
            } else {
                ++i;
            }
        }
    }

    function _setAcceptedIndex(uint256 index, bool accepted) private {
        if (accepted) {
            if (index == 0 || index == minter.dispatcherIndex()) revert StepLock__InvalidIndex(index);
            if (!acceptedIndex[index]) {
                acceptedIndex[index] = true;
                _acceptedIndices.push(index);
            }
        } else if (acceptedIndex[index]) {
            acceptedIndex[index] = false;
            uint256 n = _acceptedIndices.length;
            for (uint256 i; i < n; ++i) {
                if (_acceptedIndices[i] == index) {
                    _acceptedIndices[i] = _acceptedIndices[n - 1];
                    _acceptedIndices.pop();
                    break;
                }
            }
        }
        emit AcceptedIndexSet(index, accepted);
    }

    function _setMaxReservedSteps(uint256 newMax) private {
        uint256 maxFree = minter.maxFreePerBatch();
        if (newMax >= maxFree) revert StepLock__ExceedsMaxFreePerBatch(newMax, maxFree);
        emit MaxReservedStepsSet(maxReservedSteps, newMax);
        maxReservedSteps = newMax;
    }

    function _setMaxPriceSpreadBps(uint256 newBps) private {
        emit MaxPriceSpreadBpsSet(maxPriceSpreadBps, newBps);
        maxPriceSpreadBps = newBps;
    }

    function _setRelockCooldownHours(uint256 newHours) private {
        if (newHours < MIN_RELOCK_COOLDOWN_HOURS || newHours > MAX_RELOCK_COOLDOWN_HOURS) {
            revert StepLock__RelockCooldownOutOfRange(newHours);
        }
        emit RelockCooldownSet(relockCooldownHours, newHours);
        relockCooldownHours = newHours;
    }
}
