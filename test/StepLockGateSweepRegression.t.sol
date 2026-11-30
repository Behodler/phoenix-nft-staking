// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// =============================================================================
//  Story 041 — permanent regression for audit run 30 M-01 (`pns30m1`, F-01 `pns30f1`).
//
//  M-01: `StepLockGate.lock` admitted a lock against the METERED pot only, so unmetered USDC on the
//  minter (a third-party gift, a metered-first rescue remainder, a `setDiscountToken` reset,
//  streamer-switch residue) could sit frozen under a one-NFT lock until the stream metered
//  `reserved + 1` steps, which never happens with an empty stream buffer.
//
//  The fix (owner triage 2026-11-27):
//  - mitigation 1: the minter sweeps any unmetered pot of one step or more into the
//    `NudgeStreamerV2` stream (`sweepUnmetered`) at the start of every `batchMint` and every
//    `StepLockGate.lock`, so it is metered back out to the public over the window;
//  - mitigation 2 (backstop): `lock()` refuses a reservation below `minter.batchPotSteps()`.
//
//  Story 042 (audit run 32 M-01 `pns31f2`) amends the guards pinned here: the sweep floor is an
//  absolute RAW 1 USDC (`SWEEP_FLOOR_USDC`, was one step), batches size from the METERED pot when a
//  streamer is set (so an unregistered stream fails closed), `batchPotSteps()` (was `rawPotSteps()`)
//  is that sizing figure, and a discount-token rescue spends unmetered USDC first. New regression
//  tests for 042 live in `StepLockGateSweepFloorRegression.t.sol`.
//
//  Section 1 ports the audit PoC (`reports/30/pocs/M-01.diff`) with the exploit assertions
//  flipped; section 2 re-runs it with the sweep bypassed to reproduce the finding's
//  mitigation-2-only validator results; the rest pins the guards.
// =============================================================================

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";
import {MockTokenDispatcherV2} from "./mocks/MockTokenDispatcherV2.sol";

contract StepLockGateSweepRegressionTest is StepLockGateIntegrationFixture {
    event UnmeteredSwept(address indexed streamer, uint256 amount);
    event NudgeCollected(
        address indexed batchMinter,
        address indexed token,
        address indexed donor,
        uint256 amount,
        uint256 rewardPerSecond
    );
    event BatchMinted(
        address indexed recipient, uint256 free, uint256 paid, uint256 paidCost, uint256 reservedUSDC, uint256 owed
    );

    address internal patron = makeAddr("patron"); // third party sending USDC straight to the minter
    address internal publicMinter = makeAddr("publicMinter");
    address internal searcher = makeAddr("searcher");

    uint256 internal constant CAP = 12; // the PoC's maxFreePerBatch

    function setUp() public override {
        super.setUp();
        vm.startPrank(owner);
        batch.setMaxFreePerBatch(CAP);
        batch.setOverflowNFTsPerBoostPoint(1);
        batch.setMaxBoost(10);
        vm.stopPrank();

        usdc.mint(patron, 1_000_000e6);
        usds.mint(publicMinter, CALLER_USDS);
        vm.prank(publicMinter);
        usds.approve(address(batch), type(uint256).max);
    }

    // ---- helpers ----

    function _rawUSDC() internal view returns (uint256) {
        return batch.availablePotUSDC() + streamer.pendingStream(address(batch), address(usdc));
    }

    function _streamBuffer() internal view returns (uint256 buffer) {
        (, buffer,,) = streamer.streams(address(batch), address(usdc));
    }

    function _lapsesOnBatch(address who, uint256 reserved) internal returns (uint256 free) {
        (,, bool live) = _lockState();
        assertFalse(live, "lapsed");
        uint256 steps = batch.potSteps();
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, reserved, steps, reserved - 1);
        (, free,) = _batchAs(who);
    }

    /// @dev Bypass the sweep everywhere (batch entry and `lock`): the minter's predicate reads the
    ///      stream as unregistered. The streamer itself is untouched (it reads its own storage).
    function _bypassSweep() internal {
        vm.mockCall(
            address(streamer),
            abi.encodeWithSignature("streams(address,address)", address(batch), address(usdc)),
            abi.encode(uint256(0), uint256(0), uint256(0), uint256(0))
        );
    }

    // =====================================================================
    // 1. Ported PoC (reports/30/pocs/M-01.diff), exploit assertions flipped
    // =====================================================================

    /// @dev PoC test 1 (headline): 2 metered steps plus a 300 USDC patron transfer, then a capped
    ///      public batch. Before: the batch spent the metered pot first, leaving ~20 unmetered steps
    ///      that a 1-NFT lock froze for a year. Now: the batch SWEEPS the patron transfer into the
    ///      stream at entry (it pays only the 2 metered steps), and the 1-step lock lapses on
    ///      schedule as the 30 swept steps meter out (3 steps a day).
    function test_M01_DonationPlusCappedBatch_sweptAndLockLapsesOnSchedule() public {
        _streamPot(2 * P0_USDC);
        vm.prank(patron);
        usdc.transfer(address(batch), 300e6);
        assertEq(_rawUSDC(), 320e6, "raw 32 steps");
        assertEq(batch.potSteps(), 2, "metered 2");
        assertEq(batch.batchPotSteps(), 2, "story 042: the sizing figure models the sweep (metered only)");

        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 300e6);
        (, uint256 free,) = _batchAs(publicMinter);
        assertEq(free, 2, "the batch pays the metered pot only");
        assertEq(batch.availablePotUSDC(), 0, "no unmetered pot left");
        assertEq(batch.streamedPotUSDC(), 0);
        assertEq(_streamBuffer(), 300e6, "the patron transfer is in the stream buffer");

        // The 1-NFT lock is admitted over an EMPTY pot (nothing is hidden from the gate)...
        _lock(holder, 1, 1);
        (,, bool live) = _lockState();
        assertTrue(live);
        assertTrue(_previewFor(other).lockedOut);

        // ...and lapses on schedule: 30 steps over 10 days = 3 a day; 2 metered steps in 16 hours.
        vm.warp(block.timestamp + 12 hours);
        assertEq(batch.potSteps(), 1, "1.5 steps: still live");
        vm.warp(block.timestamp + 6 hours);
        assertEq(batch.potSteps(), 2, "reserved + 1");
        uint256 freePublic = _lapsesOnBatch(other, 1);
        assertEq(freePublic, 2, "the public mints the metered pot");
    }

    /// @dev PoC test 2 (control): the same 200 USDC pot, fully metered, refuses a 1-step lock.
    ///      Unchanged by the fix: raw == metered, so the backstop and the metered check agree.
    function test_M01_Control_MeteredPotRefusesOneStepLock() public {
        _streamPot(32 * P0_USDC);
        (, uint256 free,) = _batchAs(publicMinter);
        assertEq(free, CAP);
        uint256 metered = batch.potSteps();
        assertEq(_rawUSDC(), 200e6, "same 200 USDC raw pot as the headline");
        assertEq(batch.batchPotSteps(), metered, "fully metered");
        assertGt(metered, 1);

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, metered, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");

        (, free,) = _batchAs(other);
        assertEq(free, CAP, "public batch proceeds");
    }

    /// @dev PoC test 3 (rescue footgun). Was (story 041): a metered-first rescue of a mistaken
    ///      transfer cut the metered pot to 1 step and left 190 USDC unmetered, which the next lock
    ///      swept. Story 042: the rescue spends the UNMETERED 190 USDC first, so the metered pot
    ///      keeps its 20 steps (INV32-OBS-01 gone), nothing is left to sweep, and a 1-step lock is
    ///      refused as born lapsed.
    function test_M01_RescueFootgun_unmeteredFirst_meteredKept_lockRefused() public {
        _streamPot(20 * P0_USDC);
        assertEq(batch.potSteps(), 20);
        _donate(address(usdc), 1e6);
        vm.warp(block.timestamp + 2 * USDC_DURATION);

        vm.prank(patron);
        usdc.transfer(address(batch), 190e6);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), patron, 190e6); // refunded to the sender, not the owner
        assertEq(_rawUSDC(), 201e6);
        assertEq(batch.streamedPotUSDC(), 200e6, "unmetered-first debit: metered pot untouched");
        assertEq(batch.batchPotSteps(), 20);
        assertEq(batch.potSteps(), 20);

        uint256 buffer0 = _streamBuffer();
        batch.sweepUnmetered();
        assertEq(_streamBuffer(), buffer0, "nothing unmetered was left to sweep");
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 20, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
    }

    // =====================================================================
    // 2. The finding's validator mutation, reproduced: sweep bypassed, backstop alone.
    //    Story 042: with a streamer set, batches size from the METERED pot, so a bypassed sweep
    //    (equivalently, an unregistered stream) fails closed: the unswept USDC is not batchable by
    //    anyone, `batchPotSteps() == potSteps()`, and a lock over it hides nothing a batch could pay.
    // =====================================================================

    function test_M01_BackstopAlone_headline_failsClosed_lockAdmitted() public {
        _bypassSweep();
        _streamPot(2 * P0_USDC);
        vm.prank(patron);
        usdc.transfer(address(batch), 300e6);
        (, uint256 free,) = _batchAs(publicMinter);
        assertEq(free, 2, "no sweep: the batch pays only the metered pot (fail-closed)");
        assertEq(batch.potSteps(), 0);
        assertEq(_rawUSDC(), 300e6, "the unswept transfer is parked, not batchable");
        assertEq(batch.batchPotSteps(), 0, "the sizing figure agrees with potSteps");

        _lock(holder, 1, 1);
        (,, bool live) = _lockState();
        assertTrue(live, "admitted: nothing batchable is hidden from the gate");

        // Once the sweep works again (stream readable), the transfer is streamed to the public.
        vm.clearMockedCalls();
        batch.sweepUnmetered();
        assertEq(_streamBuffer(), 300e6);
    }

    function test_M01_BackstopAlone_rescueRefusedAtLock_20() public {
        _bypassSweep();
        _streamPot(20 * P0_USDC);
        _donate(address(usdc), 1e6);
        vm.warp(block.timestamp + 2 * USDC_DURATION);
        vm.prank(patron);
        usdc.transfer(address(batch), 190e6);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), patron, 190e6);
        assertEq(batch.potSteps(), 20, "story 042: unmetered-first rescue keeps the metered pot");

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 20, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
    }

    function test_M01_BackstopAlone_controlStillPasses() public {
        _bypassSweep();
        test_M01_Control_MeteredPotRefusesOneStepLock();
    }

    // =====================================================================
    // 3. H-01 cost bound: forcing a lapse within `t` costs ~ (reserved+1) * step * duration / t
    // =====================================================================

    /// @dev 1-step lock, 10-day window, P0 = 10 USDC: a lapse within 1 hour needs the stream to
    ///      meter 2 steps (20 USDC) in an hour, i.e. a buffer of 20 * 240 = 4,800 USDC. 90% of that
    ///      does not lapse the lock within the hour; 105% does, and the donation sits in the stream
    ///      buffer for the public (the searcher's batch gets only what has metered).
    function test_H01_costBound_forcedLapseWithinOneHour() public {
        uint256 bound_ = 2 * P0_USDC * (USDC_DURATION / 1 hours); // 4,800 USDC
        assertEq(bound_, 4_800e6);
        _lock(holder, 1, 1);
        usdc.mint(searcher, 10_000e6);
        usds.mint(searcher, CALLER_USDS);
        vm.prank(searcher);
        usds.approve(address(batch), type(uint256).max);

        uint256 snap = vm.snapshotState();
        // 90% of the bound: one hour later only ~1.8 steps have metered: still live.
        vm.prank(searcher);
        usdc.transfer(address(batch), (bound_ * 90) / 100);
        vm.prank(searcher);
        batch.sweepUnmetered();
        vm.warp(block.timestamp + 1 hours);
        assertEq(batch.potSteps(), 1);
        (,, bool live) = _lockState();
        assertTrue(live, "below the bound: no lapse within the hour");
        vm.revertToState(snap);

        // 105% of the bound: lapsed within the hour.
        uint256 donation = (bound_ * 105) / 100;
        vm.prank(searcher);
        usdc.transfer(address(batch), donation);
        // Same-tx recapture is impossible: the searcher's own batch (sweep inside) is refused.
        vm.prank(searcher);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, 1));
        batch.batchMint(1, 0, searcher, type(uint256).max, _bonusTokens(), _zeros());
        vm.prank(searcher);
        batch.sweepUnmetered();
        assertEq(_streamBuffer(), donation, "the donation lands in the stream buffer");

        vm.warp(block.timestamp + 1 hours);
        assertEq(batch.potSteps(), 2, "reserved + 1 within the hour");
        uint256 searcherUsdcBefore = usdc.balanceOf(searcher);
        uint256 free = _lapsesOnBatch(searcher, 1);
        assertEq(free, 2, "the searcher mints only what metered in the hour");
        assertEq(usdc.balanceOf(searcher), searcherUsdcBefore, "no USDC recaptured");
        assertGt(_streamBuffer(), donation - 3 * P0_USDC, "the rest stays in the buffer for the public");
    }

    // =====================================================================
    // 4. Guard (a): skip, never revert
    // =====================================================================

    function test_GuardA_noStreamer_batchAndLockSucceed_nothingSwept() public {
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        _fundPot(3 * P0_USDC);
        uint256 streamerBal = usdc.balanceOf(address(streamer));
        batch.sweepUnmetered(); // no-op
        assertEq(batch.availablePotUSDC(), 3 * P0_USDC);
        (, uint256 free,) = _batchAs(other); // public batch pays the direct pot
        assertEq(free, 3);
        assertEq(usdc.balanceOf(address(streamer)), streamerBal, "nothing transferred");
        _lock(holder, 1, 1); // empty pot: the sweep is skipped, admission by the checks
        (,, bool live) = _lockState();
        assertTrue(live);
    }

    /// @dev Story 042 flip (was `..._batchAndLockSucceed_nothingSwept`): a streamer set with no
    ///      discount-token stream registered FAILS CLOSED. Nothing is swept (guard (a): no revert),
    ///      and the direct pot is not batchable (batches size from the metered pot, which is 0),
    ///      so a batch reverts `NoDiscountAvailable`. A lock is admitted (nothing batchable).
    function test_GuardA_unregisteredStream_batchFailsClosed_lockSucceeds_nothingSwept() public {
        NudgeStreamerV2 fresh = new NudgeStreamerV2(owner);
        vm.prank(owner);
        batch.setNudgeStreamer(address(fresh)); // no USDC stream registered there
        _fundPot(3 * P0_USDC);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 3 * P0_USDC, "unregistered: not swept");
        assertEq(_previewFor(other).free, 0, "the quote is fail-closed too");
        vm.prank(other);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
        assertEq(usdc.balanceOf(address(fresh)), 0);
        _lock(holder, 1, 1);
        (,, bool live) = _lockState();
        assertTrue(live);
    }

    function test_GuardA_zeroExcess_noTransfer() public {
        _streamPot(5 * P0_USDC); // all metered (pending)
        uint256 streamerBal = usdc.balanceOf(address(streamer));
        uint256 buffer = _streamBuffer();
        batch.sweepUnmetered();
        assertEq(usdc.balanceOf(address(streamer)), streamerBal, "no excess: nothing moved");
        assertEq(_streamBuffer(), buffer);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 5);
    }

    // =====================================================================
    // 5. Guard (b, minter side): story 042's absolute RAW 1 USDC floor (was: one step)
    // =====================================================================

    function test_GuardB_subFloorExcess_leftInPlace_exactFloor_swept() public {
        assertEq(batch.SWEEP_FLOOR_USDC(), 1e6);
        _fundPot(1e6 - 1);
        vm.recordLogs();
        batch.sweepUnmetered();
        assertEq(vm.getRecordedLogs().length, 0, "no UnmeteredSwept below the floor");
        assertEq(batch.availablePotUSDC(), 1e6 - 1, "below 1 USDC: left in place");
        assertEq(_streamBuffer(), 0);

        _fundPot(1); // exactly 1 USDC
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 1e6);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 0, "at the floor: swept");
        assertEq(_streamBuffer(), 1e6);
    }

    /// @dev Replaces story 041's `test_GuardB_floorMeasuredNetOfTin`: the floor is RAW and ignores
    ///      the PSM `tin`. With a 1% fee, exactly 1 USDC (which nets 0.99 USD) is still swept.
    function test_GuardB_floorIsRaw_ignoresTin() public {
        psm.setTin(0.01e18);
        _fundPot(1e6);
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 1e6);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 0, "1 USDC raw is swept whatever the tin");
        psm.setTin(0.5e18);
        _fundPot(1e6 - 1);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 1e6 - 1, "and below 1 USDC raw is left whatever the tin");
    }

    // =====================================================================
    // 6. Guard (c): the sweep runs at entry, before the pull
    // =====================================================================

    /// @dev Payment token == discount token (the owner allowed that collision on 2026-07-25).
    ///      The buyer's USDC payment must never be streamed: only the pre-existing excess is.
    function test_GuardC_paymentTokenIsDiscountToken_paymentNotStreamed() public {
        MockTokenDispatcherV2 usdcDisp = new MockTokenDispatcherV2(address(usdc));
        burnable.setDispatcher(IDX, address(usdcDisp));
        burnable.setPrimeToken(IDX, address(usdc));

        _streamPot(5 * P0_USDC); // 5 metered steps (pending)
        _fundPot(3 * P0_USDC); // 3 unmetered steps: the only thing the sweep may move
        Preview memory p = _previewFor(other);
        assertEq(p.free, 5, "the quote models the sweep");
        uint256 maxPayment = p.paidCost + 7e6; // over-quote: unspent budget sits on the minter mid-tx
        usdc.mint(other, maxPayment);
        vm.prank(other);
        usdc.approve(address(batch), type(uint256).max);
        uint256 otherBefore = usdc.balanceOf(other);

        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 3 * P0_USDC);
        vm.prank(other);
        batch.batchMint(p.total, 0, recipient, maxPayment, _bonusTokens(), _zeros());
        assertEq(_streamBuffer(), 3 * P0_USDC, "only the pre-existing excess was streamed");
        assertEq(otherBefore - usdc.balanceOf(other), p.paidCost, "the buyer paid exactly paidCost");
        assertEq(batch.availablePotUSDC(), 0, "the 5-step pot was reserved");
    }

    // =====================================================================
    // 7. Guard (e): `setDiscountToken` with the current token is a no-op
    // =====================================================================

    function test_GuardE_setDiscountTokenSameToken_noop() public {
        _streamPot(5 * P0_USDC);
        vm.prank(owner);
        batch.setMaxFreePerBatch(2);
        _batchAs(other); // credits 5, reserves 2: metered 3, reserve pending
        uint256 metered = batch.streamedPotUSDC();
        assertEq(metered, 3 * P0_USDC);
        assertGt(batch.pendingBuyUSDC(), 0);

        vm.recordLogs();
        vm.prank(owner);
        batch.setDiscountToken(address(usdc)); // same token: no revert even with a reserve pending
        assertEq(vm.getRecordedLogs().length, 0, "no event");
        assertEq(batch.streamedPotUSDC(), metered, "metered pot untouched");
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), metered, "nothing re-streamed");

        // A different token still goes through the normal checks.
        uint256 reserve = batch.pendingBuyUSDC();
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(BatchNFTMinterNudgeDiscountLockable.BatchMint__ReservePending.selector, reserve)
        );
        batch.setDiscountToken(address(0));
        vm.prank(buyer);
        batch.buyAndBurn(reserve, 1, block.timestamp);
        vm.prank(owner);
        batch.setDiscountToken(address(0));
        assertEq(address(batch.discountToken()), address(0));
        assertEq(batch.streamedPotUSDC(), 0, "a real change still resets the metered pot");
    }

    // =====================================================================
    // 8. Reentrancy chain and permissionless sweep
    // =====================================================================

    /// @dev gate guard -> minter guard -> streamer guard, all engaged on one `lock()` call.
    function test_Reentrancy_fullLockPath_gateMinterStreamer() public {
        _fundPot(5 * P0_USDC);
        vm.expectEmit(true, true, true, false, address(streamer)); // rewardPerSecond not pinned
        emit NudgeCollected(address(batch), address(usdc), address(batch), 5 * P0_USDC, 0);
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 5 * P0_USDC);
        _lock(holder, 1, 1);
        (address h,,) = _lockState();
        assertEq(h, holder, "the full guarded path succeeded");
        assertEq(_streamBuffer(), 5 * P0_USDC);
    }

    function test_Sweep_isPermissionless() public {
        _fundPot(4 * P0_USDC);
        vm.prank(makeAddr("anyone"));
        batch.sweepUnmetered();
        assertEq(_streamBuffer(), 4 * P0_USDC);
    }

    // =====================================================================
    // 9. Previews model the sweep: preview == outcome after a direct transfer
    // =====================================================================

    function test_Preview_equalsOutcome_afterDirectTransfer() public {
        _streamPot(40 * P0_USDC); // 40 metered steps: overflow 28 past the cap of 12, boost 10
        _fundPot(30 * P0_USDC + 3e6); // + 30.3 unmetered steps that the batch will sweep

        (uint256 free, uint256 total, uint256 paid, uint256 paidCost, uint256 owed, uint256 potUSD,) =
            batch.previewBatch();
        (uint256 overflowFree, uint8 boost,, uint256 reserved) = batch.previewBoost();
        Preview memory pf = _previewFor(other);
        assertEq(potUSD / P0, 40, "the preview sees the metered pot");
        assertEq(overflowFree, 28);
        assertEq(boost, 10);
        assertEq(pf.free, free);
        assertEq(pf.total, total);
        assertEq(pf.paidCost, paidCost);

        vm.expectEmit(address(batch));
        emit BatchMinted(recipient, free, paid, paidCost, reserved, owed);
        vm.prank(other);
        (uint256 totalPaid, uint256 f, uint256 pd) =
            batch.batchMint(total, boost, recipient, paidCost, _bonusTokens(), _zeros());
        assertEq(f, free);
        assertEq(pd, paid);
        assertEq(totalPaid, paidCost);
        assertEq(batch.pendingBuyUSDC(), reserved, "tx reserve == preview reserve");

        // The `_batchAs` helper (previewBatchFor + previewBoost) also matches after another transfer.
        _fundPot(10 * P0_USDC);
        vm.warp(block.timestamp + 1 days);
        _batchAs(publicMinter);
    }

    // =====================================================================
    // 10. Backstop fires whenever the sweep is skipped
    // =====================================================================

    function test_Backstop_noStreamer() public {
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        _fundPot(5 * P0_USDC);
        assertEq(batch.potSteps(), 0);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 5, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
    }

    /// @dev Story 042 flip: with an unregistered stream batches size from the (zero) metered pot,
    ///      so `batchPotSteps() == potSteps() == 0` and the lock is admitted; the parked USDC is not
    ///      batchable by anyone (fail-closed) until the owner registers the stream.
    function test_Backstop_unregisteredStream_lockSucceeds() public {
        NudgeStreamerV2 fresh = new NudgeStreamerV2(owner);
        vm.prank(owner);
        batch.setNudgeStreamer(address(fresh));
        _fundPot(5 * P0_USDC);
        assertEq(batch.batchPotSteps(), 0);
        _lock(holder, 1, 1);
        (,, bool live) = _lockState();
        assertTrue(live);
    }

    /// @dev Story 042: the rounding-lift backstop, kept in NO-STREAMER mode (with a streamer set
    ///      `batchPotSteps == potSteps`, so `WouldBeLapsed` cannot fire on it there). 1.5 steps are
    ///      streamed, settled and credited as metered when the streamer is unset; 0.6 of a step then
    ///      arrives directly (nothing sweeps with no streamer). Raw 2.1 steps floors to 2 while
    ///      metered floors to 1: raw sizing would pay 2 steps, so a 1-step lock must be refused.
    function test_Backstop_subFloorExcess_roundingLiftsRaw() public {
        _streamPot(15e6);
        _donate(address(usdc), 1); // settle the released 1.5 steps onto the minter
        vm.prank(owner);
        batch.setNudgeStreamer(address(0)); // credits the settled 1.5 steps as metered
        assertEq(batch.streamedPotUSDC(), 15e6);
        _fundPot(6e6);
        assertEq(batch.potSteps(), 1, "metered 1.5 steps floors to 1");
        assertEq(batch.batchPotSteps(), 2, "raw sizing: 2.1 steps floors to 2");
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 2, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
        assertEq(batch.availablePotUSDC(), 21e6, "no streamer: not swept");
    }
}
