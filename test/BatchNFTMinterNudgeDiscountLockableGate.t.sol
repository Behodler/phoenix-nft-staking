// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ITokenMinterV2} from "yield-claim-nft/interfaces/ITokenMinterV2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {NudgeStreamer} from "../src/NudgeStreamer.sol";
import {ISkyPSM} from "../src/interfaces/ISkyPSM.sol";
import {NudgeDiscountLockableFixture} from "./BatchNFTMinterNudgeDiscountLockable.t.sol";
import {MockStepLockGate} from "./mocks/MockStepLockGate.sol";

/// @title BatchNFTMinterNudgeDiscountLockable — lock-gate integration (story 036)
///
/// Drives the minter side of the step lock (phase-2-staging `docs/NudgeLock/step-lock-plan.md`
/// §3.2 / §3.3) against `MockStepLockGate`. The real gate (nft-staking:037) is tested on its own.
///
/// Pinned here:
/// - `authorize(msg.sender, potSteps)` runs after the flush and the pot read and before any value
///   moves; a refusal reverts the batch with nothing moved.
/// - The lock cap limits `free` but NEVER feeds `overflowFree` or the boost.
/// - Any capped or holder batch reserves only `ceil(potUSDC * free * P0 / potUSD)` (decision D3).
/// - `potSteps()` (read before the tx) equals the in-batch `potSteps`, and is uncapped.
/// - Story 038: `potSteps` is METERED (`min(streamedPotUSDC, pot)`); the metered-pot accounting
///   (credit, saturating debits, setter resets, V2 probe) is pinned in section 8.
/// - A batch that reverts after the gate call rolls the gate's state back (lock-intact guarantee).
/// - `previewBatchFor(caller)` matches `batchMint` and reports `lockedOut`.
contract BatchNFTMinterNudgeDiscountLockableGateTest is NudgeDiscountLockableFixture {
    event LockGateSet(address indexed previous, address indexed current);
    event TempDiscountApplied(uint256 overflowFree, uint8 boost, uint8 effectivePercent);

    uint256 internal constant P0_USDC = P0 / CONV; // 10 USDC per step

    MockStepLockGate internal gate;
    address internal other = makeAddr("other");

    function setUp() public override {
        super.setUp();
        gate = new MockStepLockGate();
        usds.mint(other, CALLER_USDS);
        vm.prank(other);
        usds.approve(address(batch), type(uint256).max);
    }

    // ---- helpers ----

    function _setGate() internal {
        vm.prank(owner);
        batch.setLockGate(address(gate));
    }

    function _cfg(uint256 cap, uint256 perPoint, uint8 maxBoost_) internal {
        vm.startPrank(owner);
        batch.setMaxFreePerBatch(cap);
        batch.setOverflowNFTsPerBoostPoint(perPoint);
        batch.setMaxBoost(maxBoost_);
        vm.stopPrank();
    }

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

    /// @dev Batch as `who` at their `previewBatchFor` total, quoting `boost`, `maxPayment = paidCost`.
    function _batchAs(address who, uint8 boost) internal returns (uint256 totalPaid, uint256 free, uint256 paid) {
        Preview memory p = _previewFor(who);
        vm.prank(who);
        return batch.batchMint(p.total, boost, recipient, p.paidCost, _bonusTokens(), _zeros());
    }

    function _countTempDiscount(Vm.Log[] memory logs) internal view returns (uint256 n) {
        bytes32 topic = TempDiscountApplied.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(batch) && logs[i].topics[0] == topic) n++;
        }
    }

    // =====================================================================
    // 1. setLockGate
    // =====================================================================

    function test_SetLockGate_ownerOnly_emits_acceptsZero() public {
        assertEq(address(batch.lockGate()), address(0), "unset by default");

        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, other));
        batch.setLockGate(address(gate));

        vm.expectEmit(address(batch));
        emit LockGateSet(address(0), address(gate));
        vm.prank(owner);
        batch.setLockGate(address(gate));
        assertEq(address(batch.lockGate()), address(gate));

        vm.expectEmit(address(batch));
        emit LockGateSet(address(gate), address(0));
        vm.prank(owner);
        batch.setLockGate(address(0));
        assertEq(address(batch.lockGate()), address(0), "address(0) switches locking off");
    }

    function test_SetLockGate_callableWhilePaused() public {
        vm.prank(pauser);
        batch.pause();
        vm.prank(owner);
        batch.setLockGate(address(gate));
        assertEq(address(batch.lockGate()), address(gate));
    }

    // =====================================================================
    // 2. The lock cap limits `free` and never feeds the overflow boost
    // =====================================================================

    /// @dev potFree 10 < maxFreePerBatch 50, holder cap 3. A boost is configured (perPoint 1,
    ///      maxBoost 20) so that any leak of the lock cap into `overflowFree` would show as a
    ///      live boost of 7.
    function test_HolderCapBelowPotFree_capsFree_noOverflow_reservesFreeTimesP0() public {
        _cfg(50, 1, 20);
        uint256 pot = 10 * P0_USDC;
        _fundPot(pot);
        _setGate();
        gate.setHolder(caller, 3);

        Preview memory p = _previewFor(caller);
        assertEq(p.free, 3, "preview: free == holder cap");
        assertFalse(p.lockedOut);

        // A leaked overflow (10 - 3 = 7) would make boost 1 available. It must not be.
        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(BatchNFTMinterNudgeDiscountLockable.BatchMint__BoostNotAvailable.selector, 1, 0)
        );
        batch.batchMint(p.total, 1, recipient, type(uint256).max, _bonusTokens(), _zeros());

        vm.recordLogs();
        (, uint256 free, uint256 paid) = _batchAs(caller, 0);
        assertEq(_countTempDiscount(vm.getRecordedLogs()), 0, "no boost: overflowFree == 0, liveBoost == 0");
        assertEq(free, 3, "free == cap");
        assertEq(paid, 3, "d=50");
        assertEq(batch.pendingBuyUSDC(), 3 * P0_USDC, "reserve == ceil(potUSDC * cap * P0 / potUSD)");
        assertEq(batch.availablePotUSDC(), pot - 3 * P0_USDC, "leftover stays as unreserved pot");
        assertEq(batch.pendingStakerPhUSD(), (3 * P0 * 50) / 100);

        // A following public batch (cap max) mints the leftover.
        // P0 ramped over the holder's 3 paid mints, so the 7 leftover P0-steps are now 6.99.
        uint256 leftoverSteps = (7 * P0_USDC * CONV) / _priceAfter(P0, 3);
        assertEq(leftoverSteps, 6);
        Preview memory q = _previewFor(other);
        assertEq(q.free, leftoverSteps, "public batch takes the leftover steps");
        (, uint256 free2,) = _batchAs(other, 0);
        assertEq(free2, leftoverSteps);
        assertEq(batch.pendingBuyUSDC(), pot, "the whole pot is now reserved");
        assertEq(batch.availablePotUSDC(), 0);
    }

    /// @dev potFree 15 > maxFreePerBatch 5, holder cap 3. Overflow and boost derive from
    ///      `maxFreePerBatch` only: overflow 10, boost 10 (perPoint 1), never 12.
    function test_HolderCapBelowPotFree_aboveMaxFree_overflowFromMaxFreeOnly() public {
        _cfg(5, 1, 20);
        uint256 pot = 15 * P0_USDC;
        _fundPot(pot);
        _setGate();
        gate.setHolder(caller, 3);

        (uint256 overflowFree, uint8 boost,,) = batch.previewBoost();
        assertEq(overflowFree, 10, "overflow == potFree - maxFreePerBatch");
        assertEq(boost, 10);

        // A boost of 11 or 12 (what a lock-cap-derived overflow would allow) is not available.
        Preview memory p = _previewFor(caller);
        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(BatchNFTMinterNudgeDiscountLockable.BatchMint__BoostNotAvailable.selector, 11, 10)
        );
        batch.batchMint(p.total, 11, recipient, type(uint256).max, _bonusTokens(), _zeros());

        // effective 60: total = ceil(3 * 100 / 60) = 5, paid 2.
        assertEq(p.free, 3);
        assertEq(p.total, 5);
        vm.expectEmit(address(batch));
        emit TempDiscountApplied(10, 10, 60);
        vm.prank(caller);
        (, uint256 free, uint256 paid) = batch.batchMint(p.total, 10, recipient, p.paidCost, _bonusTokens(), _zeros());
        assertEq(free, 3);
        assertEq(paid, 2);
        assertEq(batch.pendingBuyUSDC(), 3 * P0_USDC, "only free * P0 reserved");
        assertEq(batch.availablePotUSDC(), 12 * P0_USDC);
    }

    /// @dev Holder cap at or above potFree with a fractional remainder: free == potFree, but only
    ///      `free * P0`-worth is reserved, so the half step stays as pot (decision D3).
    function test_HolderCapAbovePotFree_fractionalRemainderStaysPot() public {
        uint256 pot = 105 * P0_USDC / 10; // 10.5 steps
        _fundPot(pot);
        _setGate();
        gate.setHolder(caller, 50);

        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, 10, "free == potFree");
        assertEq(batch.pendingBuyUSDC(), 10 * P0_USDC, "ceil(potUSDC * free * P0 / potUSD), not the whole pot");
        assertEq(batch.availablePotUSDC(), P0_USDC / 2, "the fractional half step stays pot");
    }

    /// @dev With the remainder priced through a non-zero tin the mulDiv reserve rounds UP and
    ///      never exceeds the pot.
    function test_HolderBatch_reserveRoundsUp_withTin() public {
        psm.setTin(0.0137e18);
        uint256 pot = 105 * P0_USDC / 10 + 7;
        _fundPot(pot);
        _setGate();
        gate.setHolder(caller, 50);

        uint256 potUSD = pot * CONV - (pot * CONV * 0.0137e18) / 1e18;
        uint256 potFree = potUSD / P0;
        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, potFree);
        uint256 expected = (pot * free * P0 + potUSD - 1) / potUSD;
        assertEq(batch.pendingBuyUSDC(), expected, "ceil(potUSDC * free * P0 / potUSD)");
        assertLe(batch.pendingBuyUSDC(), pot);
    }

    /// @dev Gate unset: the predecessor's whole-pot reservation, and nothing is consulted.
    function test_GateUnset_reservesWholePot() public {
        uint256 pot = 105 * P0_USDC / 10;
        _fundPot(pot);
        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, 10);
        assertEq(batch.pendingBuyUSDC(), pot, "whole pot, partial-step remainder included");
        assertEq(gate.authorizeCount(), 0, "an unset gate is never called");
    }

    /// @dev Gate set but returning `type(uint256).max`: identical to the predecessor.
    function test_GateReturnsMax_reservesWholePot() public {
        uint256 pot = 105 * P0_USDC / 10;
        _fundPot(pot);
        _setGate();
        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, 10);
        assertEq(batch.pendingBuyUSDC(), pot, "uncapped public batch reserves the whole pot");
        assertEq(gate.authorizeCount(), 1);
    }

    /// @dev A zero lock cap behaves like `free == 0`: `NoDiscountAvailable`.
    function test_HolderCapZero_noDiscountAvailable() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 0);
        Preview memory p = _previewFor(caller);
        assertEq(p.free, 0);
        assertEq(p.total, 0);
        vm.prank(caller);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
    }

    // =====================================================================
    // 3. Refusal reverts cleanly
    // =====================================================================

    function test_GateRefusal_propagatesExactly_andMovesNothing() public {
        _fundPot(10 * P0_USDC);
        phUSD.mint(address(batch), 5e18);
        _setGate();
        gate.setHolder(other, 2);
        gate.setRefuseOthers(true);

        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        uint256 usdcBefore = usdc.balanceOf(address(batch));
        uint256 phusdBefore = phUSD.balanceOf(address(batch));
        uint256 callerBefore = usds.balanceOf(caller);

        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(MockStepLockGate.Locked.selector, other, 2));
        batch.batchMint(total, 0, recipient, paidCost, _bonusTokens(), _zeros());

        assertEq(batch.pendingBuyUSDC(), 0, "no reserve");
        assertEq(batch.pendingStakerPhUSD(), 0, "no owed");
        assertEq(usdc.balanceOf(address(batch)), usdcBefore);
        assertEq(phUSD.balanceOf(address(batch)), phusdBefore, "bonus not paid");
        assertEq(usds.balanceOf(caller), callerBefore, "nothing pulled");
        assertEq(nft.balanceOf(recipient, IDX), 0, "nothing minted");
        assertEq(minter.mintForCallCount(), 0);
        assertEq(gate.authorizeCount(), 0, "gate state rolled back");
    }

    /// @dev The gate is consulted BEFORE the caller guards: a refused caller sees `Locked`, not
    ///      the guard that would otherwise have fired.
    function test_GateConsultedBeforeCallerGuards() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setRefuseAll(true);

        vm.startPrank(caller);
        vm.expectRevert(abi.encodeWithSelector(MockStepLockGate.Locked.selector, address(0), 0));
        batch.batchMint(999, 0, recipient, type(uint256).max, _bonusTokens(), _zeros()); // stale total
        vm.expectRevert(abi.encodeWithSelector(MockStepLockGate.Locked.selector, address(0), 0));
        batch.batchMint(20, 0, recipient, 0, _bonusTokens(), _zeros()); // maxPayment too low
        vm.stopPrank();

        // Below one step: still `Locked`, so the gate also runs before `NoDiscountAvailable`.
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), owner, 10 * P0_USDC - 1);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(MockStepLockGate.Locked.selector, address(0), 0));
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
    }

    // =====================================================================
    // 4. What the gate receives
    // =====================================================================

    function test_Authorize_receivesMsgSender_andPostFlushPotSteps() public {
        NudgeStreamerV2 streamer = _streamSetup(100 * P0_USDC);
        _cfg(5, 3, 0);
        _setGate();
        vm.warp(block.timestamp + 5 days);
        assertGt(streamer.pendingStream(address(batch), address(usdc)), 0, "un-flushed accrual pending");
        assertEq(usdc.balanceOf(address(batch)), 0, "nothing has landed yet");

        uint256 viewSteps = batch.potSteps();
        assertGe(viewSteps, 49, "~50 steps accrued");
        assertGt(viewSteps, batch.maxFreePerBatch(), "uncapped by maxFreePerBatch");

        _batchAs(caller, 0);
        assertEq(gate.authorizeCount(), 1);
        assertEq(gate.lastCaller(), caller, "msg.sender of batchMint, not the recipient");
        assertEq(gate.lastPotSteps(), viewSteps, "potSteps() before the tx == in-batch potSteps");
    }

    function test_PotSteps_uncapped_andWithTin() public {
        _cfg(5, 3, 0);
        // Story 038: `potSteps` is METERED. Fund through the streamer and let it stream out.
        _streamPot(15 * P0_USDC);
        assertEq(batch.potSteps(), 15, "uncapped: 15 > maxFreePerBatch 5");

        psm.setTin(0.01e18); // 15 steps less 1% = 14.85
        assertEq(batch.potSteps(), 14, "PSM tin applied as in the batch maths");

        _setGate();
        _batchAs(caller, 0);
        assertEq(gate.lastPotSteps(), 14);
        // After a capped batch the remaining pot is still counted in full.
        assertEq(batch.potSteps(), batch.availablePotUSDC() * CONV * 99 / 100 / P0);
    }

    function test_PotSteps_zeroWhenUnconfigured() public {
        _streamPot(15 * P0_USDC);
        assertEq(batch.potSteps(), 15);

        // p0 == 0
        minter.setConfig(IDX, 0, GROWTH_BPS);
        assertEq(batch.potSteps(), 0, "p0 == 0");
        minter.setConfig(IDX, P0, GROWTH_BPS);

        // No dispatcher.
        minter.setDispatcher(IDX, address(0));
        assertEq(batch.potSteps(), 0, "zero dispatcher");
        minter.setDispatcher(IDX, address(disp));

        vm.startPrank(owner);
        batch.setDispatcherIndex(0);
        assertEq(batch.potSteps(), 0, "dispatcher index unset");
        batch.setDispatcherIndex(IDX);

        batch.setTokenMinter(ITokenMinterV2(address(0)));
        assertEq(batch.potSteps(), 0, "minter unset");
        batch.setTokenMinter(ITokenMinterV2(address(minter)));

        batch.setPSM(ISkyPSM(address(0)));
        assertEq(batch.potSteps(), 0, "no PSM");
        batch.setPSM(ISkyPSM(address(psm)));

        batch.setDiscountToken(address(0));
        assertEq(batch.potSteps(), 0, "no discount token");
        vm.stopPrank();

        BatchNFTMinterNudgeDiscountLockable fresh = new BatchNFTMinterNudgeDiscountLockable(owner);
        assertEq(fresh.potSteps(), 0, "fresh contract");
    }

    // =====================================================================
    // 5. A batch reverting after the gate call rolls the gate back
    // =====================================================================

    function test_RevertAfterGate_TotalMismatch_rollsBackGate() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3);
        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(BatchNFTMinterNudgeDiscountLockable.BatchMint__TotalMismatch.selector, 6, 20)
        );
        batch.batchMint(20, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
        assertEq(gate.authorizeCount(), 0, "lock intact: gate write rolled back");
        assertEq(gate.lastCaller(), address(0));
    }

    function test_RevertAfterGate_MaxPaymentExceeded_rollsBackGate() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3);
        Preview memory p = _previewFor(caller);
        vm.prank(caller);
        vm.expectRevert(
            abi.encodeWithSelector(
                BatchNFTMinterNudgeDiscountLockable.BatchMint__MaxPaymentExceeded.selector, p.paidCost, p.paidCost - 1
            )
        );
        batch.batchMint(p.total, 0, recipient, p.paidCost - 1, _bonusTokens(), _zeros());
        assertEq(gate.authorizeCount(), 0, "lock intact");
    }

    function test_RevertAfterGate_NoDiscountAvailable_rollsBackGate() public {
        _fundPot(P0_USDC - 1); // below one step
        _setGate();
        gate.setHolder(caller, 3);
        vm.prank(caller);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
        assertEq(gate.authorizeCount(), 0, "holder's free == 0 batch leaves the lock intact");
    }

    function test_RevertAfterGate_PaidLoopFailure_rollsBackGate() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3);
        Preview memory p = _previewFor(caller);
        minter.setPaused(true);
        vm.prank(caller);
        vm.expectRevert();
        batch.batchMint(p.total, 0, recipient, p.paidCost, _bonusTokens(), _zeros());
        assertEq(gate.authorizeCount(), 0, "lock intact after a failing mint");
    }

    // =====================================================================
    // 6. previewBatchFor
    // =====================================================================

    function test_PreviewBatchFor_cappedHolder_matchesBatchMint() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3);
        Preview memory p = _previewFor(caller);
        assertFalse(p.lockedOut);
        assertEq(p.free, 3);
        assertEq(p.total, 6);
        assertEq(p.paid, 3);
        assertEq(p.paidCost, _ramp(P0, 3));
        assertEq(p.owed, (3 * P0 * 50) / 100);
        assertEq(p.potUSD, 10 * P0, "potUSD is the whole live pot");

        vm.prank(caller);
        (uint256 totalPaid, uint256 free, uint256 paid) =
            batch.batchMint(p.total, 0, recipient, p.paidCost, _bonusTokens(), _zeros());
        assertEq(free, p.free);
        assertEq(paid, p.paid);
        assertEq(free + paid, p.total);
        assertEq(totalPaid, p.paidCost);
        assertEq(batch.pendingStakerPhUSD(), p.owed);
    }

    function test_PreviewBatchFor_uncappedPublic_matchesPreviewBatchAndBatchMint() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3); // `other` is not the holder and is not refused
        Preview memory p = _previewFor(other);
        (uint256 f, uint256 t, uint256 pd, uint256 pc, uint256 o, uint256 pu, uint256 ns) = batch.previewBatch();
        assertFalse(p.lockedOut);
        assertEq(p.free, f);
        assertEq(p.total, t);
        assertEq(p.paid, pd);
        assertEq(p.paidCost, pc);
        assertEq(p.owed, o);
        assertEq(p.potUSD, pu);
        assertEq(p.nextStepUSDC, ns);
        assertEq(p.free, 10);

        vm.prank(other);
        (uint256 totalPaid, uint256 free, uint256 paid) =
            batch.batchMint(p.total, 0, recipient, p.paidCost, _bonusTokens(), _zeros());
        assertEq(free, p.free);
        assertEq(paid, p.paid);
        assertEq(totalPaid, p.paidCost);
        assertEq(batch.pendingStakerPhUSD(), p.owed);
    }

    function test_PreviewBatchFor_refusedCaller_lockedOutAndZeroBatchFields() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setHolder(caller, 3);
        gate.setRefuseOthers(true);
        Preview memory p = _previewFor(other);
        assertTrue(p.lockedOut);
        assertEq(p.free, 0);
        assertEq(p.total, 0);
        assertEq(p.paid, 0);
        assertEq(p.paidCost, 0);
        assertEq(p.owed, 0);
        assertEq(p.potUSD, 10 * P0, "the pot is still reported");

        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(MockStepLockGate.Locked.selector, caller, 3));
        batch.batchMint(20, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());
    }

    function test_PreviewBatchFor_gateUnset_equalsPreviewBatch() public {
        _fundPot(105 * P0_USDC / 10);
        Preview memory p = _previewFor(other);
        (uint256 f, uint256 t, uint256 pd, uint256 pc, uint256 o, uint256 pu, uint256 ns) = batch.previewBatch();
        assertFalse(p.lockedOut);
        assertEq(p.free, f);
        assertEq(p.total, t);
        assertEq(p.paid, pd);
        assertEq(p.paidCost, pc);
        assertEq(p.owed, o);
        assertEq(p.potUSD, pu);
        assertEq(p.nextStepUSDC, ns);
    }

    // =====================================================================
    // 7. Reentrancy
    // =====================================================================

    function test_ReentrantGate_cannotReenterBatchMint() public {
        _fundPot(10 * P0_USDC);
        _setGate();
        gate.setReenter(address(batch), true);
        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        vm.prank(caller);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        batch.batchMint(total, 0, recipient, paidCost, _bonusTokens(), _zeros());
        assertEq(batch.pendingBuyUSDC(), 0);
    }

    /// @dev Story 038 regression: a DIRECT transfer is pot (it funds batches and shows in
    ///      `availablePotUSDC`/`previewBatch`) but never counts toward `potSteps` or the figure
    ///      handed to `authorize`. Story 041 (`pns30m1`): this holds only while NO stream is
    ///      registered (here: no streamer at all), because then the entry sweep is skipped (guard
    ///      (a)) and the direct transfer stays as unmetered pot. Story 042: with no streamer batches
    ///      size from the RAW pot (predecessor mode), so `batchPotSteps()` reports it and the gate's
    ///      admission backstop sees it. With a stream registered the same transfer is swept
    ///      into the stream instead (see `StepLockGateSweepRegression.t.sol`).
    function test_PotSteps_directFundingNotMetered_butFundsBatch() public {
        _fundPot(15 * P0_USDC);
        assertEq(batch.availablePotUSDC(), 15 * P0_USDC, "raw pot");
        assertEq(batch.potSteps(), 0, "direct mint is not metered");
        assertEq(batch.batchPotSteps(), 15, "story 041: the raw backstop figure sees it");
        batch.sweepUnmetered(); // no streamer: a no-op, never a revert
        assertEq(batch.availablePotUSDC(), 15 * P0_USDC, "nothing swept without a streamer");
        (uint256 f,,,,,,) = batch.previewBatch();
        assertEq(f, 15, "but it still sets the batch");

        _setGate();
        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, 15, "direct funding pays out");
        assertEq(gate.lastPotSteps(), 0, "the gate saw the metered figure");

        // Metered + direct: the gate sees only the metered part.
        _streamPot(3 * P0_USDC + P0_USDC / 2); // P0 grew 1 bp per paid mint: 3.5 steps' USDC for 3
        assertEq(batch.potSteps(), 3);
        _batchAs(caller, 0);
        assertEq(gate.lastPotSteps(), 3);
    }

    // =====================================================================
    // 8. Story 038: metered-pot accounting (`streamedPotUSDC`)
    // =====================================================================

    function _thirdPartySettle() internal {
        address third = makeAddr("thirdParty");
        usdc.mint(third, 1);
        vm.startPrank(third);
        usdc.approve(address(_potStreamer), 1);
        _potStreamer.collectNudge(address(batch), address(usdc), 1);
        vm.stopPrank();
    }

    function _assertMeteredWithinPot() internal view {
        assertLe(batch.streamedPotUSDC(), batch.availablePotUSDC(), "streamedPotUSDC <= availablePotUSDC");
    }

    function test_Metered_creditedOnBatch_fromFlushAndThirdPartySettle() public {
        _streamPot(5 * P0_USDC);
        _thirdPartySettle(); // 5 steps land outside any batch, uncredited until the next batch
        assertEq(batch.streamedPotUSDC(), 0, "credited lazily");
        assertEq(batch.potSteps(), 5, "but the view already counts it");
        _cfg(2, 3, 0);
        _batchAs(caller, 0); // credits 5 steps, reserves 2
        assertEq(batch.streamedPotUSDC(), 3 * P0_USDC, "5 credited, 2 debited");
        _assertMeteredWithinPot();
    }

    /// @dev Story 042 (audit run 32 M-01 `pns31f2`, (B)), rewritten from story 041's
    ///      "batch debit saturating, spends metered first": with a streamer set, batches size from
    ///      the METERED pot, so the batch debit is EXACT (`streamedPotUSDC` falls by exactly
    ///      `reservedUSDC`) and parked sub-floor dust (`< SWEEP_FLOOR_USDC`) is never spent by a
    ///      batch. 5.5 streamed steps plus 0.5 USDC of direct dust (below the 1 USDC floor, left in
    ///      place): a 4-step capped batch reserves 40 USDC of metered pot; the next, uncapped batch
    ///      reserves exactly the 1.5 metered steps left; the dust survives both. The saturating
    ///      debit is still reachable in no-streamer mode (raw sizing), pinned at the end.
    function test_Metered_batchDebit_exact_dustUntouched() public {
        uint256 dust = 5e5;
        _streamPot(5 * P0_USDC + P0_USDC / 2);
        _fundPot(dust);
        _cfg(4, 3, 0);
        _batchAs(caller, 0);
        assertEq(_potStreamer.totalStreamed(address(batch), address(usdc)), 5 * P0_USDC + P0_USDC / 2, "dust not swept");
        assertEq(batch.pendingBuyUSDC(), 4 * P0_USDC, "reserve = 4 metered steps");
        assertEq(batch.streamedPotUSDC(), P0_USDC + P0_USDC / 2, "exact debit: 5.5 - 4 metered steps left");
        assertEq(batch.availablePotUSDC(), P0_USDC + P0_USDC / 2 + dust, "1.5 metered steps + the dust");
        _assertMeteredWithinPot();

        _cfg(7, 3, 0);
        _batchAs(caller, 0); // uncapped: reserves the whole METERED pot, not the dust
        assertEq(batch.pendingBuyUSDC(), 5 * P0_USDC + P0_USDC / 2, "exactly the metered pot reserved");
        assertEq(batch.streamedPotUSDC(), 0, "exact debit to zero, no saturation needed");
        assertEq(batch.availablePotUSDC(), dust, "the dust is untouched by batches");
        assertEq(batch.potSteps(), 0);
        (uint256 f,,,,,,) = batch.previewBatch();
        assertEq(f, 0, "the dust is not batchable");
        _assertMeteredWithinPot();

        // And with 1 USDC or more of direct funding, the sweep moves it into the stream instead.
        _fundPot(5 * P0_USDC);
        uint256 buffer0 = _buffer();
        Preview memory p = _previewFor(caller);
        assertEq(p.total, 0, "the preview models the sweep: nothing metered, nothing to batch");
        batch.sweepUnmetered();
        assertEq(_buffer(), buffer0 + 5 * P0_USDC + dust, "direct USDC and the dust swept together");
        assertEq(batch.availablePotUSDC(), 0);
        _assertMeteredWithinPot();

        // No-streamer mode keeps the predecessor's raw sizing: a batch can then spend unmetered
        // pot, and the metered debit saturates at zero.
        vm.warp(block.timestamp + 20 days);
        _thirdPartySettle(); // land the swept USDC back as metered pot (credited on the next batch)
        vm.prank(owner);
        batch.setNudgeStreamer(address(0)); // credits on the way out
        uint256 m = batch.streamedPotUSDC();
        assertEq(m, 5 * P0_USDC + dust, "metered back");
        _fundPot(3 * P0_USDC); // unmetered: raw sizing pays it
        _cfg(50, 3, 0);
        (, uint256 free,) = _batchAs(caller, 0);
        assertEq(free, 8, "raw sizing: 5.05 metered + 3 direct steps");
        assertEq(batch.streamedPotUSDC(), 0, "the debit (> metered) saturates at zero");
        _assertMeteredWithinPot();
    }

    function _buffer() internal view returns (uint256 buffer) {
        (, buffer,,) = _potStreamer.streams(address(batch), address(usdc));
    }

    /// @dev Story 042 (`rescueERC20` debit order): a discount-token rescue spends the UNMETERED
    ///      part of the unreserved pot first, then the metered pot (saturating at zero, which only
    ///      a rescue of more than the metered pot can reach). Was (story 038/041): metered first,
    ///      leaving an unmetered remainder for the next sweep.
    function test_Metered_rescueDebit_unmeteredFirst_thenSaturating() public {
        _streamPot(5 * P0_USDC);
        _thirdPartySettle(); // land the streamed USDC on the minter (un-flushed USDC is not pot yet)
        _fundPot(5 * P0_USDC);
        vm.startPrank(owner);
        batch.rescueERC20(IERC20(address(usdc)), owner, 2 * P0_USDC);
        assertEq(batch.streamedPotUSDC(), 5 * P0_USDC, "rescue credits, then spends the 5 unmetered steps first");
        batch.rescueERC20(IERC20(address(usdc)), owner, 6 * P0_USDC);
        assertEq(batch.streamedPotUSDC(), 2 * P0_USDC, "3 unmetered + 3 metered: exact metered debit");
        batch.rescueERC20(IERC20(address(usdc)), owner, 2 * P0_USDC);
        vm.stopPrank();
        assertEq(batch.streamedPotUSDC(), 0, "metered spent to zero");
        assertEq(batch.availablePotUSDC(), 0);
        _assertMeteredWithinPot();

        // Nothing unmetered left behind: the sweep has nothing to move.
        uint256 buffer0 = _buffer();
        batch.sweepUnmetered();
        assertEq(_buffer(), buffer0, "no remainder to sweep");
        _assertMeteredWithinPot();
    }

    /// @dev An uncredited third-party settle followed by a rescue of the whole pot must not leave a
    ///      metered figure larger than the pot (rescue credits before it debits).
    function test_Metered_rescueAfterUncreditedSettle_keepsInvariant() public {
        _streamPot(5 * P0_USDC);
        _thirdPartySettle();
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), owner, 5 * P0_USDC);
        assertEq(batch.streamedPotUSDC(), 0);
        // Story 041: a direct step is swept into the stream (exactly one step: at the floor), and
        // only comes back to the pot, metered, over the window.
        _fundPot(P0_USDC);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 0, "exactly one step is swept");
        _assertMeteredWithinPot();
        vm.warp(block.timestamp + 20 days);
        assertEq(batch.potSteps(), 1, "it returns metered");
        _batchAs(caller, 0);
        _assertMeteredWithinPot();
    }

    /// @dev Rescuing a non-discount token never touches the metered pot.
    function test_Metered_rescueOtherToken_noDebit() public {
        _streamPot(5 * P0_USDC);
        _batchAs(caller, 0); // credit (5) and debit (5) -> 0; stream another 3
        _streamPot(3 * P0_USDC + P0_USDC / 2);
        _cfg(1, 3, 0);
        _batchAs(caller, 0);
        uint256 m = batch.streamedPotUSDC();
        assertGt(m, 0);
        phUSD.mint(address(batch), 1e18);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(phUSD)), owner, 1e18);
        assertEq(batch.streamedPotUSDC(), m);
    }

    function test_Metered_buyAndBurn_leavesStreamedPotUnchanged() public {
        _streamPot(10 * P0_USDC);
        _cfg(4, 3, 0);
        _batchAs(caller, 0); // reserves 4 steps; metered 6 left
        uint256 m = batch.streamedPotUSDC();
        assertEq(m, 6 * P0_USDC);
        uint256 reserve = batch.pendingBuyUSDC();
        vm.prank(buyer);
        batch.buyAndBurn(reserve, 1, block.timestamp);
        assertEq(batch.pendingBuyUSDC(), 0);
        assertEq(batch.streamedPotUSDC(), m, "buyAndBurn moves the reserve only");
        _assertMeteredWithinPot();
    }

    function test_Metered_setDiscountToken_resets() public {
        _streamPot(5 * P0_USDC);
        _cfg(2, 3, 0);
        _batchAs(caller, 0);
        assertGt(batch.streamedPotUSDC(), 0);
        // The reserve must be empty to change the token.
        uint256 reserve = batch.pendingBuyUSDC();
        vm.prank(buyer);
        batch.buyAndBurn(reserve, 1, block.timestamp);

        vm.startPrank(owner);
        batch.setDiscountToken(address(0));
        assertEq(batch.streamedPotUSDC(), 0, "reset on token change");
        batch.setDiscountToken(address(usdc));
        vm.stopPrank();
        assertEq(batch.streamedPotUSDC(), 0, "re-checkpointed: old settles not re-credited");
        assertEq(batch.potSteps(), 0, "metered pot restarts from zero");
        _streamPot(2 * P0_USDC + P0_USDC / 2); // P0 grew 1 bp per paid mint
        assertEq(batch.potSteps(), 2, "new streamed inflow counts");
    }

    function test_Metered_setNudgeStreamer_rejectsV1() public {
        NudgeStreamer v1 = new NudgeStreamer(owner);
        vm.prank(owner);
        vm.expectRevert();
        batch.setNudgeStreamer(address(v1));
        assertEq(batch.nudgeStreamer(), address(0));
    }

    function test_Metered_setNudgeStreamer_reCheckpointsWithoutCrediting() public {
        _streamPot(5 * P0_USDC);
        _thirdPartySettle(); // 5 steps settled by the CURRENT streamer, not yet credited

        // A second V2 streamer that has already delivered 4 steps to this minter while inactive.
        NudgeStreamerV2 b = new NudgeStreamerV2(owner);
        vm.prank(owner);
        b.registerStream(address(batch), address(usdc), 1 days);
        address d = makeAddr("bDonor");
        usdc.mint(d, 4 * P0_USDC + 1);
        vm.startPrank(d);
        usdc.approve(address(b), type(uint256).max);
        b.collectNudge(address(batch), address(usdc), 4 * P0_USDC);
        vm.warp(block.timestamp + 2 days);
        b.collectNudge(address(batch), address(usdc), 1); // settles 4 steps to the minter
        vm.stopPrank();
        assertEq(b.totalStreamed(address(batch), address(usdc)), 4 * P0_USDC);

        vm.prank(owner);
        batch.setNudgeStreamer(address(b));
        assertEq(batch.streamedPotUSDC(), 5 * P0_USDC, "old streamer's settles credited, new jump not");
        assertEq(batch.potSteps(), 5);
        assertEq(batch.availablePotUSDC(), 9 * P0_USDC, "the 4 steps are pot, just unmetered");
        _assertMeteredWithinPot();
    }

    function test_Metered_streamerUnset_nonIncreasing() public {
        _streamPot(5 * P0_USDC);
        _thirdPartySettle(); // settled but not yet credited
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        uint256 m = batch.streamedPotUSDC();
        assertEq(m, 5 * P0_USDC, "credited on the way out");
        _fundPot(10 * P0_USDC);
        assertEq(batch.potSteps(), 5, "direct funding does not raise it");
        // Story 041: with no streamer the sweep is skipped (guard (a)). Story 042: with no streamer
        // batches size from the RAW pot, and the backstop figure is that raw pot.
        assertEq(batch.batchPotSteps(), 15, "raw = 5 metered + 10 direct");
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 15 * P0_USDC, "no streamer: nothing swept");
        _cfg(2, 3, 0);
        _batchAs(caller, 0);
        assertLe(batch.streamedPotUSDC(), m, "only shrinks");
        _fundPot(P0_USDC);
        _batchAs(caller, 0);
        assertLe(batch.streamedPotUSDC(), m);
        _assertMeteredWithinPot();
    }

    // ---- stream helper ----

    NudgeStreamerV2 internal _potStreamer;

    /// @dev Story 038: stream `amount` USDC into the pot through a `NudgeStreamerV2` (set up on
    ///      first use) and warp two windows so it is fully released, un-flushed.
    function _streamPot(uint256 amount) internal {
        if (address(_potStreamer) == address(0)) {
            _potStreamer = new NudgeStreamerV2(owner);
            vm.startPrank(owner);
            batch.setNudgeStreamer(address(_potStreamer));
            _potStreamer.registerStream(address(batch), address(usdc), 10 days);
            vm.stopPrank();
        }
        address donor = makeAddr("potDonor");
        usdc.mint(donor, amount);
        vm.startPrank(donor);
        usdc.approve(address(_potStreamer), amount);
        _potStreamer.collectNudge(address(batch), address(usdc), amount);
        vm.stopPrank();
        vm.warp(block.timestamp + 20 days);
    }

    function _streamSetup(uint256 amount) internal returns (NudgeStreamerV2 streamer) {
        streamer = new NudgeStreamerV2(owner);
        vm.startPrank(owner);
        batch.setNudgeStreamer(address(streamer));
        streamer.registerStream(address(batch), address(usdc), 10 days);
        vm.stopPrank();
        address donor = makeAddr("donor");
        usdc.mint(donor, amount);
        vm.startPrank(donor);
        usdc.approve(address(streamer), amount);
        streamer.collectNudge(address(batch), address(usdc), amount);
        vm.stopPrank();
    }
}
