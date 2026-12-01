// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {INudgeStreamer} from "../src/INudgeStreamer.sol";
import {INudgeStreamerV2} from "../src/INudgeStreamerV2.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {IStepLockGate} from "../src/interfaces/IStepLockGate.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {NudgeDiscountLockableFixture} from "./BatchNFTMinterNudgeDiscountLockable.t.sol";
import {MockStepLockGate} from "./mocks/MockStepLockGate.sol";

/// @title BatchNFTMinterNudgeDiscountLockable — pause-aware metering (story 045, audit pns29l4)
///
/// While the minter is paused nothing streamed is credited to `streamedPotUSDC`, so the lapse
/// figure (`potSteps()`, `batchPotSteps()`, `previewBatchFor`'s gate input) cannot rise because of
/// the paused interval. `pause()` first credits pre-pause delivery (best effort: it can never revert
/// because of the streamer). `unpause()` settles the paused-period stream and re-checkpoints WITHOUT
/// crediting, so that USDC becomes unmetered and `sweepUnmetered` re-streams it (delayed, not lost).
/// `unpause()` fails closed (`BatchMint__UnpauseSettleFailed`) when the settle cannot be done.
contract BatchNFTMinterNudgeDiscountLockablePauseMeteringTest is NudgeDiscountLockableFixture {
    event UnmeteredSwept(address indexed streamer, uint256 amount);

    NudgeStreamerV2 internal streamer;
    MockStepLockGate internal mgate;
    address internal donor = makeAddr("donor");
    address internal refundee = makeAddr("refundee");

    uint256 internal constant USDC_DURATION = 10 days;
    uint256 internal constant BONUS_DURATION = 30 days;
    /// @dev 864 USDC over the 10-day window streams exactly 1_000 raw USDC per second (no rate
    ///      floor dust): 1 USDC per 1_000 s, one 10 USDC step per 10_000 s.
    uint256 internal constant D = 864e6;

    function setUp() public override {
        super.setUp();
        streamer = new NudgeStreamerV2(owner);
        mgate = new MockStepLockGate();
        vm.startPrank(owner);
        batch.setNudgeStreamer(address(streamer));
        streamer.registerStream(address(batch), address(usdc), USDC_DURATION);
        streamer.registerStream(address(batch), address(phUSD), BONUS_DURATION);
        streamer.registerStream(address(batch), address(kendu), BONUS_DURATION);
        batch.setLockGate(address(mgate));
        vm.stopPrank();

        usdc.mint(donor, 1_000_000e6);
        vm.prank(donor);
        usdc.approve(address(streamer), type(uint256).max);
    }

    function _donate(uint256 amount) internal {
        vm.prank(donor);
        streamer.collectNudge(address(batch), address(usdc), amount);
    }

    function _pause() internal {
        vm.prank(pauser);
        batch.pause();
    }

    function _unpause() internal {
        vm.prank(pauser);
        batch.unpause();
    }

    struct Fig {
        uint256 pot;
        uint256 batchPot;
        uint256 free;
        uint256 metered;
    }

    function _fig() internal view returns (Fig memory f) {
        f.pot = batch.potSteps();
        f.batchPot = batch.batchPotSteps();
        (f.free,,,,,,) = batch.previewBatch();
        f.metered = batch.streamedPotUSDC();
    }

    function _assertFrozen(Fig memory a, string memory label) internal {
        Fig memory b = _fig();
        assertEq(b.pot, a.pot, string.concat(label, ": potSteps"));
        assertEq(b.batchPot, a.batchPot, string.concat(label, ": batchPotSteps"));
        assertEq(b.free, a.free, string.concat(label, ": previewBatch free"));
        assertEq(b.metered, a.metered, string.concat(label, ": streamedPotUSDC"));
        // previewBatchFor hands the gate the frozen lapse figure.
        vm.expectCall(address(mgate), abi.encodeCall(IStepLockGate.previewCap, (caller, a.pot)));
        batch.previewBatchFor(caller);
    }

    // =====================================================================
    // 1. The lapse figures are frozen while paused
    // =====================================================================

    function test_Paused_lapseFiguresFrozen_acrossWarpAndThirdPartyCalls() public {
        _donate(D);
        vm.warp(block.timestamp + 30_000); // 30 USDC accrued, un-flushed
        uint256 before = batch.potSteps();
        assertEq(before, 3, "3 steps pre-pause");

        _pause();
        Fig memory f = _fig();
        assertEq(f.pot, before, "pause credits pre-pause delivery: the figure does not drop");
        assertEq(f.metered, 30e6, "pre-pause delivery credited at pause");

        vm.warp(block.timestamp + 3 days);
        _assertFrozen(f, "warp");

        _donate(50e6); // third-party collectNudge settles the paused-period stream to the minter
        _assertFrozen(f, "collectNudge");

        vm.warp(block.timestamp + 2 days);
        batch.sweepUnmetered(); // anyone
        _assertFrozen(f, "sweepUnmetered");

        vm.warp(block.timestamp + 1 days);
        vm.prank(owner);
        streamer.rescueFromStream(address(batch), address(usdc), refundee, 1e6);
        _assertFrozen(f, "rescueFromStream");

        vm.warp(block.timestamp + 30 days);
        _assertFrozen(f, "long pause");
    }

    // =====================================================================
    // 2. After the unpause: paused-period USDC is unmetered and re-streamed
    // =====================================================================

    function test_Unpause_pausedPeriodUSDCUnmetered_thenResweptIntoStream() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000); // 20 USDC pre-pause
        _pause();
        vm.warp(block.timestamp + 80_000); // 80 USDC stream out during the pause
        _unpause();

        assertEq(batch.streamedPotUSDC(), 20e6, "only pre-pause delivery metered");
        assertEq(batch.potSteps(), 2, "lapse figure unchanged by the pause");
        assertEq(usdc.balanceOf(address(batch)), 100e6, "the unpause settled the paused-period stream");
        assertEq(streamer.pendingStream(address(batch), address(usdc)), 0);

        vm.expectEmit(address(batch));
        emit UnmeteredSwept(address(streamer), 80e6);
        batch.sweepUnmetered();
        assertEq(usdc.balanceOf(address(batch)), 20e6, "unmetered USDC back in the stream");
        assertEq(batch.potSteps(), 2);

        vm.warp(block.timestamp + 2 * USDC_DURATION);
        assertEq(batch.potSteps(), 86, "delayed, not lost: all 864 USDC metered in the end");
    }

    /// Metering resumes from the unpause moment: post-unpause accrual is metered normally.
    function test_Unpause_meteringResumesFromUnpause() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        _pause();
        vm.warp(block.timestamp + 30_000);
        _unpause();
        batch.sweepUnmetered(); // re-stream the 30 paused-period USDC (the window restarts)
        assertEq(batch.potSteps(), 2);
        vm.warp(block.timestamp + 1 days);
        uint256 pend = streamer.pendingStream(address(batch), address(usdc));
        assertGt(pend, 40e6);
        assertEq(batch.potSteps(), (20e6 + pend) / 10e6, "post-unpause accrual metered");
        _batch();
        assertEq(batch.pendingBuyUSDC(), 20e6 + pend, "the batch reserves exactly the metered pot");
    }

    // =====================================================================
    // 3. pause() never reverts because of the streamer
    // =====================================================================

    function test_Pause_succeedsWhenStreamerReverts() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        vm.mockCallRevert(
            address(streamer), abi.encodeWithSelector(INudgeStreamer.pullPendingStream.selector), "pull down"
        );
        vm.mockCallRevert(
            address(streamer), abi.encodeWithSelector(INudgeStreamerV2.totalStreamed.selector), "total down"
        );
        _pause();
        assertTrue(batch.paused());
        assertEq(batch.streamedPotUSDC(), 0, "credit skipped: holder-favouring");
        vm.clearMockedCalls();
        vm.warp(block.timestamp + 5 days);
        assertEq(batch.potSteps(), 0, "nothing credited while paused");
    }

    /// Low gas: every successful `pause()` leaves the minter paused with AT MOST the full pre-pause
    /// credit (a skipped credit only lowers the lapse figure), and a modest gas limit succeeds.
    function test_Pause_lowGasLimit_neverOverCredits() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        uint256 full = 20e6;
        uint256 successes;
        for (uint256 g = 5_000; g <= 200_000; g += 500) {
            uint256 snap = vm.snapshotState();
            vm.prank(pauser);
            (bool ok,) = address(batch).call{gas: g}(abi.encodeWithSignature("pause()"));
            if (ok) {
                successes++;
                assertTrue(batch.paused(), "paused");
                assertLe(batch.streamedPotUSDC(), full, "never over-credits");
                vm.warp(block.timestamp + 10 days);
                assertLe(batch.potSteps(), 2, "frozen at or below the pre-pause figure");
            }
            vm.revertToState(snap);
        }
        assertGt(successes, 0, "pause succeeds under a modest gas limit");
    }

    // =====================================================================
    // 4. unpause() fails closed when the paused-period settle fails
    // =====================================================================

    function test_Unpause_streamerReverts_failsClosed_thenRecoverByUnsettingStreamer() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        _pause();
        vm.warp(block.timestamp + 5 days);
        vm.mockCallRevert(
            address(streamer), abi.encodeWithSelector(INudgeStreamer.pullPendingStream.selector), "pull down"
        );
        vm.prank(pauser);
        vm.expectRevert(abi.encodeWithSignature("BatchMint__UnpauseSettleFailed()"));
        batch.unpause();
        assertTrue(batch.paused(), "stays paused");
        assertEq(batch.potSteps(), 2, "lapse figure still frozen");

        // Recovery: the owner unsets (or repoints) the streamer; with no streamer there is nothing to settle.
        vm.prank(owner);
        batch.setNudgeStreamer(address(0));
        _unpause();
        assertFalse(batch.paused());
        assertEq(batch.streamedPotUSDC(), 20e6, "the switch while paused credited nothing");
        vm.clearMockedCalls();
    }

    // =====================================================================
    // 5. Admin setters while paused keep the accounting consistent
    // =====================================================================

    function test_Paused_setNudgeStreamer_keepsAccounting() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        _pause();
        vm.warp(block.timestamp + 30_000);
        _donate(1e6); // settles 30 paused-period USDC to the minter

        NudgeStreamerV2 s2 = new NudgeStreamerV2(owner);
        vm.prank(owner);
        batch.setNudgeStreamer(address(s2));
        assertEq(batch.streamedPotUSDC(), 20e6, "the paused-period settle is not credited by the switch");
        assertEq(batch.potSteps(), 2);

        vm.prank(owner);
        s2.registerStream(address(batch), address(usdc), USDC_DURATION);
        _unpause();
        assertEq(batch.streamedPotUSDC(), 20e6);
        assertEq(batch.potSteps(), 2, "no import at the unpause");
        assertLe(batch.streamedPotUSDC(), batch.availablePotUSDC(), "metered <= raw");
    }

    function test_Paused_rescueERC20_spendsUnmeteredFirst() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        _pause();
        vm.warp(block.timestamp + 30_000);
        _donate(1e6); // 30 paused-period USDC land unmetered
        assertEq(usdc.balanceOf(address(batch)), 50e6);

        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), refundee, 30e6);
        assertEq(batch.streamedPotUSDC(), 20e6, "unmetered paused-period USDC rescued first");
        assertEq(batch.potSteps(), 2);

        vm.prank(owner);
        batch.rescueERC20(IERC20(address(usdc)), refundee, 10e6);
        assertEq(batch.streamedPotUSDC(), 10e6, "then the metered pot");
        assertLe(batch.streamedPotUSDC(), batch.availablePotUSDC(), "metered <= raw");
        _unpause();
        assertEq(batch.potSteps(), 1);
    }

    function test_Paused_setDiscountToken_resetAndRestore_keepsAccounting() public {
        _donate(D);
        vm.warp(block.timestamp + 20_000);
        _pause();
        vm.warp(block.timestamp + 30_000);

        vm.startPrank(owner);
        batch.setDiscountToken(address(0));
        assertEq(batch.streamedPotUSDC(), 0);
        batch.setDiscountToken(address(usdc));
        vm.stopPrank();
        assertEq(batch.streamedPotUSDC(), 0, "reset metered pot");
        assertEq(batch.potSteps(), 0);

        vm.warp(block.timestamp + 10_000);
        _unpause();
        assertEq(batch.streamedPotUSDC(), 0, "nothing imported at the unpause");
        assertEq(batch.potSteps(), 0);
        batch.sweepUnmetered();
        vm.warp(block.timestamp + 2 * USDC_DURATION);
        assertEq(batch.potSteps(), 86, "every USDC comes back through the stream");
    }
}
