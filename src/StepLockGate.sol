// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPausable} from "pauser/interfaces/IPausable.sol";
import {IStepLockGate} from "./interfaces/IStepLockGate.sol";
import {IStepLockMinter} from "./interfaces/IStepLockMinter.sol";

/// @title StepLockGate
/// @notice Burn a protocol NFT (EYE / SCX / FLX) to reserve the next discounted NFT (story 037).
///
///         A holder calls `lock(index, steps)`: the gate burns `steps` protocol NFTs of `index` from
///         `msg.sender` through NFTMinterV2 and reserves that many upcoming discount steps of the
///         lockable batch minter (`BatchNFTMinterNudgeDiscountLockable`). While the lock is LIVE
///         (`potSteps <= reserved`) only the holder may batch-mint; their batch is capped at
///         `reserved`, and claiming ends the lock. When the pot holds one whole step more than the
///         reservation (`potSteps > reserved`) the lock has LAPSED and the public (the former holder
///         included) may mint the whole pot. Lapse is computed from the pot, never stored: no
///         timestamp, keeper or poke.
///
///         `potSteps` is the minter's METERED figure (story 038, audit run 29 H-01 `pns29h1`):
///         `min(streamedPotUSDC, pot)`, counting only USDC delivered by `NudgeStreamerV2`'s linear
///         release. A direct transfer to the minter never advances a lapse in the transaction it
///         lands.
///
///         Story 041 (audit run 30 M-01 `pns30m1`): `lock()` first calls `minter.sweepUnmetered()`,
///         which pushes any unmetered pot of at least 1 USDC (story 042's raw `SWEEP_FLOOR_USDC`)
///         into the stream, so it is metered back out to the public and makes the lock lapse on
///         schedule rather than freezing under it. It then checks admission against the minter's
///         BATCH-SIZING pot as a backstop (`minter.batchPotSteps() > reserved` reverts
///         `StepLock__WouldBeLapsed(steps, reserved)`), so no lock is born over steps a batch could
///         pay out but the metered lapse test cannot see. Story 042 (audit run 32 M-01 `pns31f2`):
///         with a streamer set batches size from the metered pot, so `batchPotSteps() ==
///         potSteps()` and sub-floor dust never trips the backstop; with no streamer it is the raw
///         pot. Lapse (`authorize`) stays on the metered figure, so a donation still cannot force a
///         lapse and be recaptured in one transaction (H-01 stays closed).
///
///         The gate holds nothing: burning happens at deposit, with no escrow and no refund. A
///         holder who never claims loses the burned NFTs; their steps go to the public at lapse.
///
///         Gap rule (D2, hardcoded): after a lock ends by claim or by `clearLock`, no new lock can
///         start until a public batch has happened; a lapsed lock stays recorded (and blocks new
///         locks) until a public batch ends it. So every lock is followed by at least one public
///         batch.
///
///         `enable()` refuses to switch the gate on until every accepted protocol NFT is priced
///         within `maxPriceSpreadBps` of the others and the step price exceeds the highest of them
///         (decimals-normalised, D8), so the cutover's price equalisation cannot be forgotten.
///
/// @dev    Design source: phase-2-staging `docs/NudgeLock/step-lock-plan.md` §3.1, §5, §6.
///
///         SECURITY: the gate is an authorised burner on NFTMinterV2, whose `burn(holder, ...)`
///         checks NO approval and NO pause. The gate therefore ONLY ever burns from `msg.sender`
///         and no function takes a holder / from address. `lock` carries its own `whenNotPaused`.
///
///         `authorize` (minter only) is deliberately NOT gated by pause or `enabled`: pausing or
///         disabling the gate stops new locks but never bricks the minter or strips a live holder's
///         reservation. To stop batches, pause the minter; to drop lock enforcement, the owner can
///         `clearLock()` or unset the minter's `lockGate`.
///
///         ACTIVE-GATE BINDING (story 039, audit run 29 M-01 `pns29m1`): `lock()` and `enable()`
///         revert `StepLock__NotActiveGate(active)` unless `minter.lockGate() == address(this)`.
///         After the minter is unset (`setLockGate(address(0))`) or repointed to another gate, this
///         gate refuses new locks on its own, so it can never burn NFTs for a reservation the
///         minter does not enforce. Good practice is still to `disable()` / `pause()` an old gate.
///         Stale-lock caveat: a lock recorded BEFORE the unset/repoint stays recorded here. The new
///         gate does not enforce it, and if the minter is later pointed BACK to this gate that old
///         record is enforced again. Resolve any live lock (the holder's claim, or `clearLock()`)
///         before unwiring a gate.
///
///         Pausing uses the PauserV2 hybrid pattern (OZ `Pausable` + `IPausable` with a settable
///         `pauser`), as the minter does.
contract StepLockGate is IStepLockGate, Ownable, Pausable, ReentrancyGuard, IPausable {
    /// @notice Protocol NFTs burned per reserved step. Hardcoded 1 (plan §2).
    uint256 public constant NFTS_PER_STEP = 1;
    /// @notice Scale from the protocol NFTs' USDC price (6 dp) to the step's USDS price (18 dp) (D8).
    uint256 public constant PRICE_SCALE = 1e12;
    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;

    /// @notice The live lock. "Recorded" means `holder != address(0)`.
    struct Lock {
        address holder;
        uint256 reserved;
    }

    /// @notice The lockable batch minter: sole caller of `authorize`, source of `potSteps`.
    IStepLockMinter public immutable minter;
    /// @notice NFTMinterV2; the gate is an authorised burner on it.
    INFTMinterV2 public immutable nftMinter;

    /// @notice Protocol NFT indices that may be burned to lock.
    mapping(uint256 => bool) public acceptedIndex;
    uint256[] private _acceptedIndices;

    /// @notice Cap on a lock's reserved steps (new locks and extensions). Always below the
    ///         minter's `maxFreePerBatch` when set.
    uint256 public maxReservedSteps;
    /// @notice Price-spread tolerance for `enable()`, in basis points of the lowest price.
    uint256 public maxPriceSpreadBps;
    /// @notice Whether `lock` is open. `false` at deploy; only `enable()` sets it.
    bool public enabled;
    /// @notice Set when a lock ends by claim or `clearLock`; cleared by the next public batch.
    bool public publicBatchRequired;
    /// @notice Address authorised to pause/unpause via the global pauser.
    address public pauser;

    Lock private _lock;

    error StepLock__Locked(address holder, uint256 reserved);
    error StepLock__NotEnabled();
    error StepLock__IndexNotAccepted(uint256 index);
    error StepLock__ZeroSteps();
    error StepLock__ExceedsMaxReserved(uint256 requested, uint256 max);
    error StepLock__ExceedsMaxFreePerBatch(uint256 requested, uint256 maxFreePerBatch);
    error StepLock__PublicBatchRequired();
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
    /// @notice `lock()` / `enable()` on a gate the minter does not consult: `active` is the
    ///         minter's current `lockGate()` (`address(0)` when unset). Story 039 (`pns29m1`).
    error StepLock__NotActiveGate(address active);

    /// @notice A new lock: `holder` burned `steps` of `index` and reserved `reserved` steps.
    event Locked(address indexed holder, uint256 indexed index, uint256 steps, uint256 reserved, uint256 potSteps);
    /// @notice The live holder burned `steps` more of `index`; the reservation is now `reserved`.
    event LockExtended(
        address indexed holder, uint256 indexed index, uint256 steps, uint256 reserved, uint256 potSteps
    );
    /// @notice The holder batch-minted with a live lock, ending it.
    event LockClaimed(address indexed holder, uint256 reserved, uint256 potSteps);
    /// @notice A public batch ended a lapsed lock.
    event LockLapsed(address indexed holder, uint256 reserved, uint256 potSteps);
    /// @notice The owner ended a recorded lock with `clearLock`.
    event LockCleared(address indexed holder, uint256 reserved);
    /// @notice `enable()` passed its price checks.
    event Enabled(uint256 minPrice, uint256 maxPrice, uint256 stepPrice);
    /// @notice `disable()` closed `lock`.
    event Disabled();
    /// @notice `index` was accepted or removed as a lock currency.
    event AcceptedIndexSet(uint256 indexed index, bool accepted);
    /// @notice `maxReservedSteps` changed.
    event MaxReservedStepsSet(uint256 previous, uint256 current);
    /// @notice `maxPriceSpreadBps` changed.
    event MaxPriceSpreadBpsSet(uint256 previous, uint256 current);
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

    /// @param initialOwner       Owner (setters, `enable`/`disable`, `clearLock`).
    /// @param minter_            The lockable batch minter.
    /// @param nftMinter_         NFTMinterV2 (the gate must be authorised as a burner on it).
    /// @param acceptedIndices_   Initial lock currencies; each non-zero and not the minter's
    ///                           `dispatcherIndex()`. Duplicates are listed once.
    /// @param maxReservedSteps_  Must be below the minter's `maxFreePerBatch()`.
    /// @param maxPriceSpreadBps_ `enable()` spread tolerance.
    constructor(
        address initialOwner,
        IStepLockMinter minter_,
        INFTMinterV2 nftMinter_,
        uint256[] memory acceptedIndices_,
        uint256 maxReservedSteps_,
        uint256 maxPriceSpreadBps_
    ) Ownable(initialOwner) {
        if (address(minter_) == address(0) || address(nftMinter_) == address(0)) {
            revert StepLock__ZeroAddress();
        }
        minter = minter_;
        nftMinter = nftMinter_;
        for (uint256 i; i < acceptedIndices_.length; ++i) {
            _setAcceptedIndex(acceptedIndices_[i], true);
        }
        _setMaxReservedSteps(maxReservedSteps_);
        _setMaxPriceSpreadBps(maxPriceSpreadBps_);
    }

    // =====================================================================
    // Lock lifecycle
    // =====================================================================

    /// @notice Burn `steps` protocol NFTs of `index` from `msg.sender` to start or extend a lock.
    /// @dev    With a live lock only its holder may call (extension). Otherwise a new lock needs no
    ///         recorded lock (a lapsed one must first be ended by a public batch) and no pending
    ///         public batch (gap rule). The resulting reservation must not exceed
    ///         `maxReservedSteps`, must stay below the minter's live `maxFreePerBatch`, and must be
    ///         live (`potSteps <= reserved`) so nobody burns into an already-lapsed lock. Effects
    ///         before the burn. ALWAYS burns from `msg.sender`.
    ///
    ///         Right after the `enabled` check (so `NotEnabled` takes precedence), and before any
    ///         state change or burn, the gate requires `minter.lockGate() == address(this)` and
    ///         otherwise reverts `StepLock__NotActiveGate(active)` (story 039, `pns29m1`): a gate the
    ///         minter no longer consults must not burn NFTs for an unenforced reservation.
    ///
    ///         Story 041 (`pns30m1`): after the index/steps checks the gate calls
    ///         `minter.sweepUnmetered()` (never reverts; unmetered pot of at least 1 USDC goes to the
    ///         stream, story 042), then reads `potSteps()`. Admission then requires BOTH the backstop
    ///         (`batchPotSteps() <= reserved`, else `StepLock__WouldBeLapsed(steps, reserved)`; story
    ///         042: the batch-sizing figure, metered with a streamer set, raw without) and the
    ///         existing metered check. Reentrancy chain: gate guard -> minter guard -> streamer
    ///         guard; nothing calls back into the gate.
    /// @param  index Accepted protocol NFT index to burn.
    /// @param  steps Steps to reserve (`steps * NFTS_PER_STEP` NFTs burned).
    function lock(uint256 index, uint256 steps) external whenNotPaused nonReentrant {
        if (!enabled) revert StepLock__NotEnabled();
        address active = minter.lockGate();
        if (active != address(this)) revert StepLock__NotActiveGate(active);
        if (!acceptedIndex[index]) revert StepLock__IndexNotAccepted(index);
        if (steps == 0) revert StepLock__ZeroSteps();

        // Story 041 (`pns30m1`, mitigation 1): sweep unmetered pot into the stream BEFORE the pot
        // read (story 042: unmetered USDC of 1 USDC or more; dust below it is never batchable).
        minter.sweepUnmetered();
        uint256 p = minter.potSteps();
        Lock memory l = _lock;
        bool extending;
        uint256 reserved;
        if (l.holder != address(0) && p <= l.reserved) {
            if (msg.sender != l.holder) revert StepLock__Locked(l.holder, l.reserved);
            extending = true;
            reserved = l.reserved + steps;
        } else {
            if (l.holder != address(0)) revert StepLock__LockRecorded(l.holder);
            if (publicBatchRequired) revert StepLock__PublicBatchRequired();
            reserved = steps;
        }

        uint256 maxReserved = maxReservedSteps;
        if (reserved > maxReserved) revert StepLock__ExceedsMaxReserved(reserved, maxReserved);
        uint256 maxFree = minter.maxFreePerBatch();
        if (reserved >= maxFree) revert StepLock__ExceedsMaxFreePerBatch(reserved, maxFree);
        {
            // Story 041 (`pns30m1`, mitigation 2 backstop), story 042 (`pns31f2`): the pot a batch
            // would size from decides whether a reservation may be born (metered with a streamer
            // set, raw without). `authorize` is unchanged: lapse stays metered.
            uint256 sizing = minter.batchPotSteps();
            if (sizing > reserved) revert StepLock__WouldBeLapsed(sizing, reserved);
        }
        if (p > reserved) revert StepLock__WouldBeLapsed(p, reserved);

        _lock = Lock({holder: msg.sender, reserved: reserved});
        if (extending) {
            emit LockExtended(msg.sender, index, steps, reserved, p);
        } else {
            emit Locked(msg.sender, index, steps, reserved, p);
        }

        nftMinter.burn(msg.sender, index, steps * NFTS_PER_STEP);
    }

    /// @inheritdoc IStepLockGate
    /// @dev    Minter only. NOT gated by pause or `enabled`. Live lock: a non-holder reverts
    ///         `StepLock__Locked(holder, reserved)`; the holder gets `reserved`, the lock ends and
    ///         `publicBatchRequired` is set. No live lock: returns `type(uint256).max`, ends a
    ///         recorded (lapsed) lock and clears `publicBatchRequired` — this is a public batch.
    function authorize(address caller, uint256 potSteps) external onlyMinter nonReentrant returns (uint256 cap) {
        Lock memory l = _lock;
        if (l.holder != address(0) && potSteps <= l.reserved) {
            if (caller != l.holder) revert StepLock__Locked(l.holder, l.reserved);
            delete _lock;
            publicBatchRequired = true;
            emit LockClaimed(l.holder, l.reserved, potSteps);
            return l.reserved;
        }
        if (l.holder != address(0)) {
            delete _lock;
            emit LockLapsed(l.holder, l.reserved, potSteps);
        }
        publicBatchRequired = false;
        return type(uint256).max;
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

    /// @notice Owner emergency lever: end the recorded lock (live or lapsed) with no refund.
    /// @dev    Sets `publicBatchRequired`, so a public batch still separates two locks. Reverts
    ///         `StepLock__NoLock` when no lock is recorded.
    function clearLock() external onlyOwner {
        Lock memory l = _lock;
        if (l.holder == address(0)) revert StepLock__NoLock();
        delete _lock;
        publicBatchRequired = true;
        emit LockCleared(l.holder, l.reserved);
    }

    // =====================================================================
    // Views
    // =====================================================================

    /// @notice The recorded lock and whether it is live at the minter's current `potSteps()`.
    /// @return holder   The holder (`address(0)` when no lock is recorded).
    /// @return reserved The reserved steps.
    /// @return live     True while `potSteps() <= reserved` (a recorded lock that is not live has
    ///                  lapsed and is ended by the next public batch).
    function lockInfo() external view returns (address holder, uint256 reserved, bool live) {
        Lock memory l = _lock;
        holder = l.holder;
        reserved = l.reserved;
        live = holder != address(0) && minter.potSteps() <= reserved;
    }

    /// @notice The accepted lock-currency indices (order not significant).
    function acceptedIndices() external view returns (uint256[] memory) {
        return _acceptedIndices;
    }

    // =====================================================================
    // enable / disable (plan §6)
    // =====================================================================

    /// @notice Open `lock`. Reverts unless there is at least one accepted index and, over the
    ///         accepted prices `p_i = nftMinter.configs(i).price` (USDC, 6 dp):
    ///         `(max - min) * 10_000 <= maxPriceSpreadBps * min` with `min > 0`, and the step price
    ///         `nftMinter.configs(minter.dispatcherIndex()).price` (USDS, 18 dp) is strictly greater
    ///         than `max * PRICE_SCALE`. Last, the minter must already consult this gate
    ///         (`minter.lockGate() == address(this)`), else `StepLock__NotActiveGate(active)`:
    ///         wire the minter (`setLockGate(gate)`) BEFORE enabling (story 039, `pns29m1`).
    /// @dev    The price checks run only here, never on `lock`. A later `disable()` / `enable()`
    ///         re-checks. The active-gate check runs here AND on every `lock`, because an already
    ///         enabled gate can be unwired later; `disable()` stays unchecked so an unwired gate can
    ///         always be switched off.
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

    /// @notice Close `lock`. An existing lock keeps working through `authorize`.
    function disable() external onlyOwner {
        enabled = false;
        emit Disabled();
    }

    // =====================================================================
    // Setters (all callable while paused)
    // =====================================================================

    /// @notice Accept or remove `index` as a lock currency. Accepting rejects index 0 and the
    ///         minter's own `dispatcherIndex()` (the step index).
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

    /// @notice Set the pauser. `address(0)` disables pausing.
    function setPauser(address newPauser) external onlyOwner {
        emit PauserChanged(pauser, newPauser);
        pauser = newPauser;
    }

    /// @notice Pause `lock`. Pauser only. `authorize` is unaffected.
    function pause() external override onlyPauser {
        _pause();
    }

    /// @notice Resume `lock`. Pauser only.
    function unpause() external override onlyPauser {
        _unpause();
    }

    // =====================================================================
    // Internal
    // =====================================================================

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
}
