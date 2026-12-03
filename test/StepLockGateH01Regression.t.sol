// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// =============================================================================
//  Story 038 — permanent regression for audit run 29 H-01 (`pns29h1`, F-01 `pns29f1`).
//
//  Ported from the audit PoC `test/PoC_Run29_H01_ForcedLapse.t.sol`
//  (reports/29/pocs/H-01.diff) with the exploit assertions FLIPPED. Before story 038 the lock
//  gate decided lapse from the RAW discount-token pot, so a contract could donate USDC straight to
//  the minter and `batchMint` in one transaction, lapse a live lock and mint every step the holder
//  had reserved. Lapse is now decided on the METERED pot (`min(streamedPotUSDC, pot)`, fed by
//  `NudgeStreamerV2.totalStreamed`), so the same transaction reverts `StepLock__Locked`, the lock
//  survives, and the holder still claims all `R` steps.
//
//  Fixture: `StepLockGateIntegrationFixture` (real gate, real lockable minter, real
//  `NudgeStreamerV2`, burnable NFTMinterV2 mock) with plan D1 parameters: P0 = $18.60, protocol
//  NFT $10.96, maxReservedSteps R = 10. The ERC1155 is etched with `HookMockERC1155` so receiver
//  hooks fire on the contract attacker.
// =============================================================================

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";
import {HookMockERC1155} from "./mocks/HookMockERC1155.sol";

/// @notice Atomic attacker: donate USDC straight to the minter, then `batchMint`, in one call.
contract H01Attacker {
    function snipe(
        BatchNFTMinterNudgeDiscountLockable batch,
        IERC20 usdc,
        IERC20 usds,
        uint256 donation,
        address[] calldata bonusTokens,
        uint256[] calldata mins
    ) external returns (uint256 totalPaid, uint256 free, uint256 paid) {
        // 1. The donation bypasses the streamer's metering.
        usdc.transfer(address(batch), donation);
        usds.approve(address(batch), type(uint256).max);
        (uint256 total, uint256 paidCost) = _quote(batch);
        (, uint8 boost,,) = batch.previewBoost();
        // 3. The gate sees the METERED pot: still <= reserved, so this reverts `StepLock__Locked`.
        return batch.batchMint(total, boost, address(this), paidCost, bonusTokens, mins);
    }

    /// @dev 2. Quote the batch. When the lock-aware preview reports the caller locked out, fall
    ///      back to the lock-unaware `previewBatch` so the call reaches the gate (a zero total
    ///      would revert `ZeroCount` before it).
    function _quote(BatchNFTMinterNudgeDiscountLockable batch)
        internal
        view
        returns (uint256 total, uint256 paidCost)
    {
        bool lockedOut;
        (, total,, paidCost,,,, lockedOut) = batch.previewBatchFor(address(this));
        if (lockedOut) (, total,, paidCost,,,) = batch.previewBatch();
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

/// @title H-01 regression: a donation can no longer force a live step lock to lapse
contract StepLockGateH01RegressionTest is StepLockGateIntegrationFixture {
    // ---- plan D1 realistic parameters ----
    uint256 internal constant P0_REAL = 18.6e18; // $18.60 step price (USDS, 18 dp)
    uint256 internal constant P0_REAL_USDC = P0_REAL / CONV; // 18.60 USDC
    uint256 internal constant PROTOCOL_PRICE_REAL = 10.96e6; // $10.96 protocol NFT (USDC, 6 dp)
    uint256 internal constant R = 10; // maxReservedSteps
    uint256 internal constant LOCK_INDEX = 1;
    uint256 internal constant K_EARLY = 4; // early-strike pot (whole steps), k < R

    H01Attacker internal attacker;

    function setUp() public override {
        super.setUp();

        // Receiver-hook-firing ERC1155 so the attacker contract's onERC1155Received runs.
        vm.etch(address(nft), address(new HookMockERC1155()).code);

        // Realistic prices, then re-run enable() so the gate's own config checks pass on them.
        burnable.setConfig(IDX, P0_REAL, GROWTH_BPS);
        for (uint256 id = 1; id <= 3; ++id) {
            burnable.setConfig(id, PROTOCOL_PRICE_REAL, 2);
        }
        vm.startPrank(owner);
        gate.disable();
        gate.enable();
        vm.stopPrank();
        assertEq(gate.maxReservedSteps(), R, "plan maxReservedSteps");

        attacker = new H01Attacker();
        usds.mint(address(attacker), CALLER_USDS);
        usdc.mint(address(attacker), 10 * R * P0_REAL_USDC);

        // Holder locks R steps at an empty pot: transfers R protocol NFTs ($109.60; story 043: 1 burned, R - 1 escrowed).
        _lock(holder, LOCK_INDEX, R);

        // Pot + bonus streams arrive through the real streamer: 2R steps over 10 days
        // (R steps every 5 days), bonus streams over 30 days.
        _donate(address(usdc), 2 * R * P0_REAL_USDC);
        _donate(address(phUSD), 300e18);
        _donate(address(kendu), 600e18);
    }

    // ---------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------

    /// Warp to the block where the streamed pot first holds exactly R whole steps.
    function _warpToHolderClaimBlock() internal {
        vm.warp(block.timestamp + 5 days + 1 hours); // stream floor-rounds; +1h (~0.08 step) clears it
        assertEq(batch.potSteps(), R, "pot reached exactly the reserved R steps");
    }

    function _assertLockIntact() internal view {
        (address h, uint256 reserved, bool live) = gate.lockInfo();
        assertEq(h, holder, "lock still held by the holder");
        assertEq(reserved, R, "reservation unchanged");
        assertTrue(live, "lock still live");
    }

    function _snipeReverts(uint256 donation) internal {
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, R));
        attacker.snipe(batch, IERC20(address(usdc)), IERC20(address(usds)), donation, _bonusTokens(), _zeros());
    }

    function _holderClaimsR() internal {
        vm.expectEmit(address(gate));
        emit LockClaimed(holder, R, R, R, R - R);
        (, uint256 free, uint256 paid) = _batchAs(holder);
        assertEq(free, R, "holder claims all R reserved steps");
        assertEq(nft.balanceOf(recipient, IDX), free + paid);
        assertGt(phUSD.balanceOf(recipient), 0, "holder collects the phUSD bonus stream");
        assertGt(kendu.balanceOf(recipient), 0, "holder collects the Kendu bonus stream");
        (address h,,) = gate.lockInfo();
        assertEq(h, address(0), "lock ended by the claim");
        assertEq(gate.lockEndedAt(), block.timestamp, "claim starts the relock cooldown (story 046)");
    }

    // ---------------------------------------------------------------------
    // k = R: donate + batchMint in one tx no longer lapses the lock
    // ---------------------------------------------------------------------

    function test_H01_donationCannotForceLapse_atKEqualsR() public {
        _warpToHolderClaimBlock();
        _assertLockIntact();
        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10 - R, "holder transferred R protocol NFTs to the gate");

        Preview memory holderQuote = _previewFor(holder);
        assertEq(holderQuote.free, R, "holder's quote: all R reserved steps free");
        assertTrue(_previewFor(address(attacker)).lockedOut, "attacker locked out");

        // The donation that used to lift the pot to R + 1 whole steps.
        uint256 donation = (R + 1) * P0_REAL_USDC - holderQuote.potUSD / CONV;
        assertLe(donation, P0_REAL_USDC, "at most one step");

        uint256 atkUsdc = usdc.balanceOf(address(attacker));
        _snipeReverts(donation);
        assertEq(usdc.balanceOf(address(attacker)), atkUsdc, "atomic: the donation reverted too");
        assertEq(nft.balanceOf(address(attacker), IDX), 0, "attacker minted nothing");

        _assertLockIntact();
        assertEq(batch.potSteps(), R, "metered figure unchanged");
        _holderClaimsR();
    }

    // ---------------------------------------------------------------------
    // k = 4 < R: early strike also refused
    // ---------------------------------------------------------------------

    function test_H01_earlyStrike_kBelowR_refused() public {
        vm.warp(block.timestamp + 2 days + 1 hours); // 2 steps/day -> ~4.08 steps
        assertEq(batch.potSteps(), K_EARLY, "pot holds k = 4 whole steps");
        _assertLockIntact();

        Preview memory holderQuote = _previewFor(holder);
        uint256 donation = (R + 1) * P0_REAL_USDC - holderQuote.potUSD / CONV;
        assertGt(donation, (R - K_EARLY) * P0_REAL_USDC, "donation ~ (R + 1 - k) steps");

        _snipeReverts(donation);
        _assertLockIntact();
        assertEq(nft.balanceOf(address(attacker), IDX), 0, "attacker minted nothing");

        // The lock survives until the streamed pot reaches R; the holder then claims R.
        vm.warp(block.timestamp + 3 days);
        assertEq(batch.potSteps(), R);
        _holderClaimsR();
    }

    // ---------------------------------------------------------------------
    // Control: no donation
    // ---------------------------------------------------------------------

    function test_H01_control_noDonation_holderClaimsInFull() public {
        _warpToHolderClaimBlock();

        Preview memory pa = _previewFor(address(attacker));
        assertTrue(pa.lockedOut);
        vm.prank(address(attacker));
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, R));
        batch.batchMint(R + 1, 0, address(attacker), type(uint256).max, _bonusTokens(), _zeros());

        _holderClaimsR();
    }

    // ---------------------------------------------------------------------
    // Story 041 (`pns30m1`) INVERSION: a donation is swept into the stream; it funds the PUBLIC
    // over the stream window, not the holder's claim
    // ---------------------------------------------------------------------

    /// @dev Was (story 038): "a donation still funds batches: it goes to the holder (up to R) and
    ///      then the public". Under the sweep the holder's batch sweeps the donation into the
    ///      stream at entry and pays out of the metered pot only (k steps); the donation then
    ///      meters out to the public over the window.
    function test_H01_donationFundsBatches_holderThenPublic() public {
        vm.warp(block.timestamp + 2 days + 1 hours);
        assertEq(batch.potSteps(), K_EARLY);

        // A separate-tx direct transfer: (R + 1 - k) steps plus half a step of slack.
        uint256 donation = (R + 1 - K_EARLY) * P0_REAL_USDC + P0_REAL_USDC / 2;
        vm.prank(address(attacker));
        usdc.transfer(address(batch), donation);

        // Raw pot is now > R steps, metered pot still k: the lock stays live. Story 042: the
        // batch-sizing figure models the sweep and the metered sizing, so it is k too.
        assertGt(
            (batch.availablePotUSDC() + streamer.pendingStream(address(batch), address(usdc))) / P0_REAL_USDC,
            R,
            "raw pot exceeds the reservation"
        );
        assertEq(batch.batchPotSteps(), K_EARLY, "story 042: batches size from the metered pot");
        assertEq(batch.potSteps(), K_EARLY, "metered pot unchanged by the donation");
        (,,,,, uint256 potUSD,,) = batch.previewBatchFor(holder);
        assertEq(potUSD / P0_REAL, K_EARLY, "the holder's quote models the sweep: metered pot only");
        _assertLockIntact();

        // The attacker's (now non-atomic) public batch is still refused.
        _snipeReverts(0);

        // The holder's claim sweeps the donation into the stream and pays from the metered pot.
        (, uint256 buffer0,,) = streamer.streams(address(batch), address(usdc));
        uint256 pending0 = streamer.pendingStream(address(batch), address(usdc)); // settled first
        vm.expectEmit(address(gate));
        emit LockClaimed(holder, R, K_EARLY, K_EARLY, R - K_EARLY);
        (, uint256 free,) = _batchAs(holder);
        uint256 claimedAt = block.timestamp;
        assertEq(free, K_EARLY, "holder's batch: the metered k steps, no donated USDC");
        (, uint256 buffer1,,) = streamer.streams(address(batch), address(usdc));
        assertEq(buffer1, buffer0 - pending0 + donation, "the donation is in the stream buffer");
        assertLt(batch.availablePotUSDC(), P0_REAL_USDC, "no unmetered step left in the pot");

        // The donation (and the rest of the stream) meters out to the next public batch.
        vm.warp(block.timestamp + 1 days);
        Preview memory po = _previewFor(other);
        assertFalse(po.lockedOut, "no live lock after the claim");
        assertGe(po.free, 1, "the streamed donation funds a public batch");
        (, uint256 freeOther,) = _batchAs(other);
        assertEq(freeOther, po.free);
        // Story 046: the gap rule is gone; the claim's cooldown is still the one on record (a
        // public batch with no lock recorded neither starts nor clears it).
        assertEq(gate.relockAllowedAt(), claimedAt + gate.relockCooldownHours() * 1 hours, "cooldown from the claim");
    }
}
