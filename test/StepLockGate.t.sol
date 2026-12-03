// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPausable} from "pauser/interfaces/IPausable.sol";
import {INFTMinterV2} from "yield-claim-nft/interfaces/INFTMinterV2.sol";

import {StepLockGate} from "../src/StepLockGate.sol";
import {IStepLockGate} from "../src/interfaces/IStepLockGate.sol";
import {IStepLockMinter} from "../src/interfaces/IStepLockMinter.sol";
import {MockNFTMinterV2Burnable} from "./mocks/MockNFTMinterV2Burnable.sol";
import {MockStepLockMinter} from "./mocks/MockStepLockMinter.sol";
import {MockERC1155} from "./mocks/MockERC1155.sol";
import {HookMockERC1155} from "./mocks/HookMockERC1155.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @dev A holder contract whose receive hook can be switched to revert (withdraw isolation test).
contract RevertingReceiver {
    bool public reject;

    function setReject(bool r) external {
        reject = r;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external view returns (bytes4) {
        require(!reject, "RevertingReceiver: rejected");
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        require(!reject, "RevertingReceiver: rejected");
        return this.onERC1155BatchReceived.selector;
    }

    function lockVia(IERC1155 nft, address gate, uint256 id, uint256 amount) external {
        nft.safeTransferFrom(address(this), gate, id, amount, "");
    }

    function withdrawFrom(StepLockGate gate, uint256[] calldata ids) external {
        gate.withdraw(ids);
    }
}

/// @title StepLockGate — unit tests (story 037, rewritten for the escrow design by story 043)
///
/// Design source: phase-2-staging `docs/NudgeLock/step-lock-plan.md` §3.1, §3.3, §5, §6 and the
/// story-043 escrow design. The minter is a settable mock (`potSteps`, `batchPotSteps`,
/// `maxFreePerBatch`, `dispatcherIndex`, `lockGate`); NFTMinterV2 is a burnable mock mirroring the
/// real burner gate (no approval, no pause check); the ERC1155 is `MockERC1155` with receiver-revert
/// bubbling switched on so every refusal reports its own error. A lock is a transfer to the gate.
/// Integration with the real lockable minter lives in `StepLockGateIntegration.t.sol`.
contract StepLockGateTest is Test {
    event Locked(address indexed holder, uint256[] ids, uint256[] amounts, uint256 reserved, uint256 potSteps);
    event LockExtended(address indexed holder, uint256[] ids, uint256[] amounts, uint256 reserved, uint256 potSteps);
    event LockClaimed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 k, uint256 refunded);
    event LockLapsed(address indexed holder, uint256 reserved, uint256 potSteps, uint256 forfeited);
    event LockCleared(address indexed holder, uint256 reserved, uint256 refunded);
    event Settled(uint256 indexed id, uint256 amount);
    event BurnDeferred(uint256 indexed id, uint256 amount);
    event Withdrawn(address indexed holder, uint256[] ids, uint256[] amounts);
    event ERC20Rescued(address indexed token, address indexed to, uint256 amount);
    event Enabled(uint256 minPrice, uint256 maxPrice, uint256 stepPrice);
    event Disabled();
    event AcceptedIndexSet(uint256 indexed index, bool accepted);
    event MaxReservedStepsSet(uint256 previous, uint256 current);
    event MaxPriceSpreadBpsSet(uint256 previous, uint256 current);
    event PauserChanged(address indexed previousPauser, address indexed newPauser);
    event RelockCooldownSet(uint256 previous, uint256 current);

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
    /// @dev Story 046: the relock cooldown every fixture deploys with (the deploy default).
    uint256 internal constant RELOCK_HOURS = 1;

    // D8 realistic numbers: protocol NFTs in USDC (6 dp), step in USDS (18 dp).
    uint256 internal constant EYE_PRICE = 10.957e6;
    uint256 internal constant SCX_PRICE = 10.716e6;
    uint256 internal constant FLX_PRICE = 10.036e6;
    uint256 internal constant STEP_PRICE = 18.6e18;

    function setUp() public virtual {
        nft = new MockERC1155();
        nft.setBubbleReceiverReverts(true);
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
        // Story 039: the minter must consult this gate for `enable()` / a lock to pass.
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
            owner,
            IStepLockMinter(address(batch)),
            INFTMinterV2(address(nftMinter)),
            IERC1155(address(nft)),
            indices,
            maxReserved,
            spread,
            RELOCK_HOURS
        );
    }

    function _enable() internal {
        vm.prank(owner);
        gate.enable();
    }

    /// @dev Lock / extend by a single transfer from `who` (operator == from).
    function _lock(address who, uint256 index, uint256 steps) internal {
        vm.prank(who);
        nft.safeTransferFrom(who, address(gate), index, steps, "");
    }

    function _lockBatch(address who, uint256[] memory ids, uint256[] memory amounts) internal {
        vm.prank(who);
        nft.safeBatchTransferFrom(who, address(gate), ids, amounts, "");
    }

    function _arr(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _arr(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = a;
        r[1] = b;
    }

    function _arr(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory r) {
        r = new uint256[](3);
        r[0] = a;
        r[1] = b;
        r[2] = c;
    }

    function _authorize(address who, uint256 potSteps) internal returns (uint256 cap) {
        vm.prank(address(batch));
        cap = gate.authorize(who, potSteps);
    }

    /// @dev The holder's claim with the batch delivering `free` (pot figure = sizing figure = free).
    function _claim(address who, uint256 free) internal returns (uint256 cap) {
        _setPot(free);
        cap = _authorize(who, free);
    }

    /// @dev Set the metered and the batch-sizing pot figures together (streamer mode).
    function _setPot(uint256 steps) internal {
        batch.setPotSteps(steps);
        batch.setBatchPotSteps(steps);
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

    function _assertAccounting(string memory label) internal view {
        for (uint256 id = 0; id <= WBTC_INDEX; ++id) {
            (uint256 bal, uint256 acc) = gate.accounting(id);
            assertEq(bal, acc, label);
        }
    }

    function _escrowTotal() internal view returns (uint256 t) {
        (, uint256[] memory amounts) = gate.escrow();
        for (uint256 i; i < amounts.length; ++i) {
            t += amounts[i];
        }
    }

    function _burned(uint256 id) internal view returns (uint256) {
        // Every unit minted in setUp is 60 per id; burned = 60 - circulating.
        return 60 - nft.balanceOf(alice, id) - nft.balanceOf(bob, id) - nft.balanceOf(carol, id)
            - nft.balanceOf(address(gate), id);
    }

    function _burnedAll() internal view returns (uint256 t) {
        for (uint256 id = 1; id <= 3; ++id) {
            t += _burned(id);
        }
    }

    // =====================================================================
    // 1. Constructor
    // =====================================================================

    function test_Constructor_storesImmutablesAndParameters() public view {
        assertEq(address(gate.minter()), address(batch));
        assertEq(address(gate.nftMinter()), address(nftMinter));
        assertEq(address(gate.nftToken()), address(nft));
        assertEq(gate.owner(), owner);
        assertEq(gate.maxReservedSteps(), MAX_RESERVED);
        assertEq(gate.maxPriceSpreadBps(), SPREAD_BPS);
        assertEq(gate.NFTS_PER_STEP(), 1);
        assertFalse(gate.enabled(), "disabled at deploy");
        assertEq(gate.relockCooldownHours(), RELOCK_HOURS, "relock cooldown stored");
        assertEq(gate.lockEndedAt(), 0, "no lock has ended yet");
        assertEq(gate.relockAllowedAt(), 0, "relockAllowedAt is 0 before the first lock end");
        assertEq(gate.MIN_RELOCK_COOLDOWN_HOURS(), 1);
        assertEq(gate.MAX_RELOCK_COOLDOWN_HOURS(), 168);
        assertTrue(gate.acceptedIndex(1));
        assertTrue(gate.acceptedIndex(2));
        assertTrue(gate.acceptedIndex(3));
        assertFalse(gate.acceptedIndex(STEP_INDEX));
        assertFalse(gate.acceptedIndex(WBTC_INDEX));
        uint256[] memory a = gate.acceptedIndices();
        assertEq(a.length, 3);
        (address holder, uint256 reserved, bool live) = gate.lockInfo();
        assertEq(holder, address(0));
        assertEq(reserved, 0);
        assertFalse(live);
    }

    function test_Constructor_revertsOnZeroAddresses() public {
        uint256[] memory idx = _indices123();
        IERC1155 t = IERC1155(address(nft));
        INFTMinterV2 m = INFTMinterV2(address(nftMinter));
        IStepLockMinter b = IStepLockMinter(address(batch));
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        new StepLockGate(owner, IStepLockMinter(address(0)), m, t, idx, 10, 10, 1);
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        new StepLockGate(owner, b, INFTMinterV2(address(0)), t, idx, 10, 10, 1);
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        new StepLockGate(owner, b, m, IERC1155(address(0)), idx, 10, 10, 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new StepLockGate(address(0), b, m, t, idx, 10, 10, 1);
    }

    function test_Constructor_maxReservedAtOrAboveMaxFree_reverts() public {
        uint256[] memory idx = _indices123();
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, MAX_FREE, MAX_FREE)
        );
        _deploy(idx, MAX_FREE, SPREAD_BPS);
        StepLockGate g = _deploy(idx, MAX_FREE - 1, SPREAD_BPS);
        assertEq(g.maxReservedSteps(), MAX_FREE - 1);
    }

    function test_Constructor_rejectsIndexZeroAndStepIndex() public {
        uint256[] memory idx = _arr(1, 0);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, 0));
        _deploy(idx, MAX_RESERVED, SPREAD_BPS);
        idx[1] = STEP_INDEX;
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, STEP_INDEX));
        _deploy(idx, MAX_RESERVED, SPREAD_BPS);
    }

    function test_Constructor_duplicateIndexListedOnce() public {
        StepLockGate g = _deploy(_arr(1, 1, 2), MAX_RESERVED, SPREAD_BPS);
        assertEq(g.acceptedIndices().length, 2);
    }

    function test_SupportsInterface_ERC1155Receiver() public view {
        assertTrue(gate.supportsInterface(type(IERC1155Receiver).interfaceId));
    }

    // =====================================================================
    // 2. Hook entry checks
    // =====================================================================

    function test_Hook_directCallFromNonToken_revertsWrongToken() public {
        _enable();
        // A forged `from`: anyone calling the hook directly must not create a lock.
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WrongToken.selector, bob));
        gate.onERC1155Received(alice, alice, 1, 3, "");
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WrongToken.selector, bob));
        gate.onERC1155BatchReceived(alice, alice, _arr(1), _arr(3), "");
        (address holder,) = _lockState();
        assertEq(holder, address(0));
    }

    function test_Hook_otherErc1155_revertsWrongToken() public {
        _enable();
        MockERC1155 fake = new MockERC1155();
        fake.setBubbleReceiverReverts(true);
        fake.mint(alice, 1, 5);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WrongToken.selector, address(fake)));
        fake.safeTransferFrom(alice, address(gate), 1, 2, "");
        assertEq(fake.balanceOf(alice, 1), 5, "transfer reverted, NFTs stay with the sender");
    }

    function test_Hook_mintToGate_reverts() public {
        _enable();
        HookMockERC1155 hookNft = new HookMockERC1155();
        StepLockGate g = new StepLockGate(
            owner,
            IStepLockMinter(address(batch)),
            INFTMinterV2(address(nftMinter)),
            IERC1155(address(hookNft)),
            _indices123(),
            MAX_RESERVED,
            SPREAD_BPS,
            RELOCK_HOURS
        );
        vm.expectRevert(); // HookMockERC1155 wraps the gate's StepLock__MintRejected
        hookNft.mint(address(g), 1, 1);
        // The hook itself, called as the token with from == 0.
        vm.prank(address(nft));
        vm.expectRevert(StepLockGate.StepLock__MintRejected.selector);
        gate.onERC1155Received(address(0), address(0), 1, 1, "");
    }

    function test_Hook_operatorNotHolder_reverts() public {
        _enable();
        vm.prank(alice);
        nft.setApprovalForAll(bob, true);
        uint256[6] memory before = _balances(alice);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__OperatorNotHolder.selector, bob, alice));
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__OperatorNotHolder.selector, bob, alice));
        nft.safeBatchTransferFrom(alice, address(gate), _arr(1), _arr(2), "");
        _assertBalancesEq(_balances(alice), before, "an approved operator cannot lock for the holder");
    }

    function test_Hook_nonAcceptedIds_revert() public {
        _enable();
        nft.mint(alice, 0, 1);
        uint256[3] memory bad = [STEP_INDEX, WBTC_INDEX, uint256(0)];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__IndexNotAccepted.selector, bad[i]));
            nft.safeTransferFrom(alice, address(gate), bad[i], 1, "");
        }
        // One bad id in a batch refuses the whole batch.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__IndexNotAccepted.selector, WBTC_INDEX));
        nft.safeBatchTransferFrom(alice, address(gate), _arr(1, WBTC_INDEX), _arr(1, 1), "");
    }

    function test_Hook_zeroAmounts_revertZeroSteps() public {
        _enable();
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__ZeroSteps.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 0, "");
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__ZeroSteps.selector);
        nft.safeBatchTransferFrom(alice, address(gate), _arr(1, 2), _arr(2, 0), "");
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__ZeroSteps.selector);
        nft.safeBatchTransferFrom(alice, address(gate), new uint256[](0), new uint256[](0), "");
    }

    function test_Hook_returnsSelectors() public {
        _enable();
        // Called as the token after moving the balance, exactly as the token would.
        vm.prank(alice);
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
        (address holder,) = _lockState();
        assertEq(holder, alice);
        vm.prank(address(nft));
        bytes4 r = gate.onERC1155BatchReceived(alice, alice, _arr(2), _arr(1), "");
        assertEq(r, IERC1155Receiver.onERC1155BatchReceived.selector);
    }

    // =====================================================================
    // 3. Lock: admission sequence ported from story 037's `lock()`
    // =====================================================================

    function test_Lock_revertsWhileDisabled() public {
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
    }

    function test_Lock_revertsWhilePaused_nftsStayWithSender() public {
        _enable();
        vm.prank(pauser);
        gate.pause();
        uint256[6] memory before = _balances(alice);
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        nft.safeBatchTransferFrom(alice, address(gate), _arr(1), _arr(1), "");
        _assertBalancesEq(_balances(alice), before, "paused: nothing moved");
        vm.prank(pauser);
        gate.unpause();
        _lock(alice, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    function test_Lock_newLockEmitsAndRecords_burnsOneOfIds0() public {
        _enable();
        batch.setPotSteps(1);
        vm.expectEmit(address(gate));
        emit Locked(alice, _arr(2, 1), _arr(3, 2), 5, 1);
        _lockBatch(alice, _arr(2, 1), _arr(3, 2));
        (address holder, uint256 reserved, bool live) = gate.lockInfo();
        assertEq(holder, alice);
        assertEq(reserved, 5, "reserved = total transferred, compulsory NFT included");
        assertTrue(live);
        assertEq(nft.balanceOf(alice, 2), 17);
        assertEq(nft.balanceOf(alice, 1), 18);
        assertEq(nft.balanceOf(address(gate), 2), 2, "one of ids[0] burned");
        assertEq(nft.balanceOf(address(gate), 1), 2);
        assertEq(gate.escrowOf(2), 2);
        assertEq(gate.escrowOf(1), 2);
        assertEq(_escrowTotal(), 4, "escrow = reserved - 1");
        assertEq(nftMinter.burnCallCount(), 1);
        _assertAccounting("after lock");
    }

    function test_Lock_extension_burnsNothing_differentIndex() public {
        _enable();
        _lock(alice, 1, 2);
        batch.setPotSteps(2);
        vm.expectEmit(address(gate));
        emit LockExtended(alice, _arr(3), _arr(3), 5, 2);
        _lock(alice, 3, 3);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 5);
        assertEq(nftMinter.burnCallCount(), 1, "only the new lock burned");
        assertEq(gate.escrowOf(1), 1);
        assertEq(gate.escrowOf(3), 3);
        assertEq(_escrowTotal(), 4);
        _assertAccounting("after extension");

        // Old threshold (3) no longer lapses it; new one (6) does.
        (, bool lockedOut) = gate.previewCap(bob, 5);
        assertTrue(lockedOut, "5 <= 5: still live");
        uint256 cap;
        (cap, lockedOut) = gate.previewCap(bob, 6);
        assertFalse(lockedOut, "6 = reserved + 1: lapsed");
        assertEq(cap, type(uint256).max);
    }

    function test_Lock_nonHolderTransferDuringLiveLock_reverts_nftsStay() public {
        _enable();
        _lock(alice, 1, 3);
        uint256[6] memory bobBefore = _balances(bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 3));
        nft.safeTransferFrom(bob, address(gate), 1, 1, "");
        _assertBalancesEq(_balances(bob), bobBefore, "refused transfer leaves NFTs with the sender");
    }

    function test_Lock_beyondMaxReserved_reverts_newAndExtension() public {
        _enable();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, MAX_RESERVED + 1, MAX_RESERVED)
        );
        nft.safeTransferFrom(alice, address(gate), 1, MAX_RESERVED + 1, "");

        _lock(alice, 1, MAX_RESERVED - 1);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, MAX_RESERVED + 1, MAX_RESERVED)
        );
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
        _lock(alice, 1, 1);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, MAX_RESERVED);
    }

    function test_Lock_reservationAtOrAboveMaxFree_refused() public {
        _enable();
        batch.setMaxFreePerBatch(4);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, 4, 4));
        nft.safeTransferFrom(alice, address(gate), 1, 4, "");
        _lock(alice, 1, 3);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, 5, 4));
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
    }

    function test_SetMaxReservedSteps_belowLiveLock_keepsReserved_blocksExtension() public {
        _enable();
        _lock(alice, 1, 8);
        vm.prank(owner);
        gate.setMaxReservedSteps(5);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 8);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxReserved.selector, 9, 5));
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
    }

    function test_Lock_bornLapsed_revertsWouldBeLapsed() public {
        _enable();
        batch.setPotSteps(4);
        uint256[6] memory before = _balances(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 4, 3));
        nft.safeTransferFrom(alice, address(gate), 1, 3, "");
        _assertBalancesEq(_balances(alice), before, "nothing moved");
        _lock(alice, 1, 4);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 4);
    }

    function test_Lapse_usesUncappedStepCount_and_boundary() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(3);
        (,, bool live) = gate.lockInfo();
        assertTrue(live, "potSteps == reserved: live");
        batch.setPotSteps(4);
        (,, live) = gate.lockInfo();
        assertFalse(live, "potSteps == reserved + 1: lapsed");
        batch.setPotSteps(60);
        (uint256 cap, bool lockedOut) = gate.previewCap(bob, 60);
        assertFalse(lockedOut);
        assertEq(cap, type(uint256).max);
    }

    function test_Lock_rawBackstop_newAndExtension() public {
        _enable();
        batch.setPotSteps(1);
        batch.setBatchPotSteps(3);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 3, 2));
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
        _lock(alice, 1, 3); // reserved == sizing: admitted
        batch.setBatchPotSteps(5);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__WouldBeLapsed.selector, 5, 4));
        nft.safeTransferFrom(alice, address(gate), 2, 1, "");
        _lock(alice, 2, 2);
        (, uint256 reserved) = _lockState();
        assertEq(reserved, 5);
    }

    function test_Lock_callsSweepUnmeteredOnce_newAndExtension() public {
        _enable();
        _lock(alice, 1, 2);
        assertEq(batch.sweepCalls(), 1);
        _lock(alice, 1, 1);
        assertEq(batch.sweepCalls(), 2);
    }

    function test_Lock_noSweepOnEarlyPreconditionRevert() public {
        vm.expectCall(address(batch), abi.encodeCall(MockStepLockMinter.sweepUnmetered, ()), 0);
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
        _enable();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__IndexNotAccepted.selector, WBTC_INDEX));
        nft.safeTransferFrom(alice, address(gate), WBTC_INDEX, 1, "");
        batch.setLockGate(address(0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
    }

    function test_Lock_afterUnsetOrRepoint_revertsNotActiveGate_nothingMoves() public {
        _enable();
        uint256[6] memory before = _balances(alice);
        batch.setLockGate(address(0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        nft.safeTransferFrom(alice, address(gate), 1, 3, "");
        StepLockGate other = _deploy(_indices123(), MAX_RESERVED, SPREAD_BPS);
        batch.setLockGate(address(other));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(other)));
        nft.safeTransferFrom(alice, address(gate), 1, 3, "");
        _assertBalancesEq(_balances(alice), before, "nothing moved");
        batch.setLockGate(address(gate));
        _lock(alice, 1, 3);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    function test_Lock_notEnabledTakesPrecedenceOverNotActiveGate() public {
        batch.setLockGate(address(0));
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotEnabled.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
    }

    function test_Lock_compulsoryBurnMustSucceed_revokedBurnerRevertsTransfer() public {
        _enable();
        nftMinter.setAuthorizedBurner(address(gate), false);
        uint256[6] memory before = _balances(alice);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                MockNFTMinterV2Burnable.MockNFTMinterV2Burnable__NotAuthorizedBurner.selector, address(gate)
            )
        );
        nft.safeTransferFrom(alice, address(gate), 1, 2, "");
        _assertBalancesEq(_balances(alice), before, "refused lock never strands NFTs");
        (address holder,) = _lockState();
        assertEq(holder, address(0));
    }

    // =====================================================================
    // 4. Relock cooldown (story 046; replaces the gap rule D2)
    // =====================================================================

    /// @dev Expect the next lock by `who` to revert `RelockCooldown(allowedAt)` and leave the
    ///      sender's NFTs untouched.
    function _expectCooldownRefusal(address who, uint256 index, uint256 steps, uint256 allowedAt) internal {
        uint256[6] memory before = _balances(who);
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(who, address(gate), index, steps, "");
        _assertBalancesEq(_balances(who), before, "refused lock leaves the sender's NFTs untouched");
    }

    function test_Cooldown_claimStartsCooldown_anyoneBlockedUntilAllowedAt() public {
        _enable();
        _lock(alice, 1, 2);
        uint256 endedAt = block.timestamp;
        _claim(alice, 2);
        assertEq(gate.lockEndedAt(), endedAt, "claim records lockEndedAt");
        uint256 allowedAt = endedAt + RELOCK_HOURS * 1 hours;
        assertEq(gate.relockAllowedAt(), allowedAt);
        _setPot(0);
        // Same block: nobody, previous holder included.
        _expectCooldownRefusal(bob, 1, 1, allowedAt);
        _expectCooldownRefusal(alice, 1, 1, allowedAt);
        // A public batch no longer opens the gate (the gap rule is gone).
        _authorize(carol, 0);
        _expectCooldownRefusal(bob, 1, 1, allowedAt);
        // One second short.
        vm.warp(allowedAt - 1);
        _expectCooldownRefusal(bob, 1, 1, allowedAt);
        _expectCooldownRefusal(alice, 1, 1, allowedAt);
        // Exactly at allowedAt (strict `<`).
        vm.warp(allowedAt);
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_Cooldown_previousHolderCanRelockAtAllowedAt() public {
        _enable();
        _lock(alice, 1, 2);
        _claim(alice, 2);
        _setPot(0);
        vm.warp(gate.relockAllowedAt());
        _lock(alice, 2, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    function test_Cooldown_firstEverLock_notBlocked() public {
        assertEq(gate.lockEndedAt(), 0);
        _enable();
        _lock(alice, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

    function test_Cooldown_publicBatchEndingLapsedLock_startsCooldown() public {
        _enable();
        _lock(alice, 1, 2);
        vm.warp(block.timestamp + 5 hours);
        batch.setPotSteps(3);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__LockRecorded.selector, alice));
        nft.safeTransferFrom(bob, address(gate), 1, 5, "");
        uint256 endedAt = block.timestamp;
        _authorize(carol, 3); // public batch ends the lapsed lock (R2)
        assertEq(gate.lockEndedAt(), endedAt, "lapse-ending public batch records lockEndedAt");
        uint256 allowedAt = endedAt + RELOCK_HOURS * 1 hours;
        _setPot(0);
        // The lapse-ending batch's sender cannot lock in the same block / bundle either.
        _expectCooldownRefusal(carol, 1, 1, allowedAt);
        _expectCooldownRefusal(bob, 1, 1, allowedAt);
        vm.warp(allowedAt);
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_Cooldown_publicBatchWithNoLock_leavesLockEndedAtUnchanged() public {
        // Never-ended: stays 0.
        _authorize(bob, 0);
        assertEq(gate.lockEndedAt(), 0, "no-lock public batch writes nothing");
        _enable();
        _lock(alice, 1, 2);
        uint256 endedAt = block.timestamp;
        _claim(alice, 2);
        vm.warp(block.timestamp + 30 minutes);
        _authorize(bob, 0);
        assertEq(gate.lockEndedAt(), endedAt, "no-lock public batch does not restart the cooldown");
        assertEq(gate.relockAllowedAt(), endedAt + 1 hours);
    }

    function test_Cooldown_lapsedUnendedLock_blocksUntilPublicBatchEndsIt_thenCooldown() public {
        _enable();
        _lock(alice, 1, 2);
        batch.setPotSteps(3);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__LockRecorded.selector, alice));
        nft.safeTransferFrom(bob, address(gate), 1, 5, "");
        _authorize(carol, 3);
        _setPot(0);
        vm.warp(gate.relockAllowedAt());
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_Cooldown_extensionNeverBlocked_evenRightAfterAPreviousLockEnded() public {
        _enable();
        _lock(alice, 1, 2);
        _claim(alice, 2);
        _setPot(0);
        vm.warp(gate.relockAllowedAt());
        _lock(bob, 1, 2);
        // Owner lengthens the cooldown so the previous end is "running" again: extension still passes.
        vm.prank(owner);
        gate.setRelockCooldownHours(168);
        assertGt(gate.relockAllowedAt(), block.timestamp, "a cooldown is running");
        _lock(bob, 2, 3);
        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, bob);
        assertEq(reserved, 5, "extension admitted inside a running cooldown");
    }

    function test_Cooldown_clearLock_live_setsLockEndedAt() public {
        _enable();
        _lock(alice, 1, 3);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(owner);
        gate.clearLock();
        assertEq(gate.lockEndedAt(), block.timestamp, "live clear records lockEndedAt");
        _expectCooldownRefusal(bob, 1, 1, block.timestamp + 1 hours);
    }

    function test_Cooldown_clearLock_lapsed_setsLockEndedAt() public {
        _enable();
        _lock(alice, 1, 3);
        vm.warp(block.timestamp + 2 hours);
        _setPot(4);
        vm.prank(owner);
        gate.clearLock();
        assertEq(gate.lockEndedAt(), block.timestamp, "lapsed clear records lockEndedAt");
        _setPot(0);
        _expectCooldownRefusal(bob, 1, 1, block.timestamp + 1 hours);
    }

    // ---------------------------------------------------------------------
    // Setter / constructor / view
    // ---------------------------------------------------------------------

    function test_SetRelockCooldownHours_bounds() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldownOutOfRange.selector, 0));
        gate.setRelockCooldownHours(0);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldownOutOfRange.selector, 169));
        gate.setRelockCooldownHours(169);
        gate.setRelockCooldownHours(168);
        assertEq(gate.relockCooldownHours(), 168);
        gate.setRelockCooldownHours(1);
        assertEq(gate.relockCooldownHours(), 1);
        vm.stopPrank();
    }

    function test_SetRelockCooldownHours_onlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.setRelockCooldownHours(2);
    }

    function test_SetRelockCooldownHours_emits() public {
        vm.expectEmit(address(gate));
        emit RelockCooldownSet(RELOCK_HOURS, 24);
        vm.prank(owner);
        gate.setRelockCooldownHours(24);
        vm.expectEmit(address(gate));
        emit RelockCooldownSet(24, 3);
        vm.prank(owner);
        gate.setRelockCooldownHours(3);
    }

    function test_SetRelockCooldownHours_worksWhilePausedAndNotEnabled() public {
        assertFalse(gate.enabled());
        vm.prank(pauser);
        gate.pause();
        vm.prank(owner);
        gate.setRelockCooldownHours(12);
        assertEq(gate.relockCooldownHours(), 12);
        _enable();
        vm.prank(owner);
        gate.setRelockCooldownHours(13);
        assertEq(gate.relockCooldownHours(), 13);
    }

    function test_SetRelockCooldownHours_shorteningOpensRunningCooldownAtOnce() public {
        vm.prank(owner);
        gate.setRelockCooldownHours(10);
        _enable();
        _lock(alice, 1, 2);
        uint256 endedAt = block.timestamp;
        _claim(alice, 2);
        _setPot(0);
        vm.warp(endedAt + 3 hours);
        _expectCooldownRefusal(bob, 1, 1, endedAt + 10 hours);
        vm.prank(owner);
        gate.setRelockCooldownHours(2);
        assertEq(gate.relockAllowedAt(), endedAt + 2 hours, "tracks the live duration");
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_SetRelockCooldownHours_lengtheningExtendsRunningCooldown() public {
        _enable();
        _lock(alice, 1, 2);
        uint256 endedAt = block.timestamp;
        _claim(alice, 2);
        _setPot(0);
        vm.prank(owner);
        gate.setRelockCooldownHours(6);
        vm.warp(endedAt + 1 hours); // the old allowedAt
        _expectCooldownRefusal(bob, 1, 1, endedAt + 6 hours);
        vm.warp(endedAt + 6 hours);
        _lock(bob, 1, 1);
        (address holder,) = _lockState();
        assertEq(holder, bob);
    }

    function test_Constructor_relockCooldownOutOfRange_reverts() public {
        uint256[] memory idx = _indices123();
        IERC1155 t = IERC1155(address(nft));
        INFTMinterV2 m = INFTMinterV2(address(nftMinter));
        IStepLockMinter b = IStepLockMinter(address(batch));
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldownOutOfRange.selector, 0));
        new StepLockGate(owner, b, m, t, idx, 10, 10, 0);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldownOutOfRange.selector, 169));
        new StepLockGate(owner, b, m, t, idx, 10, 10, 169);
        StepLockGate g = new StepLockGate(owner, b, m, t, idx, 10, 10, 168);
        assertEq(g.relockCooldownHours(), 168);
    }

    function test_Constructor_emitsRelockCooldownSet() public {
        uint256[] memory idx = _indices123();
        vm.expectEmit(false, false, false, true);
        emit RelockCooldownSet(0, 7);
        StepLockGate g = new StepLockGate(
            owner,
            IStepLockMinter(address(batch)),
            INFTMinterV2(address(nftMinter)),
            IERC1155(address(nft)),
            idx,
            10,
            10,
            7
        );
        assertEq(g.relockCooldownHours(), 7);
    }

    function test_RelockAllowedAt_tracksLockEndAndSetter() public {
        assertEq(gate.relockAllowedAt(), 0);
        vm.prank(owner);
        gate.setRelockCooldownHours(5);
        assertEq(gate.relockAllowedAt(), 0, "still 0 before any lock end");
        _enable();
        vm.warp(block.timestamp + 1 days);
        _lock(alice, 1, 2);
        _claim(alice, 2);
        uint256 endedAt = block.timestamp;
        assertEq(gate.relockAllowedAt(), endedAt + 5 * 3600);
        vm.prank(owner);
        gate.setRelockCooldownHours(168);
        assertEq(gate.relockAllowedAt(), endedAt + 168 * 3600);
    }

    // =====================================================================
    // 5. authorize: claim accounting
    // =====================================================================

    function test_Authorize_onlyMinter() public {
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotMinter.selector);
        gate.authorize(alice, 0);
    }

    function test_Authorize_nonHolderDuringLiveLock_revertsLocked() public {
        _enable();
        _lock(alice, 1, 4);
        vm.prank(address(batch));
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__Locked.selector, alice, 4));
        gate.authorize(bob, 4);
    }

    function test_Authorize_noLock_returnsMax_leavesLockEndedAt() public {
        assertEq(_authorize(bob, 0), type(uint256).max);
        assertEq(gate.lockEndedAt(), 0);
        _enable();
        _lock(alice, 1, 2);
        _claim(alice, 1);
        uint256 endedAt = gate.lockEndedAt();
        assertEq(endedAt, block.timestamp, "claim sets lockEndedAt");
        vm.warp(block.timestamp + 10 minutes);
        assertEq(_authorize(bob, 1), type(uint256).max);
        assertEq(gate.lockEndedAt(), endedAt, "no-lock public batch leaves lockEndedAt");
    }

    /// Worked example: lock 1 → 1 burned (claim or lapse alike, nothing in escrow).
    function test_Example_lock1_oneBurned() public {
        _enable();
        _lock(alice, 1, 1);
        assertEq(_burned(1), 1);
        assertEq(_escrowTotal(), 0);
        assertEq(_claim(alice, 1), 1);
        assertEq(_burned(1), 1, "claim of 1: nothing more");
        assertEq(gate.owed(alice, 1), 0);
        assertEq(nft.balanceOf(address(gate), 1), 0);
        _assertAccounting("lock 1");
    }

    /// Worked example: lock 2, claim in period 1 → 1 burned, 1 returned.
    function test_Example_lock2_claimAt1_oneBurnedOneReturned() public {
        _enable();
        _lock(alice, 1, 2);
        _setPot(1);
        vm.expectEmit(address(gate));
        emit LockClaimed(alice, 2, 1, 1, 1);
        assertEq(_authorize(alice, 1), 2, "cap stays reserved");
        assertEq(_burned(1), 1);
        assertEq(gate.owed(alice, 1), 1);
        assertEq(gate.totalOwed(1), 1);
        _assertAccounting("claimed");

        vm.expectEmit(address(gate));
        emit Withdrawn(alice, _arr(1), _arr(1));
        vm.prank(alice);
        gate.withdraw(_arr(1));
        assertEq(nft.balanceOf(alice, 1), 19, "20 - 1 burned");
        assertEq(gate.owed(alice, 1), 0);
        _assertAccounting("withdrawn");
    }

    /// Worked example: lock 4, claim in period 2 → 2 burned, 2 returned.
    function test_Example_lock4_claimAt2_twoBurnedTwoReturned() public {
        _enable();
        _lock(alice, 1, 4);
        _setPot(2);
        vm.expectEmit(address(gate));
        emit LockClaimed(alice, 4, 2, 2, 2);
        _authorize(alice, 2);
        assertEq(_burned(1), 2);
        assertEq(gate.owed(alice, 1), 2);
        vm.prank(alice);
        gate.withdraw(_arr(1));
        assertEq(nft.balanceOf(alice, 1), 18);
        _assertAccounting("lock 4 claim 2");
    }

    /// Worked example: lock 10 and lapse → 10 burned.
    function test_Example_lock10_lapse_allBurned() public {
        vm.prank(owner);
        gate.setMaxReservedSteps(20);
        _enable();
        _lockBatch(alice, _arr(1, 2), _arr(5, 5));
        batch.setPotSteps(11);
        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 10, 11, 9);
        assertEq(_authorize(bob, 11), type(uint256).max);
        assertEq(_burnedAll(), 10, "the whole lock burned");
        assertEq(gate.owed(alice, 1) + gate.owed(alice, 2), 0, "lapse refunds nothing");
        assertEq(nft.balanceOf(address(gate), 1) + nft.balanceOf(address(gate), 2), 0);
        _assertAccounting("lapse");
    }

    /// Worked example: previous holder lapsed 5, you locked 7 and claim 7 → 12 burned. The lapse's
    /// forfeit (4) could not burn at the time (burner right revoked), stays pending, and is burned
    /// by the next holder's claim transaction together with that claim's 6.
    function test_Example_prevLapse5_thenLock7Claim7_claimTxSettlesAll_12Burned() public {
        _enable();
        _lock(alice, 1, 5);
        batch.setPotSteps(6);
        nftMinter.setAuthorizedBurner(address(gate), false);
        vm.expectEmit(address(gate));
        emit BurnDeferred(1, 4);
        _authorize(carol, 6); // public batch ends the lapsed lock; burn deferred
        assertEq(gate.pendingBurn(1), 4);
        _assertAccounting("deferred");

        nftMinter.setAuthorizedBurner(address(gate), true);
        batch.setPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the lapse-ending batch started the cooldown
        _lock(bob, 2, 7);
        assertEq(_burnedAll(), 2, "two compulsory burns so far");

        vm.recordLogs();
        _claim(bob, 7);
        assertEq(gate.pendingBurn(1), 0);
        assertEq(gate.pendingBurn(2), 0);
        assertEq(_burnedAll(), 12, "5 + 7 burned in total");
        assertEq(_burned(1) + _burned(2) - 2, 10, "the claim tx's settle burned 4 + 6");
        assertEq(gate.owed(bob, 2), 0);
        _assertAccounting("claimed");
    }

    function test_Claim_mixedIndices_burnAscending_refundRest() public {
        _enable();
        // EYE(1) x3 + FLX(3) x2, compulsory from ids[0] = 3. Escrow: 1→3, 3→1.
        _lockBatch(alice, _arr(3, 1), _arr(2, 3));
        assertEq(gate.escrowOf(3), 1);
        assertEq(gate.escrowOf(1), 3);
        // k = 3: burn 2 more in ascending order → both from index 1; owed 1 of 1 and 1 of 3.
        _claim(alice, 3);
        assertEq(_burned(1), 2);
        assertEq(_burned(3), 1);
        assertEq(gate.owed(alice, 1), 1);
        assertEq(gate.owed(alice, 3), 1, "FLX burned last, refunded most");
        _assertAccounting("mixed");

        vm.prank(alice);
        gate.withdraw(_arr(1, 3));
        assertEq(nft.balanceOf(alice, 1), 18);
        assertEq(nft.balanceOf(alice, 3), 19);
    }

    function test_Claim_ascendingAcrossIndices_kSpansTwoIds() public {
        _enable();
        _lockBatch(alice, _arr(2, 3, 1), _arr(3, 3, 2)); // escrow 1→2, 2→2, 3→3 (one of 2 burned)
        _claim(alice, 5); // burn 4 more: 2 of index 1, then 2 of index 2
        assertEq(_burned(1), 2);
        assertEq(_burned(2), 3);
        assertEq(_burned(3), 0);
        assertEq(gate.owed(alice, 3), 3);
        _assertAccounting("ascending");
    }

    function test_Claim_kRule_cappedByBatchPotSteps_andMaxFree() public {
        _enable();
        _lock(alice, 1, 6);
        // Metered pot 4 (live) but the sizing pot says 3 (k follows the batch's actual free).
        batch.setPotSteps(4);
        batch.setBatchPotSteps(3);
        vm.expectEmit(address(gate));
        emit LockClaimed(alice, 6, 4, 3, 3);
        _authorize(alice, 4);
        assertEq(_burned(1), 3);

        // maxFreePerBatch dropped below a live reservation: k obeys it.
        _authorize(carol, 0);
        batch.setPotSteps(0);
        batch.setBatchPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the claim started the cooldown
        _lock(bob, 2, 6);
        batch.setMaxFreePerBatch(2);
        batch.setPotSteps(6);
        batch.setBatchPotSteps(6);
        vm.expectEmit(address(gate));
        emit LockClaimed(bob, 6, 6, 2, 4);
        _authorize(bob, 6);
        assertEq(_burned(2), 2);
        assertEq(gate.owed(bob, 2), 4);

        // The sizing pot above reserved (no streamer: raw > metered) caps at reserved.
        _authorize(carol, 0);
        batch.setMaxFreePerBatch(MAX_FREE);
        batch.setPotSteps(0);
        batch.setBatchPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the claim started the cooldown
        _lock(carol, 3, 3);
        batch.setPotSteps(2);
        batch.setBatchPotSteps(9);
        vm.expectEmit(address(gate));
        emit LockClaimed(carol, 3, 2, 3, 0);
        _authorize(carol, 2);
        assertEq(_burned(3), 3);
        _assertAccounting("k rule");
    }

    function test_Claim_kZero_burnsNothingMore_refundsAll() public {
        // A k of 0 can only happen in a batch that then reverts NoDiscountAvailable; the gate
        // must still not underflow.
        _enable();
        _lock(alice, 1, 3);
        _claim(alice, 0);
        assertEq(_burned(1), 1);
        assertEq(gate.owed(alice, 1), 2);
        _assertAccounting("k zero");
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
        assertEq(_claim(alice, 1), 3, "holder still claims while paused + disabled");
        assertEq(_authorize(bob, 1), type(uint256).max);
        // withdraw and settle are never paused either.
        vm.prank(alice);
        gate.withdraw(_arr(1));
        gate.settle();
    }

    function test_Authorize_formerHolderAtLapse_isPublicBatch_forfeits() public {
        _enable();
        _lock(alice, 1, 2);
        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 2, 3, 1);
        assertEq(_authorize(alice, 3), type(uint256).max);
        assertEq(_burned(1), 2);
        assertEq(gate.owed(alice, 1), 0);
    }

    function test_PreviewCap_matchesAuthorize_noStateChange() public {
        _enable();
        _lock(alice, 1, 3);
        (uint256 cap, bool lockedOut) = gate.previewCap(bob, 2);
        assertEq(cap, 0);
        assertTrue(lockedOut);
        (cap, lockedOut) = gate.previewCap(alice, 2);
        assertEq(cap, 3);
        assertFalse(lockedOut);
        (cap, lockedOut) = gate.previewCap(alice, 4);
        assertEq(cap, type(uint256).max);
        assertEq(_escrowTotal(), 2, "preview changes nothing");
        assertEq(_claim(alice, 2), 3);
    }

    // =====================================================================
    // 6. _settle inside authorize, settle(), burn deferral
    // =====================================================================

    function test_Settle_burnFailureDeferred_authorizeSucceeds_settleLater() public {
        _enable();
        _lock(alice, 1, 5);
        nftMinter.setAuthorizedBurner(address(gate), false);
        _setPot(3);
        vm.expectEmit(address(gate));
        emit BurnDeferred(1, 2);
        assertEq(_authorize(alice, 3), 5, "authorize never reverts on a failing burn");
        assertEq(gate.pendingBurn(1), 2);
        assertEq(gate.pendingBurnIndices().length, 1);
        _assertAccounting("deferred");

        // settle() while still revoked: no revert, still pending.
        gate.settle();
        assertEq(gate.pendingBurn(1), 2);

        nftMinter.setAuthorizedBurner(address(gate), true);
        vm.expectEmit(address(gate));
        emit Settled(1, 2);
        vm.prank(carol); // permissionless
        gate.settle();
        assertEq(gate.pendingBurn(1), 0);
        assertEq(gate.pendingBurnIndices().length, 0);
        assertEq(_burned(1), 3);
        _assertAccounting("settled");
    }

    function test_Settle_twice_isNoOp() public {
        gate.settle();
        _enable();
        _lock(alice, 1, 3);
        _claim(alice, 3);
        uint256 calls = nftMinter.burnCallCount();
        vm.recordLogs();
        gate.settle();
        gate.settle();
        assertEq(vm.getRecordedLogs().length, 0, "nothing pending: no events");
        assertEq(nftMinter.burnCallCount(), calls, "no burn attempted");
    }

    function test_Settle_pendingStaysAfterIndexUnaccepted() public {
        _enable();
        _lock(alice, 2, 4);
        nftMinter.setAuthorizedBurner(address(gate), false);
        batch.setPotSteps(5);
        _authorize(bob, 5); // lapse, 3 pending of index 2
        vm.prank(owner);
        gate.setAcceptedIndex(2, false);
        nftMinter.setAuthorizedBurner(address(gate), true);
        gate.settle();
        assertEq(gate.pendingBurn(2), 0);
        assertEq(_burned(2), 4);
    }

    function test_Settle_reentrantBurnCallback_deferredNotReverted() public {
        _enable();
        _lock(alice, 1, 3);
        // The burn calls back into the gate: the guard refuses, the burn fails, the claim survives.
        nftMinter.setBurnCallback(address(gate), abi.encodeCall(StepLockGate.settle, ()));
        assertEq(_claim(alice, 3), 3);
        assertEq(gate.pendingBurn(1), 2, "burn deferred, not lost");
        nftMinter.setBurnCallback(address(0), "");
        gate.settle();
        assertEq(gate.pendingBurn(1), 0);
        _assertAccounting("reentrant");
    }

    // =====================================================================
    // 7. withdraw
    // =====================================================================

    function test_Withdraw_nothingOwed_reverts() public {
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NothingOwed.selector);
        gate.withdraw(_arr(1));
    }

    function test_Withdraw_onlyOwnOwed_duplicatesPayOnce() public {
        _enable();
        _lock(alice, 1, 4);
        _claim(alice, 1);
        assertEq(gate.owed(alice, 1), 3);
        vm.prank(bob);
        vm.expectRevert(StepLockGate.StepLock__NothingOwed.selector);
        gate.withdraw(_arr(1));
        vm.prank(alice);
        gate.withdraw(_arr(1, 1));
        assertEq(nft.balanceOf(alice, 1), 19);
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NothingOwed.selector);
        gate.withdraw(_arr(1));
        _assertAccounting("withdraw");
    }

    function test_Withdraw_revertingContractHolder_affectsOnlyThatHolder() public {
        _enable();
        RevertingReceiver rr = new RevertingReceiver();
        nft.mint(address(rr), 1, 5);
        rr.lockVia(IERC1155(address(nft)), address(gate), 1, 4);
        _claim(address(rr), 2);
        assertEq(gate.owed(address(rr), 1), 2);
        _authorize(carol, 0);
        batch.setPotSteps(0);
        batch.setBatchPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the claim started the cooldown
        _lock(alice, 2, 3);
        _claim(alice, 1);

        rr.setReject(true);
        vm.expectRevert(bytes("RevertingReceiver: rejected"));
        rr.withdrawFrom(gate, _arr(1));
        assertEq(gate.owed(address(rr), 1), 2, "its claim is intact");

        vm.prank(alice);
        gate.withdraw(_arr(2));
        assertEq(nft.balanceOf(alice, 2), 19, "other holders unaffected");

        rr.setReject(false);
        rr.withdrawFrom(gate, _arr(1));
        assertEq(nft.balanceOf(address(rr), 1), 3);
        _assertAccounting("isolation");
    }

    function test_Withdraw_reentryFromReceiverHook_blocked() public {
        // A holder contract re-entering the gate from its receive hook is refused by the guard.
        _enable();
        ReentrantReceiver rr = new ReentrantReceiver(gate);
        nft.mint(address(rr), 1, 5);
        rr.lockVia(IERC1155(address(nft)), 1, 3);
        _claim(address(rr), 1);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        rr.withdraw(_arr(1));
        assertEq(gate.owed(address(rr), 1), 2);
    }

    // =====================================================================
    // 8. clearLock
    // =====================================================================

    function test_ClearLock_refundsEscrow_startsCooldown() public {
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NoLock.selector);
        gate.clearLock();
        _enable();
        _lockBatch(alice, _arr(1, 2), _arr(2, 2));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.clearLock();

        vm.expectEmit(address(gate));
        emit LockCleared(alice, 4, 3);
        vm.prank(owner);
        gate.clearLock();
        (address holder,) = _lockState();
        assertEq(holder, address(0));
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        assertEq(gate.owed(alice, 1), 1);
        assertEq(gate.owed(alice, 2), 2);
        assertEq(_burnedAll(), 1, "compulsory NFT stays burned");
        _assertAccounting("cleared");
        vm.prank(alice);
        gate.withdraw(_arr(1, 2));
        assertEq(nft.balanceOf(alice, 1), 19);
        assertEq(nft.balanceOf(alice, 2), 20);
    }

    /// Story 044: only a claim refunds; a lapse forfeits, whether a public batch or `clearLock`
    /// ends it. A lapsed lock that the owner clears burns its whole escrow.
    function test_ClearLock_lapsedLock_forfeitsEscrow() public {
        _enable();
        _lock(alice, 1, 3); // reserved 3: 1 compulsory burned, 2 in escrow
        batch.setPotSteps(5);

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 3, 5, 2);
        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 0);
        vm.expectEmit(address(gate));
        emit Settled(1, 2);
        vm.prank(owner);
        gate.clearLock();

        (address holder,) = _lockState();
        assertEq(holder, address(0));
        assertEq(gate.owed(alice, 1), 0, "a lapse refunds nothing");
        assertEq(gate.totalOwed(1), 0);
        assertEq(gate.pendingBurn(1), 0, "forfeit burned in the clear tx");
        assertEq(_burned(1), 3, "all 3 burned in total");
        assertEq(nft.balanceOf(address(gate), 1), 0);
        assertEq(_escrowTotal(), 0);
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        _assertAccounting("lapsed clear");
    }

    /// Boundary: `potSteps == reserved` is live (refund), as in `lockInfo` / `_admit` / `authorize`.
    function test_ClearLock_boundary_potEqualsReserved_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(3);
        (,, bool live) = gate.lockInfo();
        assertTrue(live);

        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 2);
        vm.prank(owner);
        gate.clearLock();
        assertEq(gate.owed(alice, 1), 2, "live lock refunded");
        assertEq(gate.totalOwed(1), 2);
        assertEq(_burned(1), 1, "only the compulsory NFT burned");
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        _assertAccounting("boundary live");
    }

    /// Boundary: `potSteps == reserved + 1` has lapsed (forfeit).
    function test_ClearLock_boundary_potReservedPlusOne_forfeits() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(4);
        (,, bool live) = gate.lockInfo();
        assertFalse(live);

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 3, 4, 2);
        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 0);
        vm.prank(owner);
        gate.clearLock();
        assertEq(gate.owed(alice, 1), 0, "lapsed lock forfeited");
        assertEq(gate.totalOwed(1), 0);
        assertEq(_burned(1), 3);
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        _assertAccounting("boundary lapsed");
    }

    /// A lapsed clear whose burn fails: the forfeit stays pending (`BurnDeferred`), clearLock does
    /// not revert, nothing is owed, and a later `settle()` burns it.
    function test_ClearLock_lapsed_burnDeferred_thenSettle() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        nftMinter.setAuthorizedBurner(address(gate), false);

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 3, 5, 2);
        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 0);
        vm.expectEmit(address(gate));
        emit BurnDeferred(1, 2);
        vm.prank(owner);
        gate.clearLock();

        assertEq(gate.pendingBurn(1), 2, "forfeit pending");
        assertEq(gate.owed(alice, 1), 0);
        assertEq(gate.totalOwed(1), 0);
        _assertAccounting("deferred clear");

        nftMinter.setAuthorizedBurner(address(gate), true);
        vm.expectEmit(address(gate));
        emit Settled(1, 2);
        gate.settle();
        assertEq(gate.pendingBurn(1), 0);
        assertEq(_burned(1), 3);
        _assertAccounting("settled");
    }

    /// Story 045 (human ruling 2026-12-01, refund-on-revert; audit pns35l1 / pns35f1): a reverting
    /// `minter.potSteps()` must not brick the owner's lever, and an unknown lapse refunds.
    function test_ClearLock_potStepsReverts_refunds_doesNotRevert() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5); // lapsed by the figure, but the view will revert
        vm.mockCallRevert(address(batch), abi.encodeWithSelector(IStepLockMinter.potSteps.selector), "pot down");

        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 2);
        vm.prank(owner);
        gate.clearLock();
        vm.clearMockedCalls();

        (address holder,) = _lockState();
        assertEq(holder, address(0));
        assertEq(gate.owed(alice, 1), 2, "refund on revert");
        assertEq(gate.totalOwed(1), 2);
        assertEq(_burned(1), 1, "only the compulsory NFT burned");
        assertEq(gate.lockEndedAt(), block.timestamp, "clear starts the relock cooldown");
        _assertAccounting("pot revert");
    }

    /// Story 045: a lapsed lock forfeits on `clearLock` only when the holder COULD have claimed.
    /// Each precondition failing on its own refunds the whole escrow.
    function _assertLapsedClearRefunds(string memory label) internal {
        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 2);
        vm.prank(owner);
        gate.clearLock();
        (address holder,) = _lockState();
        assertEq(holder, address(0), label);
        assertEq(gate.owed(alice, 1), 2, label);
        assertEq(gate.totalOwed(1), 2, label);
        assertEq(gate.pendingBurn(1), 0, label);
        assertEq(_burned(1), 1, label);
        assertEq(gate.lockEndedAt(), block.timestamp, label);
        _assertAccounting(label);
    }

    function test_ClearLock_lapsed_minterPaused_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        batch.setPaused(true);
        _assertLapsedClearRefunds("minter paused");
    }

    function test_ClearLock_lapsed_unwired_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        batch.setLockGate(address(0));
        _assertLapsedClearRefunds("unwired");
    }

    function test_ClearLock_lapsed_repointed_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        batch.setLockGate(makeAddr("otherGate"));
        _assertLapsedClearRefunds("repointed");
    }

    function test_ClearLock_lapsed_nftMinterPaused_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        nftMinter.setPaused(true);
        _assertLapsedClearRefunds("nftMinter paused");
    }

    /// The sentinel 0 (`potSteps()` not computable) reads as live and refunds, unchanged (pns29l2
    /// deliberately untouched).
    function test_ClearLock_potStepsSentinelZero_refunds() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(0);
        _assertLapsedClearRefunds("sentinel 0");
    }

    /// All forfeit preconditions met (view succeeded and `> reserved`, minter unpaused, gate wired,
    /// NFTMinterV2 unpaused): the lapsed lock forfeits.
    function test_ClearLock_allForfeitConditionsMet_forfeits() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(4);
        assertFalse(batch.paused());
        assertEq(batch.lockGate(), address(gate));
        assertFalse(nftMinter.paused());

        vm.expectEmit(address(gate));
        emit LockLapsed(alice, 3, 4, 2);
        vm.expectEmit(address(gate));
        emit LockCleared(alice, 3, 0);
        vm.prank(owner);
        gate.clearLock();
        assertEq(gate.owed(alice, 1), 0, "forfeit");
        assertEq(_burned(1), 3);
        _assertAccounting("all conditions met");
    }

    /// Story 046: the relock cooldown holds after a lapsed clear; a public batch does not open it,
    /// only time does.
    function test_ClearLock_lapsed_cooldown_thenNewLock() public {
        _enable();
        _lock(alice, 1, 3);
        batch.setPotSteps(5);
        vm.prank(owner);
        gate.clearLock();
        uint256 allowedAt = block.timestamp + RELOCK_HOURS * 1 hours;
        batch.setPotSteps(0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(bob, address(gate), 2, 2, "");
        assertEq(_authorize(carol, 0), type(uint256).max);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__RelockCooldown.selector, allowedAt));
        nft.safeTransferFrom(bob, address(gate), 2, 2, "");
        vm.warp(allowedAt);
        _lock(bob, 2, 2);
        (address holder, uint256 reserved) = _lockState();
        assertEq(holder, bob);
        assertEq(reserved, 2);
        _assertAccounting("gap");
    }

    // =====================================================================
    // 9. rescueERC20, no NFT rescue
    // =====================================================================

    function test_RescueERC20_recipientRules() public {
        MockERC20 t = new MockERC20("T", "T");
        t.mint(address(gate), 100);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        gate.rescueERC20(IERC20(address(t)), alice, 1);
        vm.startPrank(owner);
        vm.expectRevert(StepLockGate.StepLock__ZeroAddress.selector);
        gate.rescueERC20(IERC20(address(t)), address(0), 1);
        vm.expectRevert(StepLockGate.StepLock__RecipientIsOwner.selector);
        gate.rescueERC20(IERC20(address(t)), owner, 1);
        vm.expectEmit(address(gate));
        emit ERC20Rescued(address(t), carol, 60);
        gate.rescueERC20(IERC20(address(t)), carol, 60);
        vm.stopPrank();
        assertEq(t.balanceOf(carol), 60);
    }

    function test_NoNftRescue_selectorsAbsent() public {
        bytes4[4] memory sels = [
            bytes4(keccak256("rescueERC1155(address,address,uint256,uint256)")),
            bytes4(keccak256("rescueNFT(uint256,address,uint256)")),
            bytes4(keccak256("rescueERC1155(uint256,address,uint256)")),
            bytes4(keccak256("lock(uint256,uint256)"))
        ];
        for (uint256 i; i < sels.length; ++i) {
            (bool ok,) = address(gate).call(abi.encodeWithSelector(sels[i], uint256(1), alice, uint256(1)));
            assertFalse(ok, "no NFT rescue, no burn-from-caller lock");
        }
    }

    // =====================================================================
    // 10. Burns only from address(this): third parties untouched by every entry point
    // =====================================================================

    function test_Security_everyEntryPoint_thirdPartiesUntouched() public {
        uint256[6] memory bobBefore = _balances(bob);
        uint256[6] memory carolBefore = _balances(carol);
        _enable();
        _lockBatch(alice, _arr(1, 2), _arr(2, 2)); // new lock
        _lock(alice, 3, 1); // extension
        _claim(alice, 2); // claim + settle
        vm.prank(alice);
        gate.withdraw(_arr(1, 2, 3));
        _authorize(carol, 0); // public batch
        batch.setPotSteps(0);
        batch.setBatchPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the claim started the cooldown
        _lock(alice, 1, 3);
        batch.setPotSteps(4);
        _authorize(alice, 4); // lapse
        gate.settle();
        batch.setPotSteps(0);
        vm.warp(gate.relockAllowedAt()); // story 046: the lapse started the cooldown
        _lock(alice, 2, 2);
        vm.prank(owner);
        gate.clearLock();
        _assertBalancesEq(_balances(bob), bobBefore, "bob untouched");
        _assertBalancesEq(_balances(carol), carolBefore, "carol untouched");
        _assertAccounting("security");
    }

    // =====================================================================
    // 11. enable / disable (§6, D8), setters, pause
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
        uint256 hiOk = lo + (lo * SPREAD_BPS) / 10_000;
        nftMinter.setConfig(1, lo, 2);
        nftMinter.setConfig(2, hiOk, 2);
        nftMinter.setConfig(3, lo, 2);
        _enable();
        vm.prank(owner);
        gate.disable();
        nftMinter.setConfig(2, hiOk + 1, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, lo, hiOk + 1));
        gate.enable();
    }

    function test_Enable_revertsWhenStepPriceNotAboveMaxScaled() public {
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

    function test_Enable_revertsWithNoAcceptedIndices() public {
        StepLockGate g = _deploy(new uint256[](0), MAX_RESERVED, SPREAD_BPS);
        vm.prank(owner);
        vm.expectRevert(StepLockGate.StepLock__NoAcceptedIndices.selector);
        g.enable();
    }

    function test_Enable_zeroPricedIndex_reverts() public {
        nftMinter.setConfig(1, 0, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, 0, EYE_PRICE));
        gate.enable();
    }

    function test_Enable_unwiredOrRepointedGate_revertsNotActiveGate() public {
        batch.setLockGate(address(0));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(0)));
        gate.enable();
        StepLockGate other = _deploy(_indices123(), MAX_RESERVED, SPREAD_BPS);
        batch.setLockGate(address(other));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__NotActiveGate.selector, address(other)));
        gate.enable();
    }

    function test_DisableThenEnable_rechecks_andDisableWorksUnwired() public {
        _enable();
        batch.setLockGate(address(0));
        vm.expectEmit(address(gate));
        emit Disabled();
        vm.prank(owner);
        gate.disable();
        assertFalse(gate.enabled());
        batch.setLockGate(address(gate));
        nftMinter.setConfig(3, FLX_PRICE, 2);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__PriceSpread.selector, FLX_PRICE, EYE_PRICE));
        gate.enable();
    }

    function test_Enable_notCheckedOnLock() public {
        _enable();
        nftMinter.setConfig(3, FLX_PRICE, 2);
        nftMinter.setConfig(STEP_INDEX, 1, 1);
        _lock(alice, 3, 1);
        (address holder,) = _lockState();
        assertEq(holder, alice);
    }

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
        vm.expectEmit(address(gate));
        emit MaxPriceSpreadBpsSet(SPREAD_BPS, 25);
        gate.setMaxPriceSpreadBps(25);
        vm.expectEmit(address(gate));
        emit PauserChanged(pauser, bob);
        gate.setPauser(bob);
        vm.expectEmit(address(gate));
        emit AcceptedIndexSet(2, false);
        gate.setAcceptedIndex(2, false);
        assertEq(gate.acceptedIndices().length, 2);
        gate.setAcceptedIndex(6, true);
        gate.setAcceptedIndex(6, true);
        assertEq(gate.acceptedIndices().length, 3);
        vm.expectRevert(abi.encodeWithSelector(StepLockGate.StepLock__InvalidIndex.selector, STEP_INDEX));
        gate.setAcceptedIndex(STEP_INDEX, true);
        vm.expectRevert(
            abi.encodeWithSelector(StepLockGate.StepLock__ExceedsMaxFreePerBatch.selector, MAX_FREE, MAX_FREE)
        );
        gate.setMaxReservedSteps(MAX_FREE);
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
        assertEq(IPausable(address(gate)).pauser(), pauser);
    }

    function test_IStepLockGate_shape() public {
        IStepLockGate g = IStepLockGate(address(gate));
        (uint256 cap, bool lockedOut) = g.previewCap(alice, 0);
        assertEq(cap, type(uint256).max);
        assertFalse(lockedOut);
        vm.prank(address(batch));
        assertEq(g.authorize(alice, 0), type(uint256).max);
        assertEq(IStepLockGate.authorize.selector, bytes4(keccak256("authorize(address,uint256)")));
        assertEq(IStepLockGate.previewCap.selector, bytes4(keccak256("previewCap(address,uint256)")));
    }

    // =====================================================================
    // 12. Reentrancy on the lock path
    // =====================================================================

    function test_Reentrancy_compulsoryBurnCannotReenter() public {
        _enable();
        nftMinter.setBurnCallback(address(gate), abi.encodeCall(StepLockGate.settle, ()));
        vm.prank(alice);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
        (address holder,) = _lockState();
        assertEq(holder, address(0), "whole lock rolled back");
        assertEq(nft.balanceOf(alice, 1), 20);
    }

    function test_Reentrancy_burnCannotReenterAuthorize() public {
        _enable();
        nftMinter.setBurnCallback(address(gate), abi.encodeCall(StepLockGate.authorize, (alice, 0)));
        vm.prank(alice);
        vm.expectRevert(StepLockGate.StepLock__NotMinter.selector);
        nft.safeTransferFrom(alice, address(gate), 1, 1, "");
    }
}

/// @dev Holder contract that re-enters `withdraw` from its own receive hook.
contract ReentrantReceiver {
    StepLockGate internal immutable gate;

    constructor(StepLockGate g) {
        gate = g;
    }

    function lockVia(IERC1155 nft, uint256 id, uint256 amount) external {
        nft.safeTransferFrom(address(this), address(gate), id, amount, "");
    }

    function withdraw(uint256[] calldata ids) external {
        gate.withdraw(ids);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata ids, uint256[] calldata, bytes calldata)
        external
        returns (bytes4)
    {
        gate.withdraw(ids);
        return this.onERC1155BatchReceived.selector;
    }
}
