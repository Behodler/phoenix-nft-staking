// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";

import {BatchNFTMinterNudgeDiscountLockable} from "../src/BatchNFTMinterNudgeDiscountLockable.sol";
import {NudgeStreamerV2} from "../src/NudgeStreamerV2.sol";
import {StepLockGate} from "../src/StepLockGate.sol";
import {MockERC1155} from "./mocks/MockERC1155.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {MockNFTMinterV2Burnable} from "./mocks/MockNFTMinterV2Burnable.sol";
import {StepLockGateIntegrationFixture} from "./StepLockGateIntegration.t.sol";

/// @notice Drives random lock / extend / batch (holder and public) / lapse / clearLock / settle /
///         withdraw / burner-revoked sequences through the REAL lockable minter (story 043).
contract StepLockEscrowHandler is Test {
    struct Refs {
        BatchNFTMinterNudgeDiscountLockable batch;
        StepLockGate gate;
        MockERC1155 nft;
        MockNFTMinterV2Burnable burnable;
        NudgeStreamerV2 streamer;
        MockUSDC usdc;
        address owner;
        address pauser;
        address donor;
        address recipient;
    }

    Refs internal r;
    address[] internal _actors;
    address[] internal _bonus;
    uint256[] internal _zeroMins;

    uint256 public constant INITIAL = 10;

    // Ghosts.
    mapping(uint256 => uint256) public deposited;
    mapping(uint256 => uint256) public withdrawn;
    /// @dev Expected balance of `actor` for `id`: INITIAL - own deposits + own withdrawals.
    mapping(address => mapping(uint256 => uint256)) public expectedBalance;
    uint256 public claimViolations;
    uint256 public lapseViolations;
    uint256 public claims;
    uint256 public lapses;
    uint256 public locks;
    uint256 public lapsedClears;
    uint256 public liveClears;
    uint256 public clearViolations;
    // Story 045: minter pause / unpause.
    uint256 public pauses;
    uint256 public unpauses;
    uint256 public pausedClears;
    /// @dev A forfeit (lapse by batch or by `clearLock`) while the minter is paused.
    uint256 public pausedForfeitViolations;
    /// @dev A lock that was live when the minter was paused was forfeited before the holder had an
    ///      unpaused block in which it was live (or was not live at the unpause).
    uint256 public protectedForfeitViolations;
    /// @dev The holder of a lock that was live at the pause, until the first unpaused moment.
    address public protectedHolder;
    /// @dev Story 046: a NEW lock (no lock recorded before it) admitted inside the relock cooldown.
    uint256 public cooldownViolations;
    uint256 public newLocks;

    constructor(Refs memory refs, address[] memory actors_, address[] memory bonus, uint256[] memory zeroMins) {
        r = refs;
        _actors = actors_;
        _bonus = bonus;
        _zeroMins = zeroMins;
        for (uint256 i; i < actors_.length; ++i) {
            for (uint256 id = 1; id <= 3; ++id) {
                expectedBalance[actors_[i]][id] = INITIAL;
            }
        }
    }

    function actors() external view returns (address[] memory) {
        return _actors;
    }

    // ---- views used by the invariants ----

    function burned(uint256 id) public view returns (uint256 b) {
        b = INITIAL * _actors.length - r.nft.balanceOf(address(r.gate), id);
        for (uint256 i; i < _actors.length; ++i) {
            b -= r.nft.balanceOf(_actors[i], id);
        }
    }

    function _burnedAll() internal view returns (uint256 t) {
        for (uint256 id = 1; id <= 3; ++id) {
            t += burned(id);
        }
    }

    function _pendingAll() internal view returns (uint256 t) {
        for (uint256 id = 1; id <= 3; ++id) {
            t += r.gate.pendingBurn(id);
        }
    }

    function _escrowAll() internal view returns (uint256 t) {
        for (uint256 id = 1; id <= 3; ++id) {
            t += r.gate.escrowOf(id);
        }
    }

    function _owedOf(address who) internal view returns (uint256 t) {
        for (uint256 id = 1; id <= 3; ++id) {
            t += r.gate.owed(who, id);
        }
    }

    function _noLockRecorded() internal view returns (bool) {
        (address h,,) = r.gate.lockInfo();
        return h == address(0);
    }

    /// @dev Story 046: a successful NEW lock always satisfies the relock cooldown.
    function _checkCooldown(bool fresh) internal {
        if (!fresh) return;
        ++newLocks;
        uint256 ended = r.gate.lockEndedAt();
        if (ended != 0 && block.timestamp < r.gate.relockAllowedAt()) ++cooldownViolations;
    }

    // ---- actions ----

    function lockOne(uint256 actorSeed, uint256 idSeed, uint256 amtSeed) external {
        address a = _actors[actorSeed % _actors.length];
        uint256 id = 1 + (idSeed % 3);
        uint256 amt = 1 + (amtSeed % 4);
        if (r.nft.balanceOf(a, id) < amt) return;
        bool fresh = _noLockRecorded();
        vm.prank(a);
        try r.nft.safeTransferFrom(a, address(r.gate), id, amt, "") {
            deposited[id] += amt;
            expectedBalance[a][id] -= amt;
            ++locks;
            _checkCooldown(fresh);
        } catch {}
    }

    function lockMixed(uint256 actorSeed, uint256 amtSeed) external {
        address a = _actors[actorSeed % _actors.length];
        uint256 id0 = 3 - (amtSeed % 3); // vary the compulsory index
        uint256 id1 = 1 + (amtSeed % 3) == id0 ? 1 + ((amtSeed + 1) % 3) : 1 + (amtSeed % 3);
        uint256[] memory ids = new uint256[](2);
        uint256[] memory amts = new uint256[](2);
        ids[0] = id0;
        ids[1] = id1;
        amts[0] = 1 + (amtSeed % 2);
        amts[1] = 1 + ((amtSeed >> 8) % 2);
        if (r.nft.balanceOf(a, id0) < amts[0] || r.nft.balanceOf(a, id1) < amts[1]) return;
        bool fresh = _noLockRecorded();
        vm.prank(a);
        try r.nft.safeBatchTransferFrom(a, address(r.gate), ids, amts, "") {
            for (uint256 i; i < 2; ++i) {
                deposited[ids[i]] += amts[i];
                expectedBalance[a][ids[i]] -= amts[i];
            }
            ++locks;
            _checkCooldown(fresh);
        } catch {}
    }

    function stream(uint256 amtSeed, uint256 warpSeed) external {
        uint256 amt = 1e6 + (amtSeed % 60e6);
        vm.prank(r.donor);
        r.streamer.collectNudge(address(r.batch), address(r.usdc), amt);
        vm.warp(block.timestamp + 1 hours + (warpSeed % 3 days));
    }

    function warp(uint256 warpSeed) external {
        vm.warp(block.timestamp + 1 hours + (warpSeed % 2 days));
    }

    struct Snap {
        address holder;
        uint256 escrowBefore;
        uint256 owedBefore;
        uint256 consumedBefore;
        bool claim;
        bool lapse;
    }

    function batchMint(uint256 actorSeed) external {
        address a = _actors[actorSeed % _actors.length];
        (uint256 free, uint256 total,, uint256 paidCost,,,, bool lockedOut) = r.batch.previewBatchFor(a);
        if (lockedOut || free == 0) return;
        Snap memory sn = _snap(a);
        (, uint8 boost,,) = r.batch.previewBoost();
        vm.prank(a);
        try r.batch.batchMint(total, boost, r.recipient, paidCost, _bonus, _zeroMins) returns (
            uint256, uint256 delivered, uint256
        ) {
            _check(sn, delivered);
        } catch {}
    }

    function _snap(address a) internal view returns (Snap memory sn) {
        uint256 reserved;
        (sn.holder, reserved,) = r.gate.lockInfo();
        sn.escrowBefore = _escrowAll();
        sn.owedBefore = _owedOf(sn.holder);
        sn.consumedBefore = _burnedAll() + _pendingAll();
        sn.claim = sn.holder == a && r.batch.potSteps() <= reserved;
        sn.lapse = sn.holder != address(0) && !sn.claim;
    }

    function _check(Snap memory sn, uint256 delivered) internal {
        uint256 consumed = _burnedAll() + _pendingAll() - sn.consumedBefore;
        if (sn.claim) {
            ++claims;
            // k - 1 more consumed from escrow; the rest owed; never more than the free delivered.
            if (consumed != delivered - 1) ++claimViolations;
            if (_owedOf(sn.holder) - sn.owedBefore != sn.escrowBefore - (delivered - 1)) ++claimViolations;
        } else if (sn.lapse) {
            ++lapses;
            if (r.batch.paused()) ++pausedForfeitViolations;
            if (protectedHolder != address(0) && protectedHolder == sn.holder) ++protectedForfeitViolations;
            if (consumed != sn.escrowBefore) ++lapseViolations;
            if (_owedOf(sn.holder) != sn.owedBefore) ++lapseViolations;
        }
    }

    function settle() external {
        r.gate.settle();
    }

    function withdraw(uint256 actorSeed) external {
        address a = _actors[actorSeed % _actors.length];
        uint256[] memory ids = new uint256[](3);
        uint256[] memory owedNow = new uint256[](3);
        for (uint256 i; i < 3; ++i) {
            ids[i] = i + 1;
            owedNow[i] = r.gate.owed(a, i + 1);
        }
        vm.prank(a);
        try r.gate.withdraw(ids) {
            for (uint256 i; i < 3; ++i) {
                withdrawn[i + 1] += owedNow[i];
                expectedBalance[a][i + 1] += owedNow[i];
            }
        } catch {}
    }

    /// @dev Story 044: snapshot lapsed-ness before the call. A lapsed clear must forfeit the
    ///      whole escrow and refund nothing (counted into `lapseViolations`, invariant 3); a live
    ///      clear refunds the whole escrow and burns nothing more.
    ///      Story 045: a clear while the minter is paused refunds like a live clear (the holder
    ///      cannot claim), and must never forfeit (`pausedForfeitViolations`).
    function clearLock() external {
        (address h,, bool live) = r.gate.lockInfo();
        bool minterPaused = r.batch.paused();
        if (minterPaused) live = true; // story 045: paused => refund
        uint256 escrowBefore = _escrowAll();
        uint256 owedBefore = _owedOf(h);
        uint256 consumedBefore = _burnedAll() + _pendingAll();
        vm.prank(r.owner);
        try r.gate.clearLock() {
            uint256 consumed = _burnedAll() + _pendingAll() - consumedBefore;
            if (minterPaused && h != address(0)) {
                ++pausedClears;
                if (consumed != 0) ++pausedForfeitViolations;
            }
            if (h != address(0) && !live) {
                ++lapsedClears;
                if (protectedHolder != address(0) && protectedHolder == h) ++protectedForfeitViolations;
                if (_owedOf(h) != owedBefore) ++lapseViolations;
                if (consumed != escrowBefore) ++lapseViolations;
            } else if (h != address(0)) {
                ++liveClears;
                if (_owedOf(h) - owedBefore != escrowBefore) ++clearViolations;
                if (consumed != 0) ++clearViolations;
            }
            if (protectedHolder == h) protectedHolder = address(0); // the lock is gone
        } catch {}
    }

    /// @dev Story 045: the pauser pauses the minter. A lock that is LIVE now becomes protected:
    ///      it must still be live at the unpause, and nothing may forfeit it before then.
    function pauseMinter() external {
        if (r.batch.paused()) return;
        (address h,, bool live) = r.gate.lockInfo();
        vm.prank(r.pauser);
        r.batch.pause();
        ++pauses;
        if (h != address(0) && live) protectedHolder = h;
    }

    /// @dev Story 045: the hazard sequence of audit pns29l4 as one action: pause (protecting a live
    ///      lock), then let the stream run on through the pause. Separate `pauseMinter` / `stream`
    ///      calls reach it too, just rarely; this keeps the ghost rules exercised every run.
    function pauseAndStream(uint256 amtSeed, uint256 warpSeed) external {
        this.pauseMinter();
        this.stream(amtSeed, warpSeed);
    }

    /// @dev Story 045: the pauser unpauses. A protected lock must be live in this (unpaused)
    ///      block, giving the holder a block to claim in; after that it is no longer protected.
    function unpauseMinter() external {
        if (!r.batch.paused()) return;
        vm.prank(r.pauser);
        r.batch.unpause();
        ++unpauses;
        address p = protectedHolder;
        if (p != address(0)) {
            (address h,, bool live) = r.gate.lockInfo();
            if (h == p && !live) ++protectedForfeitViolations;
            protectedHolder = address(0);
        }
    }

    function toggleBurner() external {
        r.burnable.setAuthorizedBurner(address(r.gate), !r.burnable.authorizedBurners(address(r.gate)));
    }
}

/// @title StepLockGate — escrow invariants (story 043)
/// @notice (1) per id, `balanceOf(gate) == escrow + pendingBurn + totalOwed`;
///         (2) deposited == burned + escrow + pending + owed + withdrawn;
///         (3) a claim never burns more than the `free` it delivered, and a lapse refunds nothing,
///             whether a public batch or `clearLock` ends it (story 044);
///         (4) no actor's balance ever decreases except by their own transfers into the gate;
///         (5) story 045: no forfeit happens while the minter is paused, and no lock that was live
///             when the minter was paused is forfeited before the holder has had an unpaused block in
///             which it was live.
/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 60
/// forge-config: default.invariant.fail-on-revert = false
contract StepLockGateEscrowInvariantTest is StepLockGateIntegrationFixture {
    StepLockEscrowHandler internal handler;
    address internal third = makeAddr("third");

    function setUp() public override {
        super.setUp();
        usds.mint(third, CALLER_USDS);
        vm.prank(third);
        usds.approve(address(batch), type(uint256).max);
        for (uint256 id = 1; id <= 3; ++id) {
            nft.mint(third, id, 10);
        }
        address[] memory actors = new address[](3);
        actors[0] = holder;
        actors[1] = other;
        actors[2] = third;

        StepLockEscrowHandler.Refs memory refs = StepLockEscrowHandler.Refs({
            batch: batch,
            gate: gate,
            nft: nft,
            burnable: burnable,
            streamer: streamer,
            usdc: usdc,
            owner: owner,
            pauser: pauser,
            donor: donor,
            recipient: recipient
        });
        handler = new StepLockEscrowHandler(refs, actors, _bonusTokens(), _zeros());
        // The handler toggles the burner right on the (permissionless) mock.
        targetContract(address(handler));
    }

    function invariant_1_perIdAccounting() public view {
        for (uint256 id = 1; id <= 3; ++id) {
            (uint256 bal, uint256 acc) = gate.accounting(id);
            assertEq(bal, acc, "balance == escrow + pendingBurn + totalOwed");
        }
    }

    function invariant_2_conservation() public view {
        for (uint256 id = 1; id <= 3; ++id) {
            uint256 rhs = handler.burned(id) + gate.escrowOf(id) + gate.pendingBurn(id) + gate.totalOwed(id)
                + handler.withdrawn(id);
            assertEq(handler.deposited(id), rhs, "deposited == burned + escrow + pending + owed + withdrawn");
        }
    }

    function invariant_3_claimAndLapseAccounting() public view {
        assertEq(handler.claimViolations(), 0, "a claim burns exactly its free, never more");
        assertEq(handler.lapseViolations(), 0, "a lapse forfeits all and refunds nothing (batch or clearLock)");
        assertEq(handler.clearViolations(), 0, "clearLock of a live lock refunds the whole escrow");
    }

    function invariant_5_pauseNeverForfeitsAClaimableLock() public view {
        assertEq(handler.pausedForfeitViolations(), 0, "no forfeit while the minter is paused");
        assertEq(
            handler.protectedForfeitViolations(), 0, "a lock live at the pause is live at the unpause, never forfeited before"
        );
    }

    function invariant_4_balancesMoveOnlyByOwnTransfers() public view {
        address[] memory a = handler.actors();
        for (uint256 i; i < a.length; ++i) {
            for (uint256 id = 1; id <= 3; ++id) {
                assertEq(nft.balanceOf(a[i], id), handler.expectedBalance(a[i], id), "actor balance");
            }
        }
    }

    /// @dev Story 046: a new lock is admitted only once `lockEndedAt == 0` or the cooldown has run.
    function invariant_6_newLockRespectsRelockCooldown() public view {
        assertEq(handler.cooldownViolations(), 0, "a new lock inside the relock cooldown");
    }

    function invariant_escrowMatchesLock() public view {
        (address h, uint256 reserved,) = gate.lockInfo();
        uint256 e;
        for (uint256 id = 1; id <= 3; ++id) {
            e += gate.escrowOf(id);
        }
        if (h == address(0)) assertEq(e, 0, "no lock, no escrow");
        else assertEq(e, reserved - 1, "escrow == reserved - 1");
    }
}
