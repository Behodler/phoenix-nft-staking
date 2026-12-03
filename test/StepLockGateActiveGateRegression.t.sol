// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// =============================================================================
//  Story 039 — permanent regression for audit run 29 M-01 (`pns29m1`, F-03 `pns29f3`).
//
//  Ported from the audit PoC `test/PoC_Run29_M01_StaleGateBurn.t.sol` with the exploit assertions
//  FLIPPED. Before story 039 `StepLockGate.lock()` never checked that the minter consults the gate.
//  After the documented minter-side unset (`setLockGate(address(0))`) or a repoint to a new gate,
//  the old gate stayed enabled and kept burning holders' NFTs for reservations nobody enforced:
//  the next public batch took every reserved step and the holder's claim reverted
//  `BatchMint__NoDiscountAvailable`. `lock()` and `enable()` now revert
//  `StepLock__NotActiveGate(active)` unless `minter.lockGate() == address(this)`.
//
//  Fixture: `StepLockGateIntegrationFixture` (real gate, real lockable minter, real
//  `NudgeStreamerV2`, burnable NFTMinterV2 mock). P0 = 10 USDS per step, protocol NFT 5 USDC
//  (indices 1..3), maxReservedSteps = 10. The pot streams in through `NudgeStreamerV2.collectNudge`
//  (10-day USDC stream, so one step per day).
// =============================================================================

import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {IStepLockMinter} from "../src/interfaces/IStepLockMinter.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";

/// @title M-01 regression: a gate the minter does not consult can no longer burn NFTs
contract StepLockGateActiveGateRegressionTest is StepLockGateIntegrationFixture {
    event Locked(address indexed holder, uint256[] ids, uint256[] amounts, uint256 reserved, uint256 potSteps);

    uint256 internal constant R = 3; // steps the holder tries to reserve (3 index-1 NFTs)
    uint256 internal constant LOCK_INDEX = 1;

    // ---------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------

    /// @dev Stream 10 steps of USDC (plus the bonus basket) through the V2 streamer and warp
    ///      `days_` days in, so the pot holds `days_` whole steps. Renamed from the PoC's
    ///      `_streamPot(uint256 days_)`, which collides with the fixture's `_streamPot(usdcAmount)`.
    function _streamPartial(uint256 days_) internal {
        _donate(address(usdc), 10 * P0_USDC);
        _donate(address(phUSD), 300e18); // bonus streams over 30 days
        _donate(address(kendu), 600e18);
        vm.warp(block.timestamp + days_ * 1 days + 1 hours); // stream floor-rounds; +1h clears it
    }

    function _deployGate2() internal returns (StepLockGate gate2) {
        uint256[] memory accepted = new uint256[](3);
        accepted[0] = 1;
        accepted[1] = 2;
        accepted[2] = 3;
        gate2 = new StepLockGate(
            owner,
            IStepLockMinter(address(batch)),
            INFTMinterV2(address(burnable)),
            IERC1155(address(nft)),
            accepted,
            10,
            10,
            1
        );
        burnable.setAuthorizedBurner(address(gate2), true);
    }

    function _assertNoLock(StepLockGate g, string memory label) internal view {
        (address h, uint256 reserved, bool live) = g.lockInfo();
        assertEq(h, address(0), label);
        assertEq(reserved, 0, label);
        assertFalse(live, label);
    }

    // ---------------------------------------------------------------------
    // Variant 1: minter-side unset (setLockGate(0)), gate left enabled
    // ---------------------------------------------------------------------

    function test_M01_unsetGate_lockRevertsNotActiveGate_nothingBurned() public {
        vm.prank(owner);
        batch.setLockGate(address(0));
        assertEq(address(batch.lockGate()), address(0));
        assertTrue(gate.enabled(), "old gate still enabled");
        assertFalse(gate.paused(), "old gate not paused");

        _streamPartial(2);
        assertEq(batch.potSteps(), 2, "pot = 2 whole steps at lock time");

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        nft.safeTransferFrom(holder, address(gate), LOCK_INDEX, R, "");

        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10, "nothing burned");
        _assertNoLock(gate, "lockInfo shows no holder");
    }

    // ---------------------------------------------------------------------
    // Variant 2: repoint the minter to a fresh gate, old gate left enabled
    // ---------------------------------------------------------------------

    function test_M01_repointGate_lockOnOldGateRevertsNotActiveGate_nothingBurned() public {
        StepLockGate gate2 = _deployGate2();
        vm.startPrank(owner);
        batch.setLockGate(address(gate2));
        gate2.enable();
        vm.stopPrank();
        assertEq(address(batch.lockGate()), address(gate2));
        assertTrue(gate.enabled(), "old gate still enabled");

        _streamPartial(2);

        // A stale UI / cached address locks on the OLD gate: refused.
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(gate2)));
        nft.safeTransferFrom(holder, address(gate), LOCK_INDEX, R, "");

        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10, "nothing burned");
        _assertNoLock(gate, "old gate records no lock");
        _assertNoLock(gate2, "new gate records no lock");

        // The active gate still works.
        vm.prank(holder);
        nft.safeTransferFrom(holder, address(gate2), LOCK_INDEX, R, "");
        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10 - R, "active gate takes R (1 burned, R - 1 escrowed)");
        (address h2, uint256 reserved2, bool live2) = gate2.lockInfo();
        assertEq(h2, holder);
        assertEq(reserved2, R);
        assertTrue(live2);
    }

    // ---------------------------------------------------------------------
    // Control: identical sequence with the gate wired -> holder claims, third party refused
    // ---------------------------------------------------------------------

    function test_M01_control_wiredGate_thirdPartyRefused_holderClaims() public {
        _streamPartial(2);
        assertEq(batch.potSteps(), 2, "pot = 2 whole steps at lock time");
        vm.expectEmit(address(gate));
        emit Locked(holder, _one(LOCK_INDEX), _one(R), R, 2);
        vm.prank(holder);
        nft.safeTransferFrom(holder, address(gate), LOCK_INDEX, R, "");
        assertEq(
            nft.balanceOf(holder, LOCK_INDEX),
            10 - R,
            "the lock took R protocol NFTs (story 043: 1 burned, R - 1 escrowed)"
        );

        vm.warp(block.timestamp + 1 days);
        assertEq(batch.potSteps(), R, "pot reached exactly the reserved R steps");
        assertTrue(_previewFor(other).lockedOut, "third party locked out");
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, holder, R));
        batch.batchMint(R, 0, other, type(uint256).max, _bonusTokens(), _zeros());

        (, uint256 free,) = _batchAs(holder);
        assertEq(free, R, "with the gate wired, the holder claims all R reserved steps");
        _assertNoLock(gate, "claim ended the lock");
        assertEq(_burnedOf(LOCK_INDEX), R, "story 043: a full claim burns all R");
    }

    // ---------------------------------------------------------------------
    // Disable before unset: NotEnabled still takes precedence
    // ---------------------------------------------------------------------

    function test_M01_safeConfig_disableBeforeUnset_lockRefusedNotEnabled() public {
        vm.startPrank(owner);
        gate.disable();
        batch.setLockGate(address(0));
        vm.stopPrank();
        _streamPartial(2);
        vm.prank(holder);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        nft.safeTransferFrom(holder, address(gate), LOCK_INDEX, R, "");
        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10, "nothing burned");
    }

    // ---------------------------------------------------------------------
    // enable() on a fresh, unwired gate reverts
    // ---------------------------------------------------------------------

    function test_M01_enableFreshUnwiredGate_reverts() public {
        StepLockGate gate2 = _deployGate2();
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(gate)));
        gate2.enable();
        assertFalse(gate2.enabled(), "unwired gate stays disabled");

        vm.prank(holder);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        nft.safeTransferFrom(holder, address(gate2), LOCK_INDEX, R, "");
        assertEq(nft.balanceOf(holder, LOCK_INDEX), 10, "nothing burned");
    }
}
