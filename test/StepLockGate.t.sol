// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPausable} from "pauser/interfaces/IPausable.sol";
import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";

import {StepLockGate} from "../src/StepLockGate.sol";
import {IStepLockGate} from "../src/interfaces/IStepLockGate.sol";
import {IStepLockMinter} from "../src/interfaces/IStepLockMinter.sol";
import {MockNFTMinterV2Burnable} from "./mocks/MockNFTMinterV2Burnable.sol";
import {MockStepLockMinter} from "./mocks/MockStepLockMinter.sol";
import {MockERC1155} from "./mocks/MockERC1155.sol";

/// @title StepLockGate — unit tests (story 037)
///
/// Design source: phase-2-staging `docs/NudgeLock/step-lock-plan.md` (master @ 2065774) §3.1, §3.3,
/// §5, §6. The minter is a settable mock (`potSteps`, `maxFreePerBatch`, `dispatcherIndex`,
/// `lockGate` — wired to `gate` in `setUp`, story 039); the
/// NFTMinterV2 is a burnable mock mirroring the real burner gate (no approval, no pause check).
/// Integration with the real lockable minter lives in `StepLockGateIntegration.t.sol`.
contract StepLockGateTest is Test {
    event Locked(address indexed holder, uint256 indexed index, uint256 steps, uint256 reserved, uint256 potSteps);
    event LockExtended(
        address indexed holder, uint256 indexed index, uint256 steps, uint256 reserved, uint256 potSteps
    );
    event LockClaimed(address indexed holder, uint256 reserved, uint256 potSteps);
    event LockLapsed(address indexed holder, uint256 reserved, uint256 potSteps);
    event LockCleared(address indexed holder, uint256 reserved);
    event Enabled(uint256 minPrice, uint256 maxPrice, uint256 stepPrice);
    event Disabled();
    event AcceptedIndexSet(uint256 indexed index, bool accepted);
    event MaxReservedStepsSet(uint256 previous, uint256 current);
    event MaxPriceSpreadBpsSet(uint256 previous, uint256 current);
    event PauserChanged(address indexed previousPauser, address indexed newPauser);

    StepLockGate internal gate;
    MockStepLockMinter internal batch;
    MockNFTMinterV2Burnable internal nftMinter;
    MockERC1155 internal nft;

    address internal owner = makeAddr("owner");
    address internal pauser = makeAddr("pauser");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    uint256 internal constant STEP_INDEX = 4;
    uint256 internal constant WBTC_INDEX = 5;
    uint256 internal constant MAX_FREE = 50;
    uint256 internal constant MAX_RESERVED = 10;
    uint256 internal constant SPREAD_BPS = 10;

    // D8 realistic numbers: protocol NFTs in USDC (6 dp), step in USDS (18 dp).
    uint256 internal constant EYE_PRICE = 10.957e6;
    uint256 internal constant SCX_PRICE = 10.716e6;
    uint256 internal constant FLX_PRICE = 10.036e6;
    uint256 internal constant STEP_PRICE = 18.6e18;

    function setUp() public virtual {
        nft = new MockERC1155();
        nftMinter = new MockNFTMinterV2Burnable();
        nftMinter.setStakedToken(nft);
        nftMinter.setConfig(1, EYE_PRICE, 2);
        nftMinter.setConfig(2, EYE_PRICE, 2);
        nftMinter.setConfig(3, EYE_PRICE, 2);
        nftMinter.setConfig(STEP_INDEX, STEP_PRICE, 1);
        nftMinter.setConfig(WBTC_INDEX, EYE_PRICE, 2);

        batch = new MockStepLockMinter(MAX_FREE, STEP_INDEX);
        gate = _deploy(_indices123(), MAX_RESERVED, SPREAD_BPS);
        nftMinter.setAuthorizedBurner(address(gate), true);
        // Story 039: the minter must consult this gate for `enable()` / `lock()` to pass.
        batch.setLockGate(address(gate));

        vm.prank(owner);
        gate.setPauser(pauser);

        for (uint256 id = 1; id <= WBTC_INDEX; ++id) {
            nft.mint(alice, id, 20);
            nft.mint(bob, id, 20);
            nft.mint(carol, id, 20);
        }
    }

    // =====================================================================
    // helpers
    // =====================================================================

    function _indices123() internal pure returns (uint256[] memory a) {
        a = new uint256[](3);
        a[0] = 1;
        a[1] = 2;
        a[2] = 3;
    }

    function _deploy(uint256[] memory indices, uint256 maxReserved, uint256 spread) internal returns (StepLockGate g) {
        g = new StepLockGate(
            owner, IStepLockMinter(address(batch)), INFTMinterV2(address(nftMinter)), indices, maxReserved, spread
        );
    }

    function _enable() internal {
        vm.prank(owner);
        gate.enable();
    }

    function _lock(address who, uint256 index, uint256 steps) internal {
        vm.prank(who);
        gate.lock(index, steps);
    }

    function _authorize(address who, uint256 potSteps) internal returns (uint256 cap) {
        vm.prank(address(batch));
        cap = gate.authorize(who, potSteps);
    }

    function _lockState() internal view returns (address holder, uint256 reserved) {
        (holder, reserved,) = gate.lockInfo();
    }

    function _balances(address who) internal view returns (uint256[6] memory b) {
        for (uint256 id = 0; id <= WBTC_INDEX; ++id) {
            b[id] = nft.balanceOf(who, id);
        }
    }

    function _assertBalancesEq(uint256[6] memory a, uint256[6] memory b, string memory label) internal pure {
        for (uint256 id = 0; id <= WBTC_INDEX; ++id) {
            assertEq(a[id], b[id], label);
        }
    }

    // =====================================================================
    // 1. Constructor
    // =====================================================================

    function test_Constructor_storesImmutablesAndParameters() public view {
        assertEq(address(gate.minter()), address(batch));
        assertEq(address(gate.nftMinter()), address(nftMinter));
        assertEq(gate.owner(), owner);
        assertEq(gate.maxReservedSteps(), MAX_RESERVED);
        assertEq(gate.maxPriceSpreadBps(), SPREAD_BPS);
        assertEq(gate.NFTS_PER_STEP(), 1);
        assertFalse(gate.enabled(), "disabled at deploy");
        assertFalse(gate.publicBatchRequired());
        assertTrue(gate.acceptedIndex(1));
        assertTrue(gate.acceptedIndex(2));
        assertTrue(gate.acceptedIndex(3));
        assertFalse(gate.acceptedIndex(STEP_INDEX));
        assertFalse(gate.acceptedIndex(WBTC_INDEX));
        uint256[] memory a = gate.acceptedIndices();
        assertEq(a.length, 3);
        assertEq(a[0], 1);
        assertEq(a[1], 2);
        assertEq(a[2], 3);
        (address holder, uint256 reserved, bool live) = gate.lockInfo();
        assertEq(holder, address(0));
        assertEq(reserved, 0);
        assertFalse(live);
    }

    function test_Constructor_revertsOnZeroAddresses() public {
        uint256[] memory idx = _indices123();
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        new StepLockGate(owner, IStepLockMinter(address(0)), INFTMinterV2(address(nftMinter)), idx, 10, 10);
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        new StepLockGate(owner, IStepLockMinter(address(batch)), INFTMinterV2(address(0)), idx, 10, 10);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new StepLockGate(address(0), IStepLockMinter(address(batch)), INFTMinterV2(address(nftMinter)), idx, 10, 10);
    }

    function test_Constructor_maxReservedAtOrAboveMaxFree_reverts() public {
        uint256[] memory idx = _indices123();
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, MAX_FREE, MAX_FREE)
        );
        _deploy(idx, MAX_FREE, SPREAD_BPS);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, MAX_FREE + 1, MAX_FREE)
        );
        _deploy(idx, MAX_FREE + 1, SPREAD_BPS);
        // Just below is accepted.
        StepLockGate g = _deploy(idx, MAX_FREE - 1, SPREAD_BPS);
        assertEq(g.maxReservedSteps(), MAX_FREE - 1);
    }

    function test_Constructor_rejectsIndexZeroAndStepIndex() public {
        uint256[] memory idx = new uint256[](2);
        idx[0] = 1;
        idx[1] = 0;
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, 0));
        _deploy(idx, MAX_RESERVED, SPREAD_BPS);
        idx[1] = STEP_INDEX;
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, STEP_INDEX));
        _deploy(idx, MAX_RESERVED, SPREAD_BPS);
    }

    function test_Constructor_duplicateIndexListedOnce() public {
        uint256[] memory idx = new uint256[](3);
        idx[0] = 1;
        idx[1] = 1;
        idx[2] = 2;
        StepLockGate g = _deploy(idx, MAX_RESERVED, SPREAD_BPS);
        assertEq(g.acceptedIndices().length, 2);
    }

    // =====================================================================
    // 2. lock — preconditions
    // =====================================================================

    function test_Lock_revertsWhileDisabled() public {
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        gate.lock(1, 1);
    }

    function test_Lock_revertsWhilePaused() public {
        _enable();
        vm.prank(pauser);
        gate.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        gate.lock(1, 1);
        vm.prank(pauser);
        gate.unpause();
        _lock(alice, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    function test_Lock_revertsForZeroSteps() public {
        _enable();
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__ZeroSteps.selector);
        gate.lock(1, 0);
    }

    function test_Lock_revertsForNonAcceptedIndices() public {
        _enable();
        uint256[4] memory bad = [uint256(0), STEP_INDEX, WBTC_INDEX, 6];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__IndexNotAccepted.selector, bad[i]));
            gate.lock(bad[i], 1);
        }
    }

    // =====================================================================
    // 3. lock — burns only from msg.sender
    // =====================================================================

    function test_Lock_burnsExactlyStepsOfIndexFromCallerOnly() public {
        _enable();
        uint256[6] memory aliceBefore = _balances(alice);
        uint256[6] memory bobBefore = _balances(bob);
        uint256[6] memory carolBefore = _balances(carol);

        _lock(alice, 2, 3);

        uint256[6] memory aliceAfter = _balances(alice);
        for (uint256 id = 0; id <= WBTC_INDEX; ++id) {
            uint256 expected = id == 2 ? aliceBefore[id] - 3 : aliceBefore[id];
            assertEq(aliceAfter[id], expected, "caller: only index 2 burned, by `steps`");
        }
        _assertBalancesEq(_balances(bob), bobBefore, "third party untouched");
        _assertBalancesEq(_balances(carol), carolBefore, "third party untouched");
        assertEq(nftMinter.burnCallCount(), 1);

        // Extension by the holder: burns from the holder only again.
        _lock(alice, 3, 2);
        assertEq(nft.balanceOf(alice, 3), aliceBefore[3] - 2);
        _assertBalancesEq(_balances(bob), bobBefore, "third party untouched after extension");
        _assertBalancesEq(_balances(carol), carolBefore, "third party untouched after extension");
    }

    function test_Lock_callerWithoutBalanceReverts_nobodyElseBurned() public {
        _enable();
        address broke = makeAddr("broke");
        uint256[6] memory aliceBefore = _balances(alice);
        vm.prank(broke);
        vm.expectRevert(bytes("MockERC1155: burn exceeds balance"));
        gate.lock(1, 1);
        _assertBalancesEq(_balances(alice), aliceBefore, "no one else's NFT burned");
        (address holder,) = _lockState();
        assertEq(holder, address(0), "failed lock leaves no lock");

        // Partial balance: asking for more than held reverts too.
        nft.mint(broke, 1, 1);
        vm.prank(broke);
        vm.expectRevert(bytes("MockERC1155: burn exceeds balance"));
        gate.lock(1, 2);
    }

    function test_Lock_hasNoHolderParameter() public pure {
        // The ABI shape is the guarantee: `lock(uint256 index, uint256 steps)` only.
        assertEq(StepLockGate.lock.selector, bytes4(keccak256("lock(uint256,uint256)")));
    }

    // =====================================================================
    // 4. lock — live-lock extension and lock-out
    // =====================================================================

    function test_Lock_newLockEmitsAndRecords() public {
        _enable();
        batch.setPotSteps(1);
        vm.expectEmit(address(gate));
        emit Locked(alice, 1, 2, 2, 1);
        _lock(alice, 1, 2);
        (address holder, uint256 reserved, bool live) = gate.lockInfo();
        assertEq(holder, alice);
        assertEq(reserved, 2);
        assertTrue(live);
    }

    function test_Lock_holderExtends_thresholdMoves() public {
        _enable();
        _lock(alice, 1, 2);
        // Pot at 3 would lapse a 2-step lock; extend first.
        batch.setPotSteps(2);
        vm.expectEmit(address(gate));
        emit LockExtended(alice, 2, 3, 5, 2);
        _lock(alice, 2, 3);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 5);

        // Old threshold (3) no longer lapses it; new one (6) does.
        (, bool lockedOut) = gate.previewCap(bob, 3);
        assertTrue(lockedOut, "3 <= 5: still live");
        (, lockedOut) = gate.previewCap(bob, 5);
        assertTrue(lockedOut, "5 <= 5: still live");
        uint256 cap;
        (cap, lockedOut) = gate.previewCap(bob, 6);
        assertFalse(lockedOut, "6 = reserved + 1: lapsed");
        assertEq(cap, type(uint256).max);
    }

    function test_Lock_nonHolderRevertsLockedDuringLiveLock() public {
        _enable();
        _lock(alice, 1, 3);
        uint256[6] memory bobBefore = _balances(bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 3));
        gate.lock(1, 1);
        _assertBalancesEq(_balances(bob), bobBefore, "refused caller burns nothing");
    }

    // =====================================================================
    // 5. Reservation caps
    // =====================================================================

    function test_Lock_beyondMaxReserved_reverts_newAndExtension() public {
        _enable();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, MAX_RESERVED + 1, MAX_RESERVED)
        );
        gate.lock(1, MAX_RESERVED + 1);

        _lock(alice, 1, MAX_RESERVED - 1);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, MAX_RESERVED + 1, MAX_RESERVED)
        );
        gate.lock(1, 2);
        _lock(alice, 1, 1); // exactly at the cap
        (, uint256 reserved) = _lockState();
        assertEq(reserved, MAX_RESERVED);
    }

    function test_Lock_reservationAtOrAboveMaxFree_refused() public {
        _enable();
        // maxFreePerBatch read LIVE: the minter's cap is lowered below the gate's maxReservedSteps.
        batch.setMaxFreePerBatch(4);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, 4, 4));
        gate.lock(1, 4);
        _lock(alice, 1, 3);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, 5, 4));
        gate.lock(1, 2);
    }

    function test_SetMaxReservedSteps_belowLiveLock_keepsReserved_blocksExtension() public {
        _enable();
        _lock(alice, 1, 8);
        vm.prank(owner);
        gate.setMaxReservedSteps(5);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 8, "existing reservation kept");
        (uint256 cap,) = gate.previewCap(alice, 8);
        assertEq(cap, 8);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, 9, 5));
        gate.lock(1, 1);
    }

    function test_SetMaxReservedSteps_atOrAboveMaxFree_reverts() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, MAX_FREE, MAX_FREE)
        );
        gate.setMaxReservedSteps(MAX_FREE);
        vm.prank(owner);
        gate.setMaxReservedSteps(MAX_FREE - 1);
        assertEq(gate.maxReservedSteps(), MAX_FREE - 1);
    }

    // =====================================================================
    // 6. Lapse
    // =====================================================================

    function test_Lapse_usesUncappedStepCount() public {
        _enable();
        _lock(alice, 1, 5);
        // The pot far exceeds maxFreePerBatch (50): a capped count would never pass 50, but the
        // lapse test sees 60 > 5 and lapses.
        batch.setPotSteps(60);
        (,, bool live) = gate.lockInfo();
        assertFalse(live, "lapsed at uncapped 60");
        (uint256 cap, bool lockedOut) = gate.previewCap(bob, 60);
        assertFalse(lockedOut);
        assertEq(cap, type(uint256).max);

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 5, 60);
        assertEq(_authorize(bob, 60), type(uint256).max);
        (address holder,) = _lockState();
        assertEq(holder, address(0), "lapsed lock ended by the public batch");
    }

    function test_Lapse_boundary_reservedLive_reservedPlusOneLapsed() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(3);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "potSteps == reserved: live");
        batch.setPotSteps(4);
        (,, live) = gate.lockInfo();
        assertFalse(live, "potSteps == reserved + 1: lapsed");
    }

    function test_Lock_bornLapsed_revertsWouldBeLapsed() public {
        _enable();
        batch.setPotSteps(4);
        uint256[6] memory before = _balances(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 4, 3));
        gate.lock(1, 3);
        _assertBalancesEq(_balances(alice), before, "nothing burned");
        // Reserving exactly the pot is live and allowed.
        _lock(alice, 1, 4);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 4);
    }

    // =====================================================================
    // 7. authorize
    // =====================================================================

    function test_Authorize_onlyMinter() public {
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotMinter.selector);
        gate.authorize(alice, 0);
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NotMinter.selector);
        gate.authorize(owner, 0);
    }

    function test_Authorize_holder_returnsReserved_endsLock_setsFlag() public {
        _enable();
        _lock(alice, 1, 4);
        vm.expectEmit(address(gate));
        emit LockClaimed(alice, 4, 2);
        assertEq(_authorize(alice, 2), 4);
        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, address(0));
        assertEq(reserved, 0);
        assertTrue(gate.publicBatchRequired());
    }

    function test_Authorize_nonHolderDuringLiveLock_revertsLocked() public {
        _enable();
        _lock(alice, 1, 4);
        vm.prank(address(batch));
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 4));
        gate.authorize(bob, 4);
    }

    function test_Authorize_noLock_returnsMax_clearsFlag() public {
        assertEq(_authorize(bob, 0), type(uint256).max);
        _enable();
        _lock(alice, 1, 2);
        _authorize(alice, 1); // claim: flag set
        assertTrue(gate.publicBatchRequired());
        assertEq(_authorize(bob, 1), type(uint256).max);
        assertFalse(gate.publicBatchRequired(), "public batch clears the flag");
    }

    function test_Authorize_formerHolderAtLapse_isPublicBatch() public {
        // Concern D2: once lapsed the lock is not live, so the former holder's own batch is public.
        _enable();
        _lock(alice, 1, 2);
        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 2, 3);
        assertEq(_authorize(alice, 3), type(uint256).max);
        assertFalse(gate.publicBatchRequired());
        (address holder,) = _lockState();
        assertEq(holder, address(0));
    }

    function test_Authorize_worksWhilePausedAndDisabled() public {
        _enable();
        _lock(alice, 1, 3);
        vm.prank(pauser);
        gate.pause();
        vm.prank(owner);
        gate.disable();

        vm.prank(address(batch));
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 3));
        gate.authorize(bob, 1);
        assertEq(_authorize(alice, 1), 3, "holder still claims while paused + disabled");
        assertEq(_authorize(bob, 1), type(uint256).max, "public still batches while paused + disabled");
    }

    // =====================================================================
    // 8. previewCap
    // =====================================================================

    function test_PreviewCap_matchesAuthorize_noStateChange() public {
        _enable();
        (uint256 cap, bool lockedOut) = gate.previewCap(bob, 0);
        assertEq(cap, type(uint256).max);
        assertFalse(lockedOut);

        _lock(alice, 1, 3);
        (cap, lockedOut) = gate.previewCap(bob, 2);
        assertEq(cap, 0);
        assertTrue(lockedOut);
        (cap, lockedOut) = gate.previewCap(alice, 2);
        assertEq(cap, 3);
        assertFalse(lockedOut);
        (cap, lockedOut) = gate.previewCap(bob, 4);
        assertEq(cap, type(uint256).max, "lapsed: public");
        assertFalse(lockedOut);
        (cap, lockedOut) = gate.previewCap(alice, 4);
        assertEq(cap, type(uint256).max, "lapsed: former holder is public too");
        assertFalse(lockedOut);

        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, alice, "preview changes nothing");
        assertEq(reserved, 3);
        assertFalse(gate.publicBatchRequired());

        // And agrees with authorize for the holder.
        (cap,) = gate.previewCap(alice, 2);
        assertEq(_authorize(alice, 2), cap);
    }

    // =====================================================================
    // 9. Gap rule (D2)
    // =====================================================================

    function test_GapRule_noNewLockAfterClaim_untilPublicBatch() public {
        _enable();
        _lock(alice, 1, 2);
        _authorize(alice, 2); // A claims
        vm.prank(bob);
        vm.expectRevert(StepLockGate.StepLock__PublicBatchRequired.selector);
        gate.lock(1, 1);
        // A's own re-lock follows the same rule.
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__PublicBatchRequired.selector);
        gate.lock(1, 1);

        _authorize(carol, 0); // public batch
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_GapRule_lapsedUnendedLock_blocksUntilPublicBatchEndsIt() public {
        _enable();
        _lock(alice, 1, 2);
        batch.setPotSteps(3); // lapsed, still recorded
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__LockRecorded.selector, alice));
        gate.lock(1, 5);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__LockRecorded.selector, alice));
        gate.lock(1, 5);

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 2, 3);
        _authorize(carol, 3); // public batch ends it
        batch.setPotSteps(0);
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    // =====================================================================
    // 10. clearLock
    // =====================================================================

    function test_ClearLock_ownerOnly_endsLiveLock_setsFlag_revertsWithNoLock() public {
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NoLock.selector);
        gate.clearLock();

        _enable();
        _lock(alice, 1, 3);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.clearLock();

        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3);
        vm.prank(owner);
        gate.clearLock();
        (address holder,) = _lockState();
        assertEq(holder, address(0));
        assertTrue(gate.publicBatchRequired(), "a public batch still separates two locks");
        assertEq(_authorize(bob, 1), type(uint256).max, "minter unblocked");
    }

    function test_ClearLock_endsLapsedLock() public {
        _enable();
        _lock(alice, 1, 1);
        batch.setPotSteps(5);
        vm.prank(owner);
        gate.clearLock();
        (address holder,) = _lockState();
        assertEq(holder, address(0));
    }

    // =====================================================================
    // 11. enable / disable (§6, D8)
    // =====================================================================

    function test_Enable_ownerOnly() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.enable();
    }

    function test_Enable_succeedsWithEqualisedPrices() public {
        vm.expectEmit(address(gate));
        emit Enabled(EYE_PRICE, EYE_PRICE, STEP_PRICE);
        _enable();
        assertTrue(gate.enabled());
    }

    function test_Enable_revertsOnLiveUnequalPrices() public {
        nftMinter.setConfig(2, SCX_PRICE, 2);
        nftMinter.setConfig(3, FLX_PRICE, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, FLX_PRICE, EYE_PRICE));
        gate.enable();
    }

    function test_Enable_spreadBoundary_exactlyTenBpsPasses_justAboveFails() public {
        uint256 lo = 10e6;
        uint256 hiOk = lo + (lo * SPREAD_BPS) / 10_000; // 10.010000
        nftMinter.setConfig(1, lo, 2);
        nftMinter.setConfig(2, hiOk, 2);
        nftMinter.setConfig(3, lo, 2);
        _enable();
        assertTrue(gate.enabled());

        vm.prank(owner);
        gate.disable();
        nftMinter.setConfig(2, hiOk + 1, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, lo, hiOk + 1));
        gate.enable();
    }

    function test_Enable_revertsWhenStepPriceNotAboveMaxScaled() public {
        nftMinter.setConfig(STEP_INDEX, 10e18, 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NoMargin.selector, 10e18, EYE_PRICE * 1e12));
        gate.enable();

        // Exactly equal is still no margin.
        nftMinter.setConfig(STEP_INDEX, EYE_PRICE * 1e12, 1);
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__NoMargin.selector, EYE_PRICE * 1e12, EYE_PRICE * 1e12)
        );
        gate.enable();

        nftMinter.setConfig(STEP_INDEX, EYE_PRICE * 1e12 + 1, 1);
        _enable();
        assertTrue(gate.enabled());
    }

    function test_Enable_stepPriceReadFromMinterDispatcherIndex() public {
        // Point the minter at index 6 (unpriced): no margin, even though index 4 is priced.
        batch.setDispatcherIndex(6);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NoMargin.selector, 0, EYE_PRICE * 1e12));
        gate.enable();
    }

    function test_Enable_revertsWithNoAcceptedIndices() public {
        StepLockGate g = _deploy(new uint256[](0), MAX_RESERVED, SPREAD_BPS);
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NoAcceptedIndices.selector);
        g.enable();

        vm.startPrank(owner);
        gate.setAcceptedIndex(1, false);
        gate.setAcceptedIndex(2, false);
        gate.setAcceptedIndex(3, false);
        vm.expectRevert(StepLockGate.StepLock__NoAcceptedIndices.selector);
        gate.enable();
        vm.stopPrank();
    }

    function test_Enable_zeroPricedIndex_reverts() public {
        nftMinter.setConfig(1, 0, 2);
        nftMinter.setConfig(2, 0, 2);
        nftMinter.setConfig(3, 0, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, 0, 0));
        gate.enable();
    }

    function test_Enable_ignoresNonAcceptedIndices() public {
        nftMinter.setConfig(WBTC_INDEX, 1, 1200); // wildly off, but index 5 is not a lock currency
        _enable();
        assertTrue(gate.enabled());
    }

    function test_DisableThenEnable_rechecks() public {
        _enable();
        vm.expectEmit(address(gate));
        emit Disabled();
        vm.prank(owner);
        gate.disable();
        assertFalse(gate.enabled());

        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        gate.lock(1, 1);

        // Prices drift apart: the re-enable is refused.
        nftMinter.setConfig(3, FLX_PRICE, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, FLX_PRICE, EYE_PRICE));
        gate.enable();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.disable();
    }

    function test_Enable_notCheckedOnLock() public {
        _enable();
        // Prices drift after launch: locks keep working (the check runs only at enable()).
        nftMinter.setConfig(3, FLX_PRICE, 2);
        nftMinter.setConfig(STEP_INDEX, 1, 1);
        _lock(alice, 3, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    // =====================================================================
    // 11b. Active-gate binding (story 039, audit run 29 M-01 `pns29m1`)
    // =====================================================================

    function test_Enable_unwiredGate_revertsNotActiveGateZero() public {
        batch.setLockGate(address(0));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        gate.enable();
        assertFalse(gate.enabled());
    }

    function test_Enable_repointedGate_revertsNotActiveGateOther() public {
        StepLockGate other = _deploy(_indices123(), MAX_RESERVED, SPREAD_BPS);
        batch.setLockGate(address(other));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(other)));
        gate.enable();
        assertFalse(gate.enabled());
    }

    function test_Lock_afterUnsetOrRepoint_revertsNotActiveGate_burnsNothing() public {
        _enable();
        uint256[6] memory before = _balances(alice);

        // Unset: the minter no longer consults any gate.
        batch.setLockGate(address(0));
        assertTrue(gate.enabled(), "gate left enabled");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        gate.lock(1, 3);
        _assertBalancesEq(_balances(alice), before, "unset: nothing burned");
        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, address(0), "unset: no lock recorded");
        assertEq(reserved, 0);

        // Repoint: the minter consults another gate.
        StepLockGate other = _deploy(_indices123(), MAX_RESERVED, SPREAD_BPS);
        batch.setLockGate(address(other));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(other)));
        gate.lock(1, 3);
        _assertBalancesEq(_balances(alice), before, "repoint: nothing burned");
        (holder, reserved) = _lockState();
        assertEq(holder, address(0), "repoint: no lock recorded");
        assertEq(reserved, 0);

        // Re-wired: locking works again.
        batch.setLockGate(address(gate));
        _lock(alice, 1, 3);
        (holder, reserved) = _lockState();
        assertEq(holder, alice);
        assertEq(reserved, 3);
    }

    function test_Disable_worksOnUnwiredGate() public {
        _enable();
        batch.setLockGate(address(0));
        vm.expectEmit(address(gate));
        emit Disabled();
        vm.prank(owner);
        gate.disable();
        assertFalse(gate.enabled());
    }

    function test_Lock_notEnabledTakesPrecedenceOverNotActiveGate() public {
        batch.setLockGate(address(0));
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        gate.lock(1, 1);

        // Also after enable → unset → disable.
        batch.setLockGate(address(gate));
        _enable();
        batch.setLockGate(address(0));
        vm.prank(owner);
        gate.disable();
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        gate.lock(1, 1);
    }

    // =====================================================================
    // 12. Setters, pause, IPausable
    // =====================================================================

    function test_Setters_ownerOnly() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.setAcceptedIndex(1, false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.setMaxReservedSteps(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.setMaxPriceSpreadBps(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.setPauser(alice);
        vm.stopPrank();
    }

    function test_Setters_emitOldNewEvents() public {
        vm.startPrank(owner);
        vm.expectEmit(address(gate));
        emit MaxReservedStepsSet(MAX_RESERVED, 7);
        gate.setMaxReservedSteps(7);
        assertEq(gate.maxReservedSteps(), 7);

        vm.expectEmit(address(gate));
        emit MaxPriceSpreadBpsSet(SPREAD_BPS, 25);
        gate.setMaxPriceSpreadBps(25);
        assertEq(gate.maxPriceSpreadBps(), 25);

        vm.expectEmit(address(gate));
        emit PauserChanged(pauser, bob);
        gate.setPauser(bob);
        assertEq(gate.pauser(), bob);

        vm.expectEmit(address(gate));
        emit AcceptedIndexSet(2, false);
        gate.setAcceptedIndex(2, false);
        assertFalse(gate.acceptedIndex(2));
        uint256[] memory a = gate.acceptedIndices();
        assertEq(a.length, 2);
        assertTrue((a[0] == 1 && a[1] == 3) || (a[0] == 3 && a[1] == 1));

        vm.expectEmit(address(gate));
        emit AcceptedIndexSet(6, true);
        gate.setAcceptedIndex(6, true);
        assertTrue(gate.acceptedIndex(6));
        assertEq(gate.acceptedIndices().length, 3);

        // Idempotent: re-accepting does not duplicate.
        gate.setAcceptedIndex(6, true);
        assertEq(gate.acceptedIndices().length, 3);
        vm.stopPrank();
    }

    function test_SetAcceptedIndex_rejectsZeroAndStepIndex() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, 0));
        gate.setAcceptedIndex(0, true);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, STEP_INDEX));
        gate.setAcceptedIndex(STEP_INDEX, true);
        vm.stopPrank();
    }

    function test_Setters_callableWhilePaused() public {
        vm.prank(pauser);
        gate.pause();
        vm.startPrank(owner);
        gate.setAcceptedIndex(1, false);
        gate.setMaxReservedSteps(3);
        gate.setMaxPriceSpreadBps(50);
        gate.setPauser(bob);
        vm.stopPrank();
        assertTrue(gate.paused());
    }

    function test_Pause_pauserOnly() public {
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NotPauser.selector);
        gate.pause();
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotPauser.selector);
        gate.unpause();

        vm.prank(pauser);
        gate.pause();
        assertTrue(gate.paused());
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotPauser.selector);
        gate.unpause();
        vm.prank(pauser);
        gate.unpause();
        assertFalse(gate.paused());
    }

    function test_IPausable_pauserGetter() public view {
        IPausable p = IPausable(address(gate));
        assertEq(p.pauser(), pauser);
    }

    function test_IStepLockGate_shape() public {
        IStepLockGate g = IStepLockGate(address(gate));
        (uint256 cap, bool lockedOut) = g.previewCap(alice, 0);
        assertEq(cap, type(uint256).max);
        assertFalse(lockedOut);
        vm.prank(address(batch));
        assertEq(g.authorize(alice, 0), type(uint256).max);
    }

    // =====================================================================
    // 13. Reentrancy
    // =====================================================================

    function test_Reentrancy_burnCannotReenterLock() public {
        _enable();
        nftMinter.setBurnCallback(address(gate), abi.encodeCall(StepLockGate.lock, (1, 1)));
        vm.prank(alice);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        gate.lock(1, 1);
        (address holder,) = _lockState();
        assertEq(holder, address(0), "whole lock rolled back");
    }

    function test_Reentrancy_burnCannotReenterAuthorize() public {
        // Even the minter address cannot slip an authorize in mid-lock.
        _enable();
        nftMinter.setBurnCallback(address(gate), abi.encodeCall(StepLockGate.authorize, (alice, 0)));
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotMinter.selector);
        gate.lock(1, 1);
    }

    // =====================================================================
    // 14. Story 041 (audit run 30 M-01 `pns30m1`): sweep + raw-pot admission backstop
    // =====================================================================

    function test_Lock_callsSweepUnmeteredExactlyOnce() public {
        _enable();
        assertEq(batch.sweepCalls(), 0);
        _lock(alice, 1, 2);
        assertEq(batch.sweepCalls(), 1, "one sweep per lock");
        _lock(alice, 1, 1); // extension sweeps too
        assertEq(batch.sweepCalls(), 2);
    }

    /// @dev `vm.expectCall` counts the call even inside a reverting frame, so a count of 0 proves
    ///      each early precondition reverts BEFORE the gate reaches the minter's sweep.
    function test_Lock_noSweepOnEarlyPreconditionRevert() public {
        // One count-0 expectation covers the whole test (Foundry allows one per call signature).
        vm.expectCall(address(batch), abi.encodeCall(MockStepLockMinter.sweepUnmetered, ()), 0);

        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        gate.lock(1, 1);

        _enable();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__IndexNotAccepted.selector, WBTC_INDEX));
        gate.lock(WBTC_INDEX, 1);

        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__ZeroSteps.selector);
        gate.lock(1, 0);

        batch.setLockGate(address(0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        gate.lock(1, 1);
    }

    function test_Lock_sweepCalledExactlyOnce_expectCall() public {
        _enable();
        vm.expectCall(address(batch), abi.encodeCall(MockStepLockMinter.sweepUnmetered, ()), 1);
        _lock(alice, 1, 1);
    }

    function test_Lock_rawBackstop_rawAboveReserved_revertsWouldBeLapsedRaw() public {
        _enable();
        batch.setPotSteps(1); // metered admits a 2-step lock...
        batch.setBatchPotSteps(3); // ...but the batch-sizing pot (raw, no streamer) holds 3 whole steps
        uint256[6] memory before = _balances(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 3, 2));
        gate.lock(1, 2);
        _assertBalancesEq(_balances(alice), before, "nothing burned");
        (address holder,) = _lockState();
        assertEq(holder, address(0));
    }

    function test_Lock_rawBackstop_rawEqualsReserved_admits() public {
        _enable();
        batch.setPotSteps(1);
        batch.setBatchPotSteps(3);
        _lock(alice, 1, 3);
        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, alice);
        assertEq(reserved, 3);
    }

    function test_Lock_rawBackstop_appliesToExtension() public {
        _enable();
        _lock(alice, 1, 1);
        batch.setBatchPotSteps(4); // metered still 0: the lock is live
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 4, 3));
        gate.lock(1, 2);
        _lock(alice, 1, 3); // reserved 4 == raw: admitted
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 4);
    }

    function test_Authorize_ignoresRawPot_lapseStaysMetered() public {
        _enable();
        _lock(alice, 1, 2);
        batch.setBatchPotSteps(40); // sizing figure far past reserved: irrelevant to lapse
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 2));
        _authorize(bob, 2); // metered 2 <= reserved: still live
        (,, bool live) = gate.lockInfo();
        assertTrue(live);
    }
}
