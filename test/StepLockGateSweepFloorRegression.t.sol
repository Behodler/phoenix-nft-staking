// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// =============================================================================
//  Story 042 — permanent regression for audit run 32 M-01 (`pns31f2`, fingerprint `e9b33c089669`;
//  carryover M-02 `da921118de14`; fix-pending `pns30m1`) and L-01 (`pns32l1`).
//
//  M-01: story 041's fixed ONE-STEP sweep floor left a sub-step direct transfer unswept, and
//  `_prepareBatch` sized `free` from the RAW pot. An attacker topped a metered sub-step remainder
//  `m` up to a live step with `d = liveStep - m < 1 step` and batched in the same transaction,
//  taking the whole bonus basket for one free NFT.
//
//  The fix (owner rulings 2026-11-28, full fix):
//  - (A) the sweep floor is an absolute RAW 1 USDC (`SWEEP_FLOOR_USDC = 1e6`);
//  - (B) with a streamer set, batches size from the METERED pot, so unswept USDC of any size never
//    counts toward a batch; raw sizing only with no streamer; `batchPotSteps()` (was
//    `rawPotSteps()`) is that sizing figure and the gate's admission backstop;
//  - `rescueERC20` spends unmetered USDC first.
//
//  Section 1 ports the run-32 PoC (`~/code/audits/phoenix-nft-staking/work/test/poc/
//  PoC_Run32_M01_SweepFloor.t.sol`) with the exploit assertions flipped. Sections 2-9 are the
//  story's new tests 2-9; test 10 (invariants) lives in
//  `BatchNFTMinterNudgeDiscountLockableInvariant.t.sol`.
// =============================================================================

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";

/// @dev Donates and batches ATOMICALLY (one transaction), as the run-32 PoC's `M01Attacker`.
contract SweepFloorAttacker {
    BatchNFTMinterNudgeDiscountLockable internal immutable batch;
    IERC20 internal immutable usdc;
    IERC20 internal immutable usds;

    constructor(BatchNFTMinterNudgeDiscountLockable b, IERC20 c, IERC20 s) {
        batch = b;
        usdc = c;
        usds = s;
    }

    function attack(
        uint256 donation,
        uint256 expectedTotal,
        uint8 boost,
        uint256 maxPayment,
        address recipient,
        address[] calldata bonusTokens,
        uint256[] calldata mins
    ) external returns (uint256 totalPaid, uint256 free, uint256 paid) {
        if (donation != 0) usdc.transfer(address(batch), donation);
        usds.approve(address(batch), maxPayment);
        return batch.batchMint(expectedTotal, boost, recipient, maxPayment, bonusTokens, mins);
    }
}

contract StepLockGateSweepFloorRegressionTest is StepLockGateIntegrationFixture {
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

    uint256 internal constant PH_BONUS = 600e18;
    uint256 internal constant KENDU_BONUS = 900e18;
    uint256 internal constant FLOOR = 1e6;

    address internal attackerEOA = makeAddr("attackerEOA");
    SweepFloorAttacker internal attacker;

    function setUp() public override {
        super.setUp();
        attacker = new SweepFloorAttacker(batch, IERC20(address(usdc)), IERC20(address(usds)));
        usds.mint(address(attacker), CALLER_USDS);
    }

    // ---- helpers ----

    /// @dev A legitimate 1-step holder batch over `stream` metered USDC leaves the metered remainder
    ///      `m = stream - 1 step` (a lock-capped batch reserves only `free * P0`), then a fresh bonus
    ///      basket fully streams in. Returns `m`.
    function _setupRemainder(uint256 stream) internal returns (uint256 m) {
        _lock(holder, 1, 1);
        _streamPot(stream);
        (, uint256 hFree,) = _batchAs(holder);
        assertEq(hFree, 1, "holder batch: 1 free step");
        m = batch.streamedPotUSDC();
        assertEq(m, stream - P0_USDC, "metered remainder");
        assertEq(batch.availablePotUSDC(), m, "the remainder is all metered");
        _donate(address(phUSD), PH_BONUS);
        _donate(address(kendu), KENDU_BONUS);
        vm.warp(block.timestamp + 2 * BONUS_DURATION);
    }

    /// @dev One step in USDC at the LIVE price (P0 grows by GROWTH_BPS per paid mint), rounded up.
    function _stepUSDC() internal view returns (uint256) {
        (, uint256 p0,,) = burnable.configs(IDX);
        return (p0 + CONV - 1) / CONV;
    }

    function _basket() internal view returns (uint256 ph, uint256 k) {
        ph = phUSD.balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(phUSD));
        k = kendu.balanceOf(address(batch)) + streamer.pendingStream(address(batch), address(kendu));
    }

    function _streamBuffer() internal view returns (uint256 buffer) {
        (, buffer,,) = streamer.streams(address(batch), address(usdc));
    }

    function _rate() internal view returns (uint256 rate) {
        (,, rate,) = streamer.streams(address(batch), address(usdc));
    }

    /// @dev The atomic donate + batch must revert `NoDiscountAvailable` and move nothing.
    function _assertAttackReverts(uint256 d) internal {
        usdc.mint(address(attacker), d);
        (, uint8 boost,,) = batch.previewBoost();
        vm.prank(attackerEOA);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        attacker.attack(d, 2, boost, CALLER_USDS, attackerEOA, _bonusTokens(), _zeros());
        (uint256 ph, uint256 k) = _basket();
        assertEq(ph, PH_BONUS, "phUSD basket untouched");
        assertEq(k, KENDU_BONUS, "Kendu basket untouched");
        assertEq(phUSD.balanceOf(attackerEOA), 0);
        assertEq(kendu.balanceOf(attackerEOA), 0);
        assertEq(usds.balanceOf(address(attacker)), CALLER_USDS, "attacker paid nothing");
    }

    // =====================================================================
    // 1. Ported run-32 PoC: m = 4e6, d = live step - m = 6.001e6 -> reverts
    // =====================================================================

    function test_M01_ported_subStepDonationPlusBatch_revertsNoDiscount() public {
        uint256 m = _setupRemainder(P0_USDC + 4e6);
        assertEq(m, 4e6);
        Preview memory pre = _previewFor(address(attacker));
        assertEq(pre.free, 0, "no batch on the sub-step pot");
        uint256 d = pre.nextStepUSDC;
        assertEq(d, _stepUSDC() - m, "shortfall = live step - m");
        assertEq(d, 6.001e6, "the PoC's donation");
        (uint256 ph, uint256 k) = _basket();
        assertEq(ph, PH_BONUS);
        assertEq(k, KENDU_BONUS);

        _assertAttackReverts(d);
        assertEq(batch.availablePotUSDC(), m, "the pot is unchanged");
        assertEq(batch.streamedPotUSDC(), m);
    }

    // =====================================================================
    // 2. Residual CLOSED: m = 9.5e6, d = 0.501e6 (< 1 USDC, unswept) still cannot complete a step
    // =====================================================================

    function test_M01_residual_subFloorDonation_revertsNoDiscount() public {
        uint256 m = _setupRemainder(P0_USDC + 9.5e6);
        assertEq(m, 9.5e6);
        uint256 d = _stepUSDC() - m;
        assertEq(d, 0.501e6, "below the 1 USDC floor: would be left unswept");
        assertEq(_previewFor(address(attacker)).nextStepUSDC, d);
        _assertAttackReverts(d);
    }

    function test_M01_residual_donationSweep_allRevert() public {
        uint256 m = _setupRemainder(P0_USDC + 9.5e6);
        uint256[4] memory ds = [uint256(1), FLOOR - 1, FLOOR, _stepUSDC() - m];
        for (uint256 i; i < ds.length; ++i) {
            uint256 snap = vm.snapshotState();
            _assertAttackReverts(ds[i]);
            vm.revertToState(snap);
        }
    }

    // =====================================================================
    // 3. Liveness: a swept donation meters back to the public; sub-floor dust survives batches
    // =====================================================================

    function test_Liveness_sweptDonationMetersBack_dustSurvives() public {
        uint256 m = _setupRemainder(P0_USDC + 4e6);
        uint256 d = _stepUSDC() - m;
        usdc.mint(address(this), d);
        usdc.transfer(address(batch), d);
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), d);
        batch.sweepUnmetered();
        assertEq(_previewFor(other).free, 0, "not yet metered");
        vm.warp(block.timestamp + 2 * USDC_DURATION);
        assertEq(batch.potSteps(), 1, "m + swept d is one metered step after the window");
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 1, "the public gets the step");
        assertEq(phUSD.balanceOf(recipient), PH_BONUS, "with the basket");

        // Sub-floor dust survives an uncapped batch untouched.
        uint256 dust = 0.4e6;
        _streamPot(2 * _stepUSDC());
        _fundPot(dust);
        (, free,) = _batchAs(other);
        assertGe(free, 1);
        assertEq(batch.streamedPotUSDC(), 0, "the uncapped batch reserved the whole metered pot");
        assertEq(batch.availablePotUSDC(), dust, "the dust is untouched");

        // A second top-up crossing 1 USDC is swept (dust included) and meters back.
        _fundPot(0.7e6);
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 1.1e6);
        batch.sweepUnmetered();
        assertEq(batch.availablePotUSDC(), 0);
        vm.warp(block.timestamp + 2 * USDC_DURATION);
        assertEq(_previewFor(other).potUSD, 1.1e6 * CONV, "metered back (un-flushed) into the sizing pot");
    }

    // =====================================================================
    // 4. Preview == outcome at excess 1e6 - 1 and 1e6
    // =====================================================================

    function _previewEqualsOutcome(uint256 excess, bool swept) internal {
        _streamPot(3 * P0_USDC + 5e6); // 3.5 metered steps
        _fundPot(excess);
        Preview memory p = _previewFor(other);
        (,,, uint256 reserved) = batch.previewBoost();
        assertEq(p.free, 3, "free from the metered pot");
        assertEq(batch.potSteps(), 3);
        assertEq(batch.batchPotSteps(), 3, "the sizing figure == potSteps with a streamer");
        assertEq(reserved, 35e6, "uncapped: the whole metered pot, never the excess");

        if (swept) {
            vm.expectEmit(address(batch));
            emit UnmeteredSwept(address(streamer), excess);
        }
        vm.expectEmit(address(batch));
        emit BatchMinted(recipient, p.free, p.paid, p.paidCost, reserved, p.owed);
        vm.prank(other);
        (uint256 totalPaid, uint256 free, uint256 paid) =
            batch.batchMint(p.total, 0, recipient, p.paidCost, _bonusTokens(), _zeros());
        assertEq(free, p.free);
        assertEq(paid, p.paid);
        assertEq(totalPaid, p.paidCost);
        assertEq(batch.pendingBuyUSDC(), reserved, "tx reserve == preview reserve");
        assertEq(batch.availablePotUSDC(), swept ? 0 : excess, "the excess: swept or parked");
        assertEq(_streamBuffer(), swept ? excess : 0);
    }

    function test_Preview_equalsOutcome_excessBelowFloor() public {
        _previewEqualsOutcome(FLOOR - 1, false);
    }

    function test_Preview_equalsOutcome_excessAtFloor() public {
        _previewEqualsOutcome(FLOOR, true);
    }

    // =====================================================================
    // 5. Fallback: no streamer -> raw sizing; streamer set but unregistered -> fail-closed
    // =====================================================================

    function test_Fallback_noStreamer_rawSizing_backstopFires() public {
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        _fundPot(5 * P0_USDC);
        assertEq(batch.batchPotSteps(), 5, "no streamer: raw sizing");
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 5, 1));
        nft.safeTransferFrom(holder, address(gate), 1, 1, "");
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 5, "the direct pot batches from raw");
    }

    function test_Fallback_unregisteredStream_failsClosed_thenRegisterSweepWarp_batches() public {
        NudgeStreamerV2 fresh = new NudgeStreamerV2(owner);
        vm.prank(owner);
        batch.setNudgeStreamer(address(fresh));
        _fundPot(3 * P0_USDC);
        assertEq(batch.batchPotSteps(), 0, "fail-closed: nothing batchable");
        vm.prank(other);
        vm.expectRevert(BatchNFTMinterNudgeDiscountLockable.BatchMint__NoDiscountAvailable.selector);
        batch.batchMint(1, 0, recipient, type(uint256).max, _bonusTokens(), _zeros());

        vm.prank(owner);
        fresh.registerStream(address(batch), address(usdc), USDC_DURATION);
        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(fresh), 3 * P0_USDC);
        batch.sweepUnmetered();
        vm.warp(block.timestamp + 2 * USDC_DURATION);
        assertEq(batch.potSteps(), 3);
        (, uint256 free,) = _batchAs(other);
        assertEq(free, 3, "registered, swept and metered: the batch succeeds");
    }

    // =====================================================================
    // 6. L-01 closed: parked dust never trips the backstop
    // =====================================================================

    /// @dev The story's case (1.5 metered steps + 0.6 USDC dust) plus the boundary-crossing one
    ///      (1.95 steps + 0.6 USDC: raw 2.01 floors to 2, metered to 1), which story 041's raw
    ///      backstop refused with a spurious `WouldBeLapsed(2, 1)`.
    function test_L01_dustDoesNotTripBackstop_lockAndHolderBatch() public {
        _l01Case(15e6);
    }

    function test_L01_dustLiftsRawOverStep_backstopNotTripped() public {
        _l01Case(19.5e6);
        assertEq(batch.streamedPotUSDC(), 9.5e6, "0.95 metered step left after the holder's step");
    }

    function _l01Case(uint256 metered) internal {
        _streamPot(metered);
        _fundPot(0.6e6); // parked sub-floor dust
        uint256 steps = batch.potSteps();
        assertEq(steps, 1);
        assertEq(batch.batchPotSteps(), steps, "batchPotSteps == potSteps");
        _lock(holder, 1, steps);
        (,, bool live) = _lockState();
        assertTrue(live);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 1, "the holder batch gets its step");
        assertEq(batch.availablePotUSDC() - batch.streamedPotUSDC(), 0.6e6, "dust still parked");
    }

    function test_L01_boundary_meteredAtMaxReserved_plusDust_lockSucceeds() public {
        uint256 maxReserved = gate.maxReservedSteps();
        _streamPot(maxReserved * P0_USDC + 9.5e6); // raw with the dust floors to maxReserved + 1
        _fundPot(0.6e6);
        assertEq(batch.potSteps(), maxReserved);
        assertEq(batch.batchPotSteps(), maxReserved);
        _lock(holder, 1, maxReserved);
        (, uint256 reserved, bool live) = _lockState();
        assertEq(reserved, maxReserved);
        assertTrue(live);
    }

    // =====================================================================
    // 7. Exact debit: streamedPotUSDC falls by exactly reservedUSDC; dust untouched
    // =====================================================================

    function test_ExactDebit_uncapped() public {
        _streamPot(35e6);
        _fundPot(0.6e6);
        _batchAs(other);
        assertEq(batch.pendingBuyUSDC(), 35e6);
        assertEq(batch.streamedPotUSDC(), 0, "35 - 35");
        assertEq(batch.availablePotUSDC(), 0.6e6, "dust untouched");
    }

    function test_ExactDebit_capped() public {
        vm.prank(owner);
        batch.setMaxFreePerBatch(2);
        _streamPot(5 * P0_USDC);
        _fundPot(0.6e6);
        _batchAs(other);
        uint256 reserved = batch.pendingBuyUSDC();
        assertEq(reserved, 2 * P0_USDC);
        assertEq(batch.streamedPotUSDC(), 5 * P0_USDC - reserved, "exact");
        assertEq(batch.availablePotUSDC() - batch.streamedPotUSDC(), 0.6e6, "dust untouched");
    }

    function test_ExactDebit_holderCapped() public {
        _lock(holder, 1, 2);
        _streamPot(25e6);
        _fundPot(0.6e6);
        (, uint256 free,) = _batchAs(holder);
        assertEq(free, 2);
        uint256 reserved = batch.pendingBuyUSDC();
        assertEq(reserved, 2 * P0_USDC, "only the USDC backing free * P0");
        assertEq(batch.streamedPotUSDC(), 25e6 - reserved, "exact");
        assertEq(batch.availablePotUSDC() - batch.streamedPotUSDC(), 0.6e6, "dust untouched");
    }

    // =====================================================================
    // 8. minRestart coupling: at minRestart == SWEEP_FLOOR_USDC every sweep restarts the window
    // =====================================================================

    function test_MinRestart_atFloor_sweepOfExactlyFloorRestarts() public {
        vm.prank(owner);
        streamer.setMinRestart(address(usdc), FLOOR);
        _donate(address(usdc), 100e6);
        vm.warp(block.timestamp + 1 days);
        uint256 rateBefore = _rate();
        _fundPot(FLOOR);
        // The sweep's `collectNudge` settles, then restarts: new rate = whole buffer / duration.
        uint256 expectedBuffer = _streamBuffer() - streamer.pendingStream(address(batch), address(usdc)) + FLOOR;
        uint256 expectedRate = (expectedBuffer * 1e18) / USDC_DURATION;
        assertTrue(expectedRate != rateBefore);
        vm.expectEmit(address(streamer));
        emit NudgeCollected(address(batch), address(usdc), address(batch), FLOOR, expectedRate);
        batch.sweepUnmetered();
        assertEq(_rate(), expectedRate, "the window restarted");
    }

    /// @dev The footgun the NatSpec warns about: `minRestart` above the floor lets a swept deposit
    ///      extend the buffer without restarting the window.
    function test_MinRestart_aboveFloor_sweepDoesNotRestart() public {
        vm.prank(owner);
        streamer.setMinRestart(address(usdc), 2 * FLOOR);
        _donate(address(usdc), 100e6);
        vm.warp(block.timestamp + 1 days);
        uint256 rateBefore = _rate();
        _fundPot(FLOOR);
        batch.sweepUnmetered();
        assertEq(_rate(), rateBefore, "no restart: the coupling is violated");
    }

    // =====================================================================
    // 9. rescueERC20 spends unmetered first
    // =====================================================================

    function test_Rescue_unmeteredFirst_meteredUnchanged() public {
        _streamPot(5 * P0_USDC);
        _donate(address(usdc), 1); // settle the released pot onto the minter
        _fundPot(0.6e6);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), donor, 0.6e6);
        assertEq(batch.streamedPotUSDC(), 5 * P0_USDC, "metered pot unchanged");
        assertEq(batch.availablePotUSDC(), 5 * P0_USDC);
        assertEq(batch.potSteps(), 5, "lapse progress untouched");

        // A rescue past the unmetered part then debits metered, exactly.
        _fundPot(0.6e6);
        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), donor, 0.6e6 + P0_USDC);
        assertEq(batch.streamedPotUSDC(), 4 * P0_USDC);
        assertLe(batch.streamedPotUSDC(), batch.availablePotUSDC(), "metered <= raw");
    }
}
