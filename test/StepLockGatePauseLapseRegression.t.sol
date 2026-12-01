// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {StepLockGate} from "../src/StepLockGate.sol";
import {IMintDebtRatio} from "../src/interfaces/IMintDebtRatio.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";

/// @title StepLockGate — forfeit only when the holder could have claimed (story 045)
///
/// Ported from audit run 35 (phoenix-nft-staking `work/test35/`: `R35ClearLock`, `R35EconClearLock`,
/// `R35ValidatorControls`), with the FIXED-behaviour expectations of the human's 2026-12-01 ruling:
/// escrow is forfeited only when the lapse is PROVEN and the holder COULD have claimed; anything
/// unknown or blocked refunds.
///
///   - pns29l4 (pause lapse): a minter pause freezes the lapse figure, so neither the first
///     post-unpause batch nor a `clearLock` during the pause can forfeit a lock that was live at
///     the pause.
///   - pns35l1 / pns35f1 (revert-means-lapsed): a reverting `potSteps()` inside `clearLock` refunds.
///   - pns31l1 (unwired gate, clear path): `clearLock` of a gate the minter no longer consults refunds.
///
/// The anti-race rule of stories 043/044 survives: a genuine lapse while the minter is unpaused and
/// wired still forfeits on both paths (public batch, `clearLock`).
contract StepLockGatePauseLapseRegressionTest is StepLockGateIntegrationFixture {
    event LockCleared(address indexed holder, uint256 reserved, uint256 refunded);

    // ---- helpers ----

    function _tryBatch(address who) internal returns (bool ok, bytes memory ret) {
        Preview memory pv = _previewFor(who);
        (, uint8 boost,,) = batch.previewBoost();
        bytes memory cd =
            abi.encodeCall(batch.batchMint, (pv.total, boost, recipient, pv.paidCost, _bonusTokens(), _zeros()));
        vm.prank(who);
        (ok, ret) = address(batch).call(cd);
    }

    /// @dev A public (non-holder) batch sized from the unlocked `previewBatch`, so a live lock's
    ///      refusal comes from the gate, not from a zero-sized quote.
    function _tryPublicBatch(address who) internal returns (bool ok, bytes memory ret) {
        (, uint256 total,, uint256 paidCost,,,) = batch.previewBatch();
        (, uint8 boost,,) = batch.previewBoost();
        bytes memory cd =
            abi.encodeCall(batch.batchMint, (total, boost, recipient, paidCost, _bonusTokens(), _zeros()));
        vm.prank(who);
        (ok, ret) = address(batch).call(cd);
    }

    function _pause() internal {
        vm.prank(pauser);
        batch.pause();
    }

    function _unpause() internal {
        vm.prank(pauser);
        batch.unpause();
    }

    function _clear() internal {
        vm.prank(owner);
        gate.clearLock();
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(gate) && logs[i].topics[0] == topic) n++;
        }
    }

    function _coolAll() internal {
        vm.cool(address(gate));
        vm.cool(address(batch));
        vm.cool(address(streamer));
        vm.cool(address(usdc));
        vm.cool(address(psm));
        vm.cool(address(burnable));
        vm.cool(address(nft));
        vm.cool(address(hook));
    }

    // =====================================================================
    // 1. pns29l4 — pause lapse
    // =====================================================================

    /// Ported V3 (`test_V_pauseLapse_unpauseWithoutClear_alsoForfeits`): lock 3, stream 2, pause,
    /// stream 2, unpause. The paused-period USDC is not metered, so the holder's own first batch is a
    /// live CLAIM (k = 2: 1 compulsory + 1 from escrow burned, 1 refunded), not a forfeit.
    function test_PauseLapse_unpauseThenHolderBatch_claimsNotForfeits() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        _pause();
        _streamPot(2 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "the lapse figure is frozen while paused");
        _unpause();
        (,, live) = gate.lockInfo();
        assertTrue(live, "still live at the unpause");

        vm.recordLogs();
        (bool ok,) = _tryBatch(holder);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, "holder batch succeeds");
        assertEq(_count(logs, LockClaimed.selector), 1, "LockClaimed");
        assertEq(_count(logs, LockLapsed.selector), 0, "no LockLapsed");
        assertEq(_burnedOf(1), 2, "1 compulsory + 1 for k=2, as in V2");
        assertEq(gate.owed(holder, 1), 1, "unused escrow refunded");
        _assertGateAccounting("claim after unpause");
    }

    /// Variant: same, but a NON-holder batches first after the unpause: the lock is still live, so
    /// the gate refuses them.
    function test_PauseLapse_unpauseThenNonHolderBatch_stillLocked() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        _pause();
        _streamPot(2 * P0_USDC);
        _unpause();

        (bool ok, bytes memory ret) = _tryPublicBatch(other);
        assertFalse(ok, "non-holder refused");
        assertEq(ret, abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, 3), "StepLock__Locked");
        (address h,, bool live) = gate.lockInfo();
        assertEq(h, holder);
        assertTrue(live, "lock still live");
        assertEq(_burnedOf(1), 1, "only the compulsory NFT burned");
    }

    /// Ported R35E (`test_R35E_pauseThenClear_forfeitsLockThatWasLiveAtPause`): the lock stays live
    /// through the pause and the owner's `clearLock` refunds it.
    function test_PauseLapse_clearWhilePaused_refunds() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "live at pause");

        _pause();
        Preview memory pv = _previewFor(holder);
        (, uint8 boost,,) = batch.previewBoost();
        address[] memory bt = _bonusTokens();
        uint256[] memory z = _zeros();
        vm.prank(holder);
        vm.expectRevert(Pausable.EnforcedPause.selector); // the holder cannot claim while paused
        batch.batchMint(pv.total, boost, recipient, pv.paidCost, bt, z);

        _streamPot(2 * P0_USDC); // the stream keeps metering out through the pause
        (,, live) = gate.lockInfo();
        assertTrue(live, "the lapse figure does not rise while paused");

        _clear();
        assertEq(gate.owed(holder, 1), 2, "escrow refunded");
        assertEq(_burnedOf(1), 1, "only the compulsory NFT burned");
        _assertGateAccounting("clear while paused");
    }

    /// New: a lock that lapsed BEFORE the pause reads lapsed through the pause, but `clearLock`
    /// during the pause refunds it (the holder cannot claim at clear time: paused => refund).
    function test_PauseLapse_lapsedBeforePause_clearWhilePaused_refunds() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertFalse(live, "lapsed before the pause");
        _pause();
        (,, live) = gate.lockInfo();
        assertFalse(live, "stays lapsed through the pause (pre-pause delivery is credited at pause)");

        _clear();
        assertEq(gate.owed(holder, 1), 2, "paused => refund");
        assertEq(_burnedOf(1), 1);
        _assertGateAccounting("lapsed-before-pause clear");
    }

    /// New: a lock that lapsed BEFORE the pause, NOT cleared: after the unpause the first public
    /// batch forfeits it (an unpaused public batch still ends a lapsed lock).
    function test_PauseLapse_lapsedBeforePause_unpauseThenPublicBatch_forfeits() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        _pause();
        _streamPot(2 * P0_USDC);
        _unpause();
        (,, bool live) = gate.lockInfo();
        assertFalse(live, "still lapsed after the unpause");

        vm.recordLogs();
        (bool ok,) = _tryBatch(other);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, "public batch succeeds");
        assertEq(_count(logs, LockLapsed.selector), 1, "LockLapsed");
        assertEq(gate.owed(holder, 1), 0, "nothing owed");
        assertEq(_burnedOf(1), 3, "whole lock burned");
        _assertGateAccounting("lapsed public batch after unpause");
    }

    /// While paused, a non-holder's preview stays locked out however long the pause lasts (the
    /// `previewBatchFor` lapse input is frozen too).
    function test_PauseLapse_previewForNonHolder_staysLockedOutWhilePaused() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        _pause();
        for (uint256 i; i < 3; ++i) {
            _streamPot(2 * P0_USDC);
            assertTrue(_previewFor(other).lockedOut, "locked out while paused");
        }
    }

    // =====================================================================
    // 2. pns31l1 — unwired gate, clear path
    // =====================================================================

    /// Ported R35E (`test_R35E_unwireThenClear_forfeitsStaleLock`): after `setLockGate(address(0))`
    /// the holder cannot claim through this gate, so clearing the stale lapsed lock refunds.
    function test_Unwired_clearLapsedLock_refunds() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "live at unwire");

        vm.prank(owner);
        batch.setLockGate(address(0));
        _streamPot(2 * P0_USDC);
        (,, live) = gate.lockInfo();
        assertFalse(live, "lapsed by the figure");

        _clear();
        assertEq(gate.owed(holder, 1), 2, "stale lock refunded");
        assertEq(_burnedOf(1), 1, "only the compulsory NFT burned");
        _assertGateAccounting("unwired clear");
    }

    // =====================================================================
    // 3. pns35l1 / pns35f1 — a reverting potSteps() refunds
    // =====================================================================

    /// Ported R35 (`test_R35_hookRatioRevert_forfeitsLiveLock`): `potSteps()` reverts on a dependency
    /// unrelated to lapse; `clearLock` refunds. `lockInfo()` still reverts in this state (documented,
    /// not fixed).
    function test_ClearLock_potStepsReverts_hookDown_refunds() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "live before");

        vm.mockCallRevert(address(hook), abi.encodeWithSelector(IMintDebtRatio.ratio.selector), "hook down");
        vm.expectRevert();
        batch.potSteps();
        vm.expectRevert();
        gate.lockInfo();

        vm.expectEmit(address(gate));
        emit LockCleared(holder, 3, 2);
        _clear();
        assertEq(gate.owed(holder, 1), 2, "refund on revert");
        assertEq(_burnedOf(1), 1, "only the compulsory NFT burned");
        _assertGateAccounting("hook down clear");
    }

    /// Ported R35 (`test_R35_tinHalted_refundsLapsedLock`), kept as is: tin HALTED makes `potSteps()`
    /// return its 0 sentinel, which reads as live and refunds. Pins that pns29l2 is untouched.
    function test_R35_tinHalted_refundsLapsedLock() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        assertEq(batch.potSteps(), 4, "lapsed");
        psm.setTin(1e18);
        assertEq(batch.potSteps(), 0, "sentinel 0");
        _clear();
        assertEq(gate.owed(holder, 1), 2, "lapsed lock refunded via the sentinel");
    }

    /// Ported R35 (`test_R35_oogSweep_liveLock_neverForfeits`), kept as is: no owner gas limit makes
    /// `potSteps()` OOG inside the try while the outer frame forfeits a LIVE lock.
    function test_R35_oogSweep_liveLock_neverForfeits() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "live");

        uint256 forfeits;
        uint256 successes;
        for (uint256 g = 20_000; g <= 3_000_000; g += 1_000) {
            uint256 snap = vm.snapshotState();
            _coolAll();
            vm.prank(owner);
            (bool ok,) = address(gate).call{gas: g}(abi.encodeCall(StepLockGate.clearLock, ()));
            if (ok) {
                successes++;
                if (gate.owed(holder, 1) == 0) forfeits++;
            }
            vm.revertToState(snap);
        }
        assertGt(successes, 0, "clearLock succeeds at some gas");
        assertEq(forfeits, 0, "OOG-forfeit of a live lock reachable");
    }

    // =====================================================================
    // 4. Positive controls (ported V1, V2, V5)
    // =====================================================================

    function test_V_pausedBatchMint_exactError() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        _pause();
        (bool ok, bytes memory ret) = _tryBatch(holder);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(Pausable.EnforcedPause.selector), "EnforcedPause");
    }

    function test_V_noPause_holderClaimsAtLivePot() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        (bool ok,) = _tryBatch(holder);
        assertTrue(ok, "holder can claim when not paused");
        assertEq(_burnedOf(1), 2, "1 compulsory + 1 for k=2; 1 escrow refunded");
    }

    function test_V_hookRecovers_noClear_holderClaims() public {
        _lock(holder, 1, 3);
        _streamPot(2 * P0_USDC);
        vm.mockCallRevert(address(hook), abi.encodeWithSelector(IMintDebtRatio.ratio.selector), "hook down");
        vm.expectRevert(bytes("hook down"));
        batch.potSteps();
        vm.clearMockedCalls();
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "still live after outage");
        (bool ok,) = _tryBatch(holder);
        assertTrue(ok);
        assertEq(_burnedOf(1), 2, "escrow refunded");
    }

    // =====================================================================
    // 5. The anti-race rule survives: a genuine unpaused lapse forfeits on both paths
    // =====================================================================

    function test_GenuineLapse_unpaused_publicBatch_forfeits() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        vm.recordLogs();
        (bool ok,) = _tryBatch(other);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok);
        assertEq(_count(logs, LockLapsed.selector), 1, "LockLapsed");
        assertEq(gate.owed(holder, 1), 0);
        assertEq(_burnedOf(1), 3, "whole lock burned");
    }

    function test_GenuineLapse_unpaused_clearLock_forfeits() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        vm.expectEmit(address(gate));
        emit LockLapsed(holder, 3, 4, 2);
        vm.expectEmit(address(gate));
        emit LockCleared(holder, 3, 0);
        _clear();
        assertEq(gate.owed(holder, 1), 0, "lapsed lock forfeited");
        assertEq(_burnedOf(1), 3, "whole lock burned");
        _assertGateAccounting("genuine lapse clear");
    }

    // =====================================================================
    // 6. An NFTMinterV2 pause blocks the claim, so clearLock refunds
    // =====================================================================

    function test_NftMinterPaused_clearLapsedLock_refunds() public {
        _lock(holder, 1, 3);
        _streamPot(4 * P0_USDC);
        (,, bool live) = gate.lockInfo();
        assertFalse(live, "lapsed");
        burnable.setPaused(true);
        _clear();
        assertEq(gate.owed(holder, 1), 2, "nftMinter paused => refund");
        assertEq(_burnedOf(1), 1);
        _assertGateAccounting("nftMinter paused clear");
    }
}
