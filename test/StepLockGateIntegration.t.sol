// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {ITokenMinterV2} from "yield-claim-nft/interfaces/ITokenMinterV2.sol";
import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";

import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {IStepLockMinter} from "../src/interfaces/IStepLockMinter.sol";
import {NudgeDiscountLockableFixture} from "./BatchNFTMinterNudgeDiscountLockable.t.sol";
import {MockNFTMinterV2Burnable} from "./mocks/MockNFTMinterV2Burnable.sol";

/// @dev Story 046 (audit run 29 L-01 `pns29l1`): a smart-wallet lock holder that claims and
///      relocks inside ONE transaction. It is the holder because `authorize`'s caller is the
///      `batchMint` `msg.sender`, and its `nft.safeTransferFrom(address(this), gate, ...)`
///      satisfies the gate's `operator == from`.
contract RelockAttacker {
    BatchNFTMinterNudgeDiscountLockable internal immutable batch;
    IERC1155 internal immutable nft;
    address internal immutable gate;

    constructor(BatchNFTMinterNudgeDiscountLockable batch_, IERC1155 nft_, address gate_, IERC20 usds) {
        batch = batch_;
        nft = nft_;
        gate = gate_;
        usds.approve(address(batch_), type(uint256).max);
    }

    function lock(uint256 id, uint256 amount) external {
        nft.safeTransferFrom(address(this), gate, id, amount, "");
    }

    function _batch(address[] calldata bonusTokens, uint256[] calldata mins) internal returns (uint256 free) {
        (, uint256 total,, uint256 paidCost,,,,) = batch.previewBatchFor(address(this));
        (, uint8 boost,,) = batch.previewBoost();
        (, free,) = batch.batchMint(total, boost, address(this), paidCost, bonusTokens, mins);
    }

    /// Claim (the holder's batch ends the lock), then relock at once.
    function claimAndRelock(uint256 id, uint256 amount, address[] calldata bonusTokens, uint256[] calldata mins)
        external
    {
        _batch(bonusTokens, mins);
        nft.safeTransferFrom(address(this), gate, id, amount, "");
    }

    /// The `pns29l1` shape: claim, top up the raw pot, run its own public batch, relock.
    function claimTopUpBatchRelock(
        IERC20 usdc,
        uint256 topUp,
        uint256 id,
        uint256 amount,
        address[] calldata bonusTokens,
        uint256[] calldata mins
    ) external {
        _batch(bonusTokens, mins); // claim
        usdc.transfer(address(batch), topUp); // raw pot top-up
        require(_batch(bonusTokens, mins) > 0, "RelockAttacker: public batch minted nothing");
        nft.safeTransferFrom(address(this), gate, id, amount, "");
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return this.onERC1155BatchReceived.selector;
    }
}

/// @title StepLockGate — integration with the REAL `BatchNFTMinterNudgeDiscountLockable` (story 037)
///
/// Wires the real gate to the real lockable minter (nft-staking:036) through
/// `NudgeDiscountLockableFixture`, a burnable NFTMinterV2 mock (the gate is an authorised burner) and
/// the real `NudgeStreamerV2` (the pot streams in with `vm.warp`; story 038: only streamed inflow
/// advances a lapse, so every lapse-dependent pot is funded through the streamer). Covers the plan §3.3 bullets that
/// involve a batch: lock-out and lapse, the holder's cap (never boost overflow), early mint,
/// reverting holder batches, re-lock after lapse, view/in-batch `potSteps` agreement, bonus streams
/// and `previewBatchFor`.
abstract contract StepLockGateIntegrationFixture is NudgeDiscountLockableFixture {
    event LockClaimed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 k, uint256 refunded);
    event LockLapsed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 forfeited);
    event TempDiscountApplied(uint256 overflowFree, uint8 boost, uint8 effectivePercent);

    uint256 internal constant P0_USDC = P0 / CONV; // 10 USDC per step
    uint256 internal constant PROTOCOL_PRICE = 5e6; // USDC, 6 dp: below the 10 USDS step (D8 margin)
    uint256 internal constant USDC_DURATION = 10 days;
    uint256 internal constant BONUS_DURATION = 30 days;

    StepLockGate internal gate;
    MockNFTMinterV2Burnable internal burnable;
    NudgeStreamerV2 internal streamer;

    address internal holder = makeAddr("holder");
    address internal other = makeAddr("other");
    address internal donor = makeAddr("donor");

    function setUp() public virtual override {
        super.setUp();

        // Swap the fixture's NFTMinterV2 mock for the burnable one, configured identically.
        burnable = new MockNFTMinterV2Burnable();
        burnable.setStakedToken(nft);
        burnable.setConfig(IDX, P0, GROWTH_BPS);
        burnable.setPrimeToken(IDX, address(usds));
        burnable.setDispatcher(IDX, address(disp));
        burnable.setAuthorizedMinter(address(batch), true);
        for (uint256 id = 1; id <= 3; ++id) {
            burnable.setConfig(id, PROTOCOL_PRICE, 2);
        }
        minter = burnable;

        streamer = new NudgeStreamerV2(owner);

        uint256[] memory accepted = new uint256[](3);
        accepted[0] = 1;
        accepted[1] = 2;
        accepted[2] = 3;
        gate =
            new StepLockGate(owner, IStepLockMinter(address(batch)), INFTMinterV2(address(burnable)), IERC1155(address(nft)), accepted, 10, 10, 1);
        burnable.setAuthorizedBurner(address(gate), true);
        // Story 043: a lock is a transfer; bubble the gate's own revert reasons through the mock.
        nft.setBubbleReceiverReverts(true);

        vm.startPrank(owner);
        batch.setTokenMinter(ITokenMinterV2(address(burnable)));
        batch.setNudgeStreamer(address(streamer));
        streamer.registerStream(address(batch), address(usdc), USDC_DURATION);
        streamer.registerStream(address(batch), address(phUSD), BONUS_DURATION);
        streamer.registerStream(address(batch), address(kendu), BONUS_DURATION);
        batch.setLockGate(address(gate));
        gate.setPauser(pauser);
        gate.enable();
        vm.stopPrank();

        usdc.mint(donor, 1_000_000e6);
        phUSD.mint(donor, 1_000_000e18);
        kendu.mint(donor, 1_000_000e18);
        vm.startPrank(donor);
        usdc.approve(address(streamer), type(uint256).max);
        phUSD.approve(address(streamer), type(uint256).max);
        kendu.approve(address(streamer), type(uint256).max);
        vm.stopPrank();

        address[2] memory users = [holder, other];
        for (uint256 i; i < users.length; ++i) {
            usds.mint(users[i], CALLER_USDS);
            vm.prank(users[i]);
            usds.approve(address(batch), type(uint256).max);
            for (uint256 id = 1; id <= 3; ++id) {
                nft.mint(users[i], id, 10);
            }
        }
    }

    // ---- helpers ----

    struct Preview {
        uint256 free;
        uint256 total;
        uint256 paid;
        uint256 paidCost;
        uint256 owed;
        uint256 potUSD;
        uint256 nextStepUSDC;
        bool lockedOut;
    }

    function _previewFor(address who) internal view returns (Preview memory p) {
        (p.free, p.total, p.paid, p.paidCost, p.owed, p.potUSD, p.nextStepUSDC, p.lockedOut) =
            batch.previewBatchFor(who);
    }

    function _batchAs(address who) internal returns (uint256 totalPaid, uint256 free, uint256 paid) {
        Preview memory p = _previewFor(who);
        (, uint8 boost,,) = batch.previewBoost();
        vm.prank(who);
        return batch.batchMint(p.total, boost, recipient, p.paidCost, _bonusTokens(), _zeros());
    }

    function _donate(address token, uint256 amount) internal {
        vm.prank(donor);
        streamer.collectNudge(address(batch), token, amount);
    }

    /// @dev Story 038: fund the pot through the streamer and let it stream out COMPLETELY (two
    ///      windows, so the per-second floor leaves no dust in the buffer). This is METERED
    ///      inflow, the only kind that advances a lapse. Un-flushed until the next batch, which
    ///      `potSteps()` / `previewBatchFor` count exactly as the in-batch credit does.
    ///      Replaces `_fundPot` (a direct mint, which no longer advances a lapse) at every
    ///      lapse-dependent call site in this file.
    function _streamPot(uint256 usdcAmount) internal {
        _donate(address(usdc), usdcAmount);
        vm.warp(block.timestamp + 2 * USDC_DURATION);
    }

    /// @dev Story 043: lock / extend by transferring `steps` NFTs of `index` to the gate.
    function _lock(address who, uint256 index, uint256 steps) internal {
        vm.prank(who);
        nft.safeTransferFrom(who, address(gate), index, steps, "");
    }

    function _one(uint256 x) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = x;
    }

    /// @dev Protocol NFTs of `id` burned so far: minted (10 each to `holder` and `other`) minus
    ///      what is still held by them and the gate.
    function _burnedOf(uint256 id) internal view returns (uint256) {
        return 20 - nft.balanceOf(holder, id) - nft.balanceOf(other, id) - nft.balanceOf(address(gate), id);
    }

    function _assertGateAccounting(string memory label) internal view {
        for (uint256 id = 1; id <= 3; ++id) {
            (uint256 bal, uint256 acc) = gate.accounting(id);
            assertEq(bal, acc, label);
        }
    }

    function _lockState() internal view returns (address h, uint256 reserved, bool live) {
        return gate.lockInfo();
    }

    function _countTempDiscount(Vm.Log[] memory logs) internal view returns (uint256 n) {
        bytes32 topic = TempDiscountApplied.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(batch) && logs[i].topics[0] == topic) n++;
        }
    }

}

/// @dev Story 038: the shared setup and helpers above are an abstract fixture so that
///      `StepLockGateH01Regression.t.sol` can extend them without re-running these tests.
contract StepLockGateIntegrationTest is StepLockGateIntegrationFixture {
    // =====================================================================
    // 1. Lock-out, then lapse: the public mints the whole pot
    // =====================================================================

    function test_NonHolderLockedOut_untilLapse_thenMintsWholePot() public {
        _streamPot(2 * P0_USDC);
        _lock(holder, 1, 3);
        assertEq(nft.balanceOf(holder, 1), 7, "3 steps take 3 of index 1 from the holder (story 043: 1 burned, 2 escrowed)");
        assertEq(nft.balanceOf(other, 1), 10, "third party untouched");

        // potSteps 2 <= 3: locked out. The refusal comes from the gate before any value moves.
        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        uint256 otherUsds = usds.balanceOf(other);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, 3));
        batch.batchMint(total, 0, recipient, paidCost, _bonusTokens(), _zeros());

        // Pot reaches reserved (3): still locked.
        _streamPot(P0_USDC);
        assertEq(batch.potSteps(), 3);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, 3));
        batch.batchMint(total, 0, recipient, paidCost, _bonusTokens(), _zeros());

        // Pot reaches reserved + 1 (4): lapsed. The public mints the WHOLE pot.
        _streamPot(P0_USDC);
        assertEq(batch.potSteps(), 4);
        Preview memory p = _previewFor(other);
        assertFalse(p.lockedOut);
        assertEq(p.free, 4);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 3 - 1);
        (uint256 totalPaid, uint256 free, uint256 paid) = _batchAs(other);
        assertEq(free, 4, "whole pot minted free");
        assertEq(nft.balanceOf(recipient, IDX), free + paid, "NFTs minted");
        assertEq(usds.balanceOf(other), otherUsds - totalPaid);
        assertEq(batch.pendingBuyUSDC(), 4 * P0_USDC, "whole pot reserved");
        assertEq(batch.availablePotUSDC(), 0, "no pot left");
        (address h,,) = _lockState();
        assertEq(h, address(0), "lapse ended the recorded lock");
        assertEq(gate.lockEndedAt(), block.timestamp, "lapse-ending batch starts the relock cooldown");
    }

    // =====================================================================
    // 2. Holder's batch capped at `reserved`; leftover is pot, not boost overflow
    // =====================================================================

    function test_HolderBatchCapped_leftoverStaysPot_notOverflow() public {
        // A boost would apply to any pot past maxFreePerBatch; the lock cap must never feed it.
        vm.startPrank(owner);
        batch.setMaxFreePerBatch(5);
        batch.setOverflowNFTsPerBoostPoint(1);
        batch.setMaxBoost(10);
        gate.setMaxReservedSteps(4);
        vm.stopPrank();

        _lock(holder, 2, 4);
        // 3.5 steps: live (3 <= 4); the holder takes 3, half a step stays.
        _streamPot(3 * P0_USDC + P0_USDC / 2);
        Preview memory p = _previewFor(holder);
        assertEq(p.free, 3);
        (uint256 overflowFree, uint8 boost,,) = batch.previewBoost();
        assertEq(overflowFree, 0, "no overflow");
        assertEq(boost, 0);

        vm.recordLogs();
        vm.expectEmit(address(gate));
        emit LockClaimed(holder, 4, 3, 3, 4 - 3);
        (, uint256 free, uint256 paid) = _batchAs(holder);
        assertEq(_countTempDiscount(vm.getRecordedLogs()), 0, "no TempDiscountApplied");
        assertEq(free, 3);
        assertEq(nft.balanceOf(recipient, IDX), free + paid);
        assertEq(batch.pendingBuyUSDC(), 3 * P0_USDC, "only the USDC backing free * P0 reserved");
        assertEq(batch.availablePotUSDC(), P0_USDC / 2, "fractional remainder stays pot");
        assertEq(gate.lockEndedAt(), block.timestamp, "claim starts the relock cooldown");
    }

    function test_HolderCapBindsAtReserved_potEqualsReserved() public {
        _lock(holder, 1, 3);
        _streamPot(3 * P0_USDC);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 3, "never more than reserved");
        assertEq(batch.availablePotUSDC(), 0);
    }

    // =====================================================================
    // 3. Early mint forfeits undelivered steps
    // =====================================================================

    function test_HolderMintsEarly_smallerBatch_lockEnds() public {
        _lock(holder, 1, 5);
        _streamPot(2 * P0_USDC);
        vm.expectEmit(address(gate));
        emit LockClaimed(holder, 5, 2, 2, 5 - 2);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2, "pot-forced smaller batch");
        (address h,,) = _lockState();
        assertEq(h, address(0), "lock ended");

        // The undelivered steps are forfeit: the next pot is public (no lock may form until the
        // relock cooldown ends; story 046).
        // The paid mints raised P0 by 1 bp each, so fund 3.5 steps' USDC for 3 whole steps.
        _streamPot(3 * P0_USDC + P0_USDC / 2);
        assertFalse(_previewFor(other).lockedOut);
        (, free,) = _batchAs(other);
        assertEq(free, 3);
    }

    // =====================================================================
    // 4. A reverting holder batch leaves the lock intact
    // =====================================================================

    function test_HolderBatch_potBelowOneStep_revertsNoDiscount_lockSurvives() public {
        _lock(holder, 1, 3);
        _streamPot(P0_USDC / 2);
        assertEq(batch.potSteps(), 0);
        vm.prank(holder);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
        (address h, uint256 reserved, bool live) = _lockState();
        assertEq(h, holder, "lock survives");
        assertEq(reserved, 3);
        assertTrue(live);
        assertEq(gate.lockEndedAt(), 0, "a reverted claim ends nothing");
    }

    function test_HolderBatch_totalMismatch_lockSurvives() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        Preview memory p = _previewFor(holder);
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(
                BatchNFTMinterNudgeDiscountLockable.BatchMint__TotalMismatch.selector, p.total, p.total + 1
            )
        );
        batch.batchMint(p.total + 1, 0, recipient, p.paidCost, _bonusTokens(), _zeros());
        (address h, uint256 reserved,) = _lockState();
        assertEq(h, holder, "lock survives");
        assertEq(reserved, 3);
        assertEq(gate.lockEndedAt(), 0, "a reverted claim ends nothing");

        // And the holder can still claim afterwards.
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2);
    }

    // =====================================================================
    // 5. Re-lock after a lapse, and after a claim (relock cooldown, story 046; was gap rule D2)
    // =====================================================================

    function test_LockOnLapsedLock_blockedUntilPublicBatch_thenNewHolder() public {
        _lock(holder, 1, 2);
        _streamPot(3 * P0_USDC); // lapsed (3 > 2), still recorded
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__LockRecorded.selector, holder));
        nft.safeTransferFrom(other, address(gate), 1, 5, "");

        // A public batch ends it (the former holder could too, D2; here a third party does).
        address third = makeAddr("third");
        usds.mint(third, CALLER_USDS);
        vm.prank(third);
        usds.approve(address(batch), type(uint256).max);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 2, 3, 2 - 1);
        _batchAs(third);

        // Story 046 (R2): the lapse-ending batch started the relock cooldown.
        uint256 allowedAt = gate.relockAllowedAt();
        assertEq(allowedAt, block.timestamp + 1 hours);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(other, address(gate), 3, 2, "");
        vm.warp(allowedAt);
        _lock(other, 3, 2);
        (address h, uint256 reserved, bool live) = _lockState();
        assertEq(h, other, "caller became the new holder");
        assertEq(reserved, 2);
        assertTrue(live);
        assertEq(nft.balanceOf(other, 3), 8);
    }

    function test_Cooldown_afterClaim_newLockWaitsForCooldown_notPublicBatch() public {
        _lock(holder, 1, 2);
        _streamPot(2 * P0_USDC);
        _batchAs(holder);
        uint256 endedAt = block.timestamp;
        assertEq(gate.relockAllowedAt(), endedAt + 1 hours);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, endedAt + 1 hours));
        nft.safeTransferFrom(other, address(gate), 1, 1, "");

        // A public batch inside the cooldown does not open it (the gap rule is gone): lengthen the
        // cooldown to a week, stream ~3 steps in a day and let `other` batch them publicly.
        vm.prank(owner);
        gate.setRelockCooldownHours(168);
        uint256 allowedAt = endedAt + 168 hours;
        _donate(address(usdc), 30 * P0_USDC);
        vm.warp(block.timestamp + 1 days);
        (, uint256 free,) = _batchAs(other); // public batch (no lock recorded)
        assertGt(free, 0, "a real public batch");
        assertEq(gate.relockAllowedAt(), allowedAt, "a public batch with no lock does not restart it");
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(other, address(gate), 1, 1, "");

        // Only time opens it. The stream kept metering, so batch the pot out publicly first.
        vm.warp(allowedAt);
        _batchAs(other);
        _lock(other, 1, 1);
        (address h,,) = _lockState();
        assertEq(h, other);
    }

    // =====================================================================
    // 6. View `potSteps()` (used by lock) agrees with the in-batch figure across a warp
    // =====================================================================

    function test_PotStepsView_agreesWithInBatchFigure_unflushedStream() public {
        // 100 USDC streams over 10 days: 1 step per day, nothing flushed until a batch.
        _donate(address(usdc), 100 * P0_USDC / 10);
        vm.warp(block.timestamp + 2 days + 1 hours);
        assertEq(usdc.balanceOf(address(batch)), 0, "nothing flushed yet");
        uint256 viewSteps = batch.potSteps();
        assertEq(viewSteps, 2);

        // Lock exactly at the view figure: live at birth (lock() reads the same view).
        _lock(holder, 1, viewSteps);

        // Same block: the in-batch figure equals the view, so the public is locked out.
        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, viewSteps));
        batch.batchMint(total, 0, recipient, paidCost, _bonusTokens(), _zeros());

        // Warp until the un-flushed view reads reserved + 1; the in-batch figure must agree.
        vm.warp(block.timestamp + 1 days);
        uint256 viewLater = batch.potSteps();
        assertEq(viewLater, 3);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, viewSteps, viewLater, viewSteps - 1);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, viewLater, "in-batch potSteps == view");
    }

    function test_Lock_bornLapsedAgainstUnflushedStream_reverts() public {
        _donate(address(usdc), 10 * P0_USDC);
        vm.warp(block.timestamp + 5 days + 1 hours); // just over 5 steps accrued, un-flushed
        assertEq(batch.potSteps(), 5);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 5, 4));
        nft.safeTransferFrom(holder, address(gate), 1, 4, "");
        _lock(holder, 1, 5);
    }

    // =====================================================================
    // 7. The holder's batch collects the full bonus streams accrued during the lock
    // =====================================================================

    function test_HolderBatch_collectsFullBonusStreams() public {
        _lock(holder, 1, 3);
        // 3.5 steps over 10 days (stream accrual floors): 3 whole steps, still live at 3 reserved.
        _donate(address(usdc), 3 * P0_USDC + P0_USDC / 2);
        _donate(address(phUSD), 300e18); // over 30 days
        _donate(address(kendu), 600e18);
        vm.warp(block.timestamp + 10 days);

        uint256 phExpected =
            IERC20(address(phUSD)).balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(phUSD));
        uint256 kExpected = kendu.balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(kendu));
        assertGt(phExpected, 0);
        assertGt(kExpected, 0);
        uint256 phBefore = IERC20(address(phUSD)).balanceOf(recipient);

        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 3);
        assertEq(IERC20(address(phUSD)).balanceOf(recipient) - phBefore, phExpected, "full phUSD stream");
        assertEq(kendu.balanceOf(recipient), kExpected, "full Kendu stream");
    }

    // =====================================================================
    // 8. previewBatchFor matches outcomes and lockedOut
    // =====================================================================

    function test_PreviewBatchFor_matchesOutcomes() public {
        _lock(holder, 1, 4);
        _streamPot(2 * P0_USDC + P0_USDC / 2);

        Preview memory po = _previewFor(other);
        assertTrue(po.lockedOut, "other locked out");
        assertEq(po.free, 0);
        assertEq(po.total, 0);
        assertGt(po.potUSD, 0, "pot still reported");

        Preview memory ph = _previewFor(holder);
        assertFalse(ph.lockedOut);
        assertEq(ph.free, 2);

        uint256 before = usds.balanceOf(holder);
        (uint256 totalPaid, uint256 free, uint256 paid) = _batchAs(holder);
        assertEq(free, ph.free);
        assertEq(free + paid, ph.total);
        assertEq(paid, ph.paid);
        assertEq(totalPaid, ph.paidCost, "exact cost");
        assertEq(before - usds.balanceOf(holder), ph.paidCost);

        // After the claim there is no live lock: nobody is locked out.
        _streamPot(P0_USDC);
        po = _previewFor(other);
        assertFalse(po.lockedOut);
        (, free,) = _batchAs(other);
        assertEq(free, po.free);
    }

    // =====================================================================
    // 9. Admin levers against the real minter
    // =====================================================================

    function test_GatePausedOrDisabled_minterStillBatches_holderStillClaims() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        vm.prank(pauser);
        gate.pause();
        vm.prank(owner);
        gate.disable();
        assertTrue(_previewFor(other).lockedOut, "lock still enforced");
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2);
    }

    function test_ClearLock_unblocksPublic() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        vm.prank(owner);
        gate.clearLock();
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 2);
    }

    // =====================================================================
    // 10. Story 038 (audit run 29 H-01): lapse is decided on the METERED pot
    // =====================================================================

    /// @dev Direct transfers never advance a lapse in the transaction they land: with a raw pot
    ///      far past the reservation, the lock is still live and the public is still refused.
    ///      Story 041 (`pns30m1`, amended from story 038): the direct transfer is no longer frozen
    ///      under the lock. The next sweep (here permissionless; any batch or lock also sweeps)
    ///      pushes it into the stream, where it is metered out to the public: 20 steps over the
    ///      10-day window = 2 steps a day, so the 3-step lock lapses on schedule (~2 days).
    function test_DirectFunding_neverLapses_publicStillRefused() public {
        _lock(holder, 1, 3);
        _fundPot(20 * P0_USDC); // raw pot 20 steps, metered 0
        assertEq(batch.potSteps(), 0, "direct mint is not metered");
        assertEq(batch.availablePotUSDC(), 20 * P0_USDC, "raw pot 20 steps");
        assertEq(batch.batchPotSteps(), 0, "story 042: the sizing figure models the sweep: nothing batchable");
        (address h,, bool live) = _lockState();
        assertEq(h, holder);
        assertTrue(live, "raw pot >> reserved, lock still live");
        assertTrue(_previewFor(other).lockedOut);
        // `previewBatch` models the entry sweep (nothing metered: total 0), so quote 1 to reach the
        // gate. The refusal reverts the whole batch, its entry sweep included.
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, 3));
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
        assertEq(batch.availablePotUSDC(), 20 * P0_USDC, "the reverted batch swept nothing");

        // Anyone sweeps: the 20 steps go to the stream buffer, not to the holder.
        vm.prank(other);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 0, "swept");
        (, uint256 buffer,,) = streamer.streams(address(batch), address(usdc));
        assertEq(buffer, 20 * P0_USDC, "public subsidy over the window");

        vm.warp(block.timestamp + 1 days + 1 hours);
        assertEq(batch.potSteps(), 2, "2 steps a day");
        (,, live) = _lockState();
        assertTrue(live, "at <= reserved: still live");
        vm.warp(block.timestamp + 1 days);
        assertEq(batch.potSteps(), 4, "reserved + 1: lapsed on schedule");
        (,, live) = _lockState();
        assertFalse(live);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 3 - 1);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 4, "the public mints the metered pot");
    }

    /// @dev A natural, streamer-only lapse behaves exactly as story 037 specifies.
    function test_NaturalStreamedLapse_asStory037() public {
        _lock(holder, 1, 3);
        _donate(address(usdc), 100 * P0_USDC / 10); // 1 step per day over 10 days
        vm.warp(block.timestamp + 3 days + 1 hours);
        assertEq(batch.potSteps(), 3, "at reserved: live");
        assertTrue(_previewFor(other).lockedOut);

        vm.warp(block.timestamp + 1 days);
        assertEq(batch.potSteps(), 4, "reserved + 1: lapsed");
        (,, bool live) = _lockState();
        assertFalse(live);
        Preview memory p = _previewFor(other);
        assertFalse(p.lockedOut);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 3 - 1);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 4, "public mints the whole pot");
        assertEq(batch.availablePotUSDC(), 0);
        (address h,,) = _lockState();
        assertEq(h, address(0));
        assertEq(gate.lockEndedAt(), block.timestamp, "lapse-ending batch starts the relock cooldown");
    }

    /// @dev Griefing: repeated 1-wei `collectNudge`s by a third party settle the stream TO the
    ///      minter outside any `batchMint`. Every such settle is metered, so metered `potSteps`
    ///      tracks the whole streamed pot and still reaches `reserved + 1`; a public batch then
    ///      lapses the lock. This fixture leaves `minRestart[USDC] == 0` (restart on every deposit),
    ///      so each 1-wei deposit recomputes the rate over a fresh window, which slows, but never
    ///      stops, the release. Story 040 added the per-token restart minimum that removes the slow
    ///      down; with it set (the deployment sets 1 USDC), see
    ///      `test_Griefing_oneWeiCollectNudge_belowMinRestart_noStretch`.
    function test_Griefing_oneWeiCollectNudge_cannotKeepLockAlive() public {
        _lock(holder, 1, 3);
        _donate(address(usdc), 100 * P0_USDC / 10);
        address griefer = makeAddr("griefer");
        usdc.mint(griefer, 1_000);
        vm.prank(griefer);
        usdc.approve(address(streamer), type(uint256).max);

        uint256 i;
        while (batch.potSteps() <= 3) {
            vm.warp(block.timestamp + 6 hours);
            vm.prank(griefer);
            streamer.collectNudge(address(batch), address(usdc), 1);
            // Metered == every USDC the streamer has delivered (minus nothing: no batch yet).
            assertEq(
                batch.potSteps(),
                (usdc.balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(usdc))) / P0_USDC,
                "every settle is metered"
            );
            require(++i < 200, "lapse never reached");
        }
        assertGt(usdc.balanceOf(address(batch)), 0, "settled outside batchMint");
        uint256 steps = batch.potSteps();
        assertEq(steps, 4);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, steps, 3 - 1);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, steps);
    }

    /// @dev Story 041 (`pns30m1`) INVERSION of story 038's
    ///      "`lock()` reads the metered view: a raw pot past `reserved` does not make the new lock
    ///      born lapsed". `lock()` now sweeps first: the 10 unmetered steps go into the stream
    ///      buffer, where they are metered out to the public (1 step a day over the 10-day window),
    ///      so the 3-step lock is admitted over a pot it can SEE and lapses on schedule.
    function test_Lock_succeedsWhenRawPotExceedsReserved_butMeteredDoesNot() public {
        _streamPot(2 * P0_USDC); // 2 metered steps
        _fundPot(10 * P0_USDC); // + 10 unmetered steps
        assertEq(batch.potSteps(), 2);
        assertEq(batch.availablePotUSDC() / P0_USDC, 10, "10 unmetered steps on the minter");
        assertEq(batch.batchPotSteps(), 2, "story 042: the sizing figure models the sweep: metered only");

        // Below the metered figure a lock is still born lapsed (the sweep in the reverted call is
        // rolled back with it).
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 2, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
        assertEq(batch.availablePotUSDC() / P0_USDC, 10, "reverted lock swept nothing");

        // A 3-step lock: the sweep moves the 10 unmetered steps into the stream, raw == metered == 2.
        _lock(holder, 1, 3);
        (address h, uint256 reserved, bool live) = _lockState();
        assertEq(h, holder);
        assertEq(reserved, 3);
        assertTrue(live, "lockInfo agrees: live");
        assertEq(batch.batchPotSteps(), 2, "nothing unmetered left");
        (, uint256 buffer,,) = streamer.streams(address(batch), address(usdc));
        assertEq(buffer, 10 * P0_USDC, "the 10 funded steps are in the stream buffer");

        // ...and the lock lapses on schedule: reserved + 1 = 4 metered steps after ~2 days.
        vm.warp(block.timestamp + 1 days + 1 hours);
        assertEq(batch.potSteps(), 3);
        (,, live) = _lockState();
        assertTrue(live);
        vm.warp(block.timestamp + 1 days);
        assertEq(batch.potSteps(), 4);
        (,, live) = _lockState();
        assertFalse(live, "lapsed on schedule");
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 3 - 1);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 4);
    }

    /// @dev View `potSteps()` (and so `lock()`/`lockInfo`) and `previewBatchFor` agree with the
    ///      in-batch `authorize` argument (read off `LockClaimed`) after a third-party settle, an
    ///      un-flushed stream AND a direct donation, all at once.
    function test_PotStepsView_agreesWithInBatch_thirdPartySettle_unflushed_donation() public {
        _lock(holder, 1, 8);
        _donate(address(usdc), 100 * P0_USDC / 10); // 1 step/day
        vm.warp(block.timestamp + 2 days + 1 hours);

        // Third-party settle lands ~2 steps outside any batch.
        address third = makeAddr("third");
        usdc.mint(third, 1);
        vm.startPrank(third);
        usdc.approve(address(streamer), 1);
        streamer.collectNudge(address(batch), address(usdc), 1);
        vm.stopPrank();
        assertGt(usdc.balanceOf(address(batch)), 0);

        // More un-flushed accrual, plus a direct donation that must not count.
        vm.warp(block.timestamp + 2 days);
        _fundPot(5 * P0_USDC);
        uint256 viewSteps = batch.potSteps();
        assertGe(viewSteps, 3);
        assertLe(viewSteps, 8, "still live");
        uint256 rawSteps =
            (usdc.balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(usdc))) / P0_USDC;
        assertEq(rawSteps, viewSteps + 5, "the donation is pot but not metered");
        assertEq(batch.batchPotSteps(), viewSteps, "story 042: batchPotSteps() is the metered sizing figure");
        assertTrue(_previewFor(other).lockedOut, "previewBatchFor: other locked out");
        Preview memory ph = _previewFor(holder);
        assertFalse(ph.lockedOut);
        // Story 041 (`pns30m1`): the holder's batch sweeps the donation into the stream at entry,
        // so it pays out of the METERED pot only (was: the raw pot, capped at reserved = 8).
        assertEq(ph.free, viewSteps, "holder's batch: the metered pot; the donation is swept");

        vm.expectEmit(address(gate));
        emit LockClaimed(holder, 8, viewSteps, viewSteps, 8 - viewSteps);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, ph.free, "preview == outcome");
        (, uint256 buffer,,) = streamer.streams(address(batch), address(usdc));
        assertGe(buffer, 5 * P0_USDC, "the donation is in the stream buffer, for the public");
    }

    /// @dev Story 040/041 (`pns30m1` guard (b)): with the deployment's 1 USDC restart minimum, 1-wei
    ///      `collectNudge`s are credited but never restart the window, so they cannot stretch the
    ///      release. 1 step a day, 3 reserved: the lock lapses after ~4 days however often the
    ///      griefer pokes.
    function test_Griefing_oneWeiCollectNudge_belowMinRestart_noStretch() public {
        vm.prank(owner);
        streamer.setMinRestart(address(usdc), 1e6);
        _lock(holder, 1, 3);
        _donate(address(usdc), 100 * P0_USDC / 10); // 1 step per day over 10 days
        uint256 start = block.timestamp;
        address griefer = makeAddr("griefer");
        usdc.mint(griefer, 1_000);
        vm.prank(griefer);
        usdc.approve(address(streamer), type(uint256).max);

        while (batch.potSteps() <= 3) {
            vm.warp(block.timestamp + 1 hours);
            vm.prank(griefer);
            streamer.collectNudge(address(batch), address(usdc), 1);
            require(block.timestamp - start <= 5 days, "release stretched");
        }
        assertLe(block.timestamp - start, 4 days + 1 hours, "lapse on the un-stretched schedule");
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 3 - 1);
        _batchAs(other);
    }

    // =====================================================================
    // 11. Story 043: escrow end to end with the real lockable minter
    // =====================================================================

    event BurnDeferred(uint256 indexed id, uint256 amount);

    /// @dev Claim: k = free delivered; k burned in total (1 at lock + k - 1 at claim); the rest is
    ///      owed and withdrawn by the holder.
    function test_Escrow_claim_burnsFree_refundsRest_withdraw() public {
        _lock(holder, 1, 5);
        assertEq(_burnedOf(1), 1, "compulsory burn at lock");
        assertEq(nft.balanceOf(address(gate), 1), 4, "rest in escrow");
        _streamPot(2 * P0_USDC);
        vm.expectEmit(address(gate));
        emit LockClaimed(holder, 5, 2, 2, 3);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2);
        assertEq(_burnedOf(1), free, "a claim burns exactly the free it delivered");
        assertEq(gate.owed(holder, 1), 3);
        _assertGateAccounting("claimed");
        vm.prank(holder);
        gate.withdraw(_one(1));
        assertEq(nft.balanceOf(holder, 1), 10 - free, "holder paid exactly free NFTs");
        _assertGateAccounting("withdrawn");
    }

    /// @dev Lapse: the whole escrow is forfeited and burned in the public batch.
    function test_Escrow_lapse_forfeitsWholeEscrow() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 2);
        _batchAs(other);
        assertEq(_burnedOf(1), 3, "the whole lock burned");
        assertEq(gate.owed(holder, 1), 0, "a lapse refunds nothing");
        assertEq(nft.balanceOf(address(gate), 1), 0);
        _assertGateAccounting("lapsed");
    }

    /// @dev Story 044: a lapsed lock that the OWNER clears forfeits exactly as a public batch would.
    ///      Nothing is owed, the escrow is burned in the clear tx, and (story 046) the clear starts
    ///      the relock cooldown: a new holder can lock only once it has run, a public batch or not.
    function test_ClearLock_lapsedLock_forfeits_thenCooldown_newHolder() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        assertEq(batch.potSteps(), 4, "lapsed: 4 > 3");
        (,, bool live) = _lockState();
        assertFalse(live);

        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 2);
        vm.prank(owner);
        gate.clearLock();

        assertEq(gate.owed(holder, 1), 0, "a lapse refunds nothing, clearLock included");
        assertEq(gate.totalOwed(1), 0);
        assertEq(gate.pendingBurn(1), 0);
        assertEq(_burnedOf(1), 3, "the whole lock burned");
        assertEq(nft.balanceOf(address(gate), 1), 0);
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        uint256 allowedAt = gate.relockAllowedAt();
        assertEq(allowedAt, block.timestamp + 1 hours);
        _assertGateAccounting("lapsed clear");

        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(other, address(gate), 2, 2, "");

        (, uint256 free,) = _batchAs(other); // public batch: the whole pot
        assertEq(free, 4);
        assertEq(gate.relockAllowedAt(), allowedAt, "a public batch does not open the cooldown");
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(other, address(gate), 2, 2, "");

        vm.warp(allowedAt);
        _lock(other, 2, 2);
        (address h, uint256 reserved, bool liveNew) = _lockState();
        assertEq(h, other, "new holder once the cooldown ran");
        assertEq(reserved, 2);
        assertTrue(liveNew);
        _assertGateAccounting("new lock");
    }

    /// @dev k pin (a): streamer set; k equals `batchMint`'s returned `free`.
    function test_KPin_a_streamerSet_kEqualsFree() public {
        _lock(holder, 2, 6);
        _streamPot(3 * P0_USDC + P0_USDC / 2);
        uint256 before = _burnedOf(2);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 3);
        assertEq(_burnedOf(2), free, "k == free (streamer)");
        assertEq(before, 1);
        assertEq(gate.owed(holder, 2), 6 - free);
    }

    /// @dev k pin (b): NO streamer. The metered `potSteps` (0) is below the raw pot the batch is
    ///      sized from (3 steps); the gate reads `batchPotSteps()` and still burns exactly `free`.
    function test_KPin_b_noStreamer_meteredBelowRaw_kEqualsFree() public {
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        _lock(holder, 1, 5);
        _fundPot(3 * P0_USDC);
        assertEq(batch.potSteps(), 0, "metered figure: nothing streamed");
        assertEq(batch.batchPotSteps(), 3, "raw sizing pot: 3 steps");
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 3, "the batch pays the raw pot");
        assertEq(_burnedOf(1), free, "k == free (no streamer, potSteps < potFree)");
        assertEq(gate.owed(holder, 1), 5 - free);
        _assertGateAccounting("no streamer");
    }

    /// @dev k pin (c): the owner lowers `maxFreePerBatch` below a live reservation.
    function test_KPin_c_maxFreeBelowReserved_kEqualsFree() public {
        _lock(holder, 1, 6);
        _streamPot(5 * P0_USDC);
        vm.prank(owner);
        batch.setMaxFreePerBatch(2);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2);
        assertEq(_burnedOf(1), free, "k == free (maxFreePerBatch below reserved)");
        assertEq(gate.owed(holder, 1), 4);
    }

    /// @dev The gate's burner right revoked mid-life: the holder's batch still completes, the burns
    ///      stay pending, and `settle()` burns them after re-authorisation.
    function test_BurnerRevoked_claimCompletes_settleLater() public {
        _lock(holder, 1, 4);
        _streamPot(3 * P0_USDC);
        burnable.setAuthorizedBurner(address(gate), false);
        vm.expectEmit(address(gate));
        emit BurnDeferred(1, 2);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 3, "the mint completes");
        assertEq(gate.pendingBurn(1), 2);
        _assertGateAccounting("deferred");
        burnable.setAuthorizedBurner(address(gate), true);
        gate.settle();
        assertEq(gate.pendingBurn(1), 0);
        assertEq(_burnedOf(1), free);
        _assertGateAccounting("settled");
    }

    /// @dev The previous holder's lapse (5, burn deferred) is settled inside the next holder's
    ///      claim of 7: 12 burned in total.
    function test_PrevLapseSettledInNextClaim_12Burned() public {
        _lock(holder, 1, 5);
        _streamPot(6 * P0_USDC);
        burnable.setAuthorizedBurner(address(gate), false);
        _batchAs(other); // public batch ends the lapsed lock; its 4 forfeits stay pending
        assertEq(gate.pendingBurn(1), 4);
        burnable.setAuthorizedBurner(address(gate), true);

        vm.warp(gate.relockAllowedAt()); // story 046: the lapse-ending batch started the cooldown
        _lock(other, 2, 7);
        _streamPot(7 * P0_USDC + P0_USDC / 2);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 7);
        assertEq(gate.pendingBurn(1), 0, "the claim's settle burned the old lapse");
        assertEq(_burnedOf(1) + _burnedOf(2), 12, "5 + 7");
        assertEq(gate.owed(other, 2), 0);
        _assertGateAccounting("12");
    }
}

/// @title Story 046: the relock cooldown closes same-transaction claim-and-relock (`pns29l1`)
/// @dev   The gap rule (D2) never stopped a contract from claiming, topping up the raw pot, running
///        its own "public" batch and relocking in one transaction. A time-based cooldown makes any
///        same-transaction (indeed same-block) relock impossible: `lockEndedAt` is written in the
///        claim and `block.timestamp < lockEndedAt + hours * 1 hours` for the rest of the tx.
contract StepLockGateRelockCooldownRegressionTest is StepLockGateIntegrationFixture {
    RelockAttacker internal attacker;

    function setUp() public override {
        super.setUp();
        attacker = new RelockAttacker(batch, IERC1155(address(nft)), address(gate), IERC20(address(usds)));
        usds.mint(address(attacker), CALLER_USDS);
        usdc.mint(address(attacker), 100 * P0_USDC);
        for (uint256 id = 1; id <= 3; ++id) {
            nft.mint(address(attacker), id, 10);
        }
    }

    function _nftBalances(address who) internal view returns (uint256[4] memory b) {
        for (uint256 id = 0; id <= 3; ++id) {
            b[id] = nft.balanceOf(who, id);
        }
    }

    function test_SmartWallet_claimAndRelock_sameTx_revertsRelockCooldown() public {
        attacker.lock(1, 2);
        (address h,,) = _lockState();
        assertEq(h, address(attacker), "the contract is the holder");
        _streamPot(2 * P0_USDC);

        uint256[4] memory before = _nftBalances(address(attacker));
        uint256 allowedAt = block.timestamp + gate.relockCooldownHours() * 1 hours;
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        attacker.claimAndRelock(2, 1, _bonusTokens(), _zeros());

        // The whole transaction reverted: the lock is intact and no NFT moved.
        (h,,) = _lockState();
        assertEq(h, address(attacker), "claim rolled back with the refused relock");
        assertEq(gate.lockEndedAt(), 0);
        uint256[4] memory afterB = _nftBalances(address(attacker));
        for (uint256 id = 0; id <= 3; ++id) {
            assertEq(afterB[id], before[id], "refused relock leaves the sender's NFTs untouched");
        }

        // Control: the claim alone succeeds, and the relock succeeds once the cooldown has run.
        (, uint256 total,, uint256 paidCost,,,,) = batch.previewBatchFor(address(attacker));
        vm.prank(address(attacker));
        batch.batchMint(total, 0, address(attacker), paidCost, _bonusTokens(), _zeros());
        assertEq(gate.lockEndedAt(), block.timestamp);
        vm.warp(gate.relockAllowedAt());
        attacker.lock(2, 1);
        (h,,) = _lockState();
        assertEq(h, address(attacker), "relock after the cooldown");
    }

    /// The exact `pns29l1` shape. Predecessor mode (no streamer: batches size from the raw pot), so
    /// a raw top-up funds the attacker's own public batch in the same transaction, which under the
    /// gap rule cleared `publicBatchRequired` and let the relock through.
    function test_Pns29l1_claimTopUpPublicBatchRelock_sameTx_revertsRelockCooldown() public {
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        attacker.lock(1, 2);
        usdc.mint(address(batch), 2 * P0_USDC); // raw pot: 2 steps for the claim
        assertEq(batch.batchPotSteps(), 2);

        uint256[4] memory before = _nftBalances(address(attacker));
        uint256 allowedAt = block.timestamp + gate.relockCooldownHours() * 1 hours;
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        attacker.claimTopUpBatchRelock(IERC20(address(usdc)), 2 * P0_USDC, 2, 1, _bonusTokens(), _zeros());

        (address h,,) = _lockState();
        assertEq(h, address(attacker), "everything rolled back");
        uint256[4] memory afterB = _nftBalances(address(attacker));
        for (uint256 id = 0; id <= 3; ++id) {
            assertEq(afterB[id], before[id], "refused relock leaves the sender's NFTs untouched");
        }
    }

    /// Same-block, separate transactions: the cooldown is time-based, so a relock in the claim's
    /// block (e.g. a second tx in the same bundle, from any wallet) also fails.
    function test_SameBlock_secondWallet_revertsRelockCooldown() public {
        _lock(holder, 1, 2);
        _streamPot(2 * P0_USDC);
        _batchAs(holder);
        uint256 allowedAt = block.timestamp + 1 hours;
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(other, address(gate), 1, 1, "");
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        attacker.lock(1, 1);
    }
}
