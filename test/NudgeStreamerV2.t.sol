// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {NudgeStreamerV2, IMultiTokenNudgeWhitelist} from "../src/NudgeStreamerV2.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockNudgeDonor} from "./mocks/MockNudgeDonor.sol";
import {MockFeeOnTransferERC20} from "./mocks/MockFeeOnTransferERC20.sol";
import {MockDonatingOnPullERC20} from "./mocks/MockDonatingOnPullERC20.sol";

/// @notice Minimal ERC20 with a configurable `decimals()`, used for the
///         USDC-like (6-dp) accrual test.
contract MockERC20DecimalsV2 is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Mock MultiToken batchMinter exposing only the whitelist membership
///         view the streamer's `registerStream` relies on. Doubles as a
///         concrete batchMinter address in `pullPendingStream` tests.
contract MockWhitelistBatchMinterV2 is IMultiTokenNudgeWhitelist {
    mapping(address => bool) private _whitelisted;

    function setNudge(address token, bool allowed) external {
        _whitelisted[token] = allowed;
    }

    function isNudgeToken(address token) external view override returns (bool) {
        return _whitelisted[token];
    }

    /// @dev Lets the mock (acting as a batchMinter) flush its own stream.
    function pull(NudgeStreamerV2 streamer, address token) external {
        streamer.pullPendingStream(token);
    }
}

/// @notice ERC20 whose `transfer` reenters `NudgeStreamerV2.pullPendingStream`
///         to prove the `nonReentrant` guard is wired.
contract MockReentrantStreamTokenV2 is ERC20 {
    NudgeStreamerV2 public streamer;
    bool public armed;

    constructor() ERC20("Reentrant", "RE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(NudgeStreamerV2 streamer_) external {
        streamer = streamer_;
        armed = true;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (armed) {
            armed = false;
            streamer.pullPendingStream(address(this));
        }
        return super.transfer(to, value);
    }
}

contract NudgeStreamerV2Test is Test {
    NudgeStreamerV2 internal streamer;
    MockWhitelistBatchMinterV2 internal batchMinter;
    MockERC20 internal token;
    MockNudgeDonor internal donor;

    address internal owner = makeAddr("streamerOwner");
    address internal notOwner = makeAddr("notOwner");

    uint256 internal constant DURATION = 1000;
    uint256 internal constant PRECISION = 1e18;

    event StreamRegistered(
        address indexed batchMinter, address indexed token, uint256 duration, uint256 rewardPerSecond
    );
    event Streamed(address indexed batchMinter, address indexed token, uint256 amount);
    event NudgeCollected(
        address indexed batchMinter,
        address indexed token,
        address indexed donor,
        uint256 amount,
        uint256 rewardPerSecond
    );

    function setUp() public {
        streamer = new NudgeStreamerV2(owner);
        batchMinter = new MockWhitelistBatchMinterV2();
        token = new MockERC20("Reward", "RWD");
        donor = new MockNudgeDonor();

        batchMinter.setNudge(address(token), true);
    }

    // ---- helpers ----

    function _register(uint256 duration) internal {
        vm.prank(owner);
        streamer.registerStream(address(batchMinter), address(token), duration);
    }

    /// @dev Fund `donor` and deposit `amount` into the (batchMinter, token) buffer.
    function _donate(uint256 amount) internal {
        token.mint(address(donor), amount);
        donor.donate(address(streamer), address(batchMinter), address(token), amount);
    }

    function _streamState(address bm, address tok)
        internal
        view
        returns (uint256 duration, uint256 buffer, uint256 rewardPerSecond, uint256 lastUpdate)
    {
        (duration, buffer, rewardPerSecond, lastUpdate) = streamer.streams(bm, tok);
    }

    // =====================================================================
    // registerStream
    // =====================================================================

    function test_registerStream_succeedsAndEmits() public {
        vm.expectEmit(true, true, false, true, address(streamer));
        emit StreamRegistered(address(batchMinter), address(token), DURATION, 0);

        _register(DURATION);

        (uint256 duration,, uint256 rate, uint256 lastUpdate) = _streamState(address(batchMinter), address(token));
        assertEq(duration, DURATION, "duration stored");
        assertEq(rate, 0, "rate zero with empty buffer");
        assertEq(lastUpdate, block.timestamp, "lastUpdate set to now");
    }

    function test_registerStream_revertsForNonWhitelistedToken() public {
        MockERC20 other = new MockERC20("Other", "OTH");
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                NudgeStreamerV2.NudgeStreamer__NotWhitelisted.selector, address(batchMinter), address(other)
            )
        );
        streamer.registerStream(address(batchMinter), address(other), DURATION);
    }

    function test_registerStream_revertsForNonMultiTokenTarget() public {
        // A plain ERC20 does not implement `isNudgeToken`; the staticcall reverts.
        MockERC20 notABatchMinter = new MockERC20("NotBM", "NBM");
        vm.prank(owner);
        vm.expectRevert();
        streamer.registerStream(address(notABatchMinter), address(token), DURATION);
    }

    function test_registerStream_revertsForZeroDuration() public {
        vm.prank(owner);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__ZeroDuration.selector);
        streamer.registerStream(address(batchMinter), address(token), 0);
    }

    function test_registerStream_revertsForNonOwner() public {
        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, notOwner));
        streamer.registerStream(address(batchMinter), address(token), DURATION);
    }

    function test_registerStream_reRegisterSettlesOldAccrualFirst() public {
        _register(DURATION);
        _donate(1000);

        vm.warp(block.timestamp + DURATION / 2); // half accrued

        uint256 bmBefore = token.balanceOf(address(batchMinter));

        // Re-register with a new (shorter) window; the 500 accrued so far must
        // settle to the batchMinter at the OLD rate before the recompute.
        vm.prank(owner);
        streamer.registerStream(address(batchMinter), address(token), DURATION / 2);

        assertEq(token.balanceOf(address(batchMinter)) - bmBefore, 500, "old accrual settled on re-register");

        (uint256 duration, uint256 buffer, uint256 rate,) = _streamState(address(batchMinter), address(token));
        assertEq(duration, DURATION / 2, "new duration stored");
        assertEq(buffer, 500, "buffer is the un-streamed remainder");
        assertEq(rate, (500 * PRECISION) / (DURATION / 2), "rate recomputed over new window");
    }

    // =====================================================================
    // collectNudge
    // =====================================================================

    function test_collectNudge_depositRecomputesRate() public {
        _register(DURATION);

        uint256 amount = 1000;
        token.mint(address(donor), amount);

        vm.expectEmit(true, true, true, true, address(streamer));
        emit NudgeCollected(
            address(batchMinter), address(token), address(donor), amount, (amount * PRECISION) / DURATION
        );

        donor.donate(address(streamer), address(batchMinter), address(token), amount);

        (, uint256 buffer, uint256 rate,) = _streamState(address(batchMinter), address(token));
        assertEq(buffer, amount, "buffer credited");
        assertEq(rate, (amount * PRECISION) / DURATION, "rate recomputed on deposit");
    }

    function test_collectNudge_settlesAccruedToRecipientBeforeDeposit() public {
        _register(DURATION);
        _donate(1000); // rate = 1000*1e18/1000 = 1e18 per sec

        vm.warp(block.timestamp + DURATION / 2); // 500 accrued

        uint256 bmBefore = token.balanceOf(address(batchMinter));

        _donate(1000); // second deposit settles the 500 first

        assertEq(token.balanceOf(address(batchMinter)) - bmBefore, 500, "accrued settled to recipient at old rate");

        (, uint256 buffer, uint256 rate,) = _streamState(address(batchMinter), address(token));
        assertEq(buffer, 1500, "buffer = remainder 500 + new 1000");
        assertEq(rate, (1500 * PRECISION) / DURATION, "rate recomputed against new buffer");
    }

    function test_collectNudge_revertsWhenUnregistered() public {
        token.mint(address(donor), 1000);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__NotRegistered.selector);
        donor.donate(address(streamer), address(batchMinter), address(token), 1000);
    }

    function test_collectNudge_revertsForZeroAmount() public {
        _register(DURATION);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__ZeroAmount.selector);
        donor.donate(address(streamer), address(batchMinter), address(token), 0);
    }

    // =====================================================================
    // Linear accrual + pendingStream
    // =====================================================================

    function test_linearAccrual_pendingMatchesElapsedFraction() public {
        _register(DURATION);
        _donate(1000);

        uint256 t0 = block.timestamp;

        vm.warp(t0 + 250);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 250, "25% elapsed");

        vm.warp(t0 + 500);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 500, "50% elapsed");

        vm.warp(t0 + 999);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 999, "99.9% elapsed");
    }

    function test_pendingStream_matchesSettledAmount() public {
        _register(DURATION);
        _donate(1000);

        vm.warp(block.timestamp + 300);

        uint256 pending = streamer.pendingStream(address(batchMinter), address(token));
        assertEq(pending, 300, "pending computed");

        uint256 bmBefore = token.balanceOf(address(batchMinter));
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        assertEq(token.balanceOf(address(batchMinter)) - bmBefore, pending, "settled equals prior pending");
    }

    function test_pendingStream_zeroForUnregistered() public view {
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 0, "unregistered -> 0");
    }

    // =====================================================================
    // min(..., buffer) cap
    // =====================================================================

    function test_settle_cappedByBufferAtFullDuration() public {
        _register(DURATION);
        _donate(1000);

        vm.warp(block.timestamp + DURATION); // exactly full window
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 1000, "full buffer at duration");
    }

    function test_settle_cappedByBufferBeyondDuration() public {
        _register(DURATION);
        _donate(1000);

        vm.warp(block.timestamp + DURATION * 10); // far past the window

        assertEq(
            streamer.pendingStream(address(batchMinter), address(token)), 1000, "capped at buffer, no over-accrual"
        );

        uint256 bmBefore = token.balanceOf(address(batchMinter));
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        assertEq(token.balanceOf(address(batchMinter)) - bmBefore, 1000, "transfers only what it holds");
        (, uint256 buffer,,) = _streamState(address(batchMinter), address(token));
        assertEq(buffer, 0, "buffer fully drained, not negative");
    }

    // =====================================================================
    // Dust rounds to protocol
    // =====================================================================

    function test_dust_roundsToProtocol() public {
        _register(DURATION);
        _donate(100); // rate = 100*1e18/1000 = 1e17 (0.1 unit/sec)

        uint256 t0 = block.timestamp;

        // Below 10 seconds the floored accrual is 0 — the sub-unit dust stays in
        // the buffer (protocol's favour), it is never rounded out to the recipient.
        vm.warp(t0 + 5);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 0, "0.5 unit floors to 0");

        uint256 bmBefore = token.balanceOf(address(batchMinter));
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));
        assertEq(token.balanceOf(address(batchMinter)), bmBefore, "no dust leaked to recipient");
        (, uint256 buffer,,) = _streamState(address(batchMinter), address(token));
        assertEq(buffer, 100, "dust retained in buffer");

        // Dust is not lost: the earlier zero-settle pull advanced `lastUpdate`
        // (extending the tail slightly), but the full buffer still streams out
        // — it is retained, never forfeited. Warp past the window; the buffer
        // cap confirms the entire 100 is claimable.
        vm.warp(t0 + DURATION * 2);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 100, "all dust eventually streams");
    }

    // =====================================================================
    // pullPendingStream
    // =====================================================================

    function test_pullPendingStream_noopWhenUnregistered() public {
        // msg.sender = an unregistered batchMinter; must not revert, must move nothing.
        uint256 balBefore = token.balanceOf(address(batchMinter));
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token)); // duration == 0 -> early return
        assertEq(token.balanceOf(address(batchMinter)), balBefore, "no-op, no transfer");
    }

    function test_pullPendingStream_transfersToCallingBatchMinter() public {
        _register(DURATION);
        _donate(1000);

        vm.warp(block.timestamp + 400);

        // The recipient is the CALLER (msg.sender), not an argument.
        uint256 bmBefore = token.balanceOf(address(batchMinter));

        vm.expectEmit(true, true, false, true, address(streamer));
        emit Streamed(address(batchMinter), address(token), 400);

        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        assertEq(token.balanceOf(address(batchMinter)) - bmBefore, 400, "streamed to msg.sender");

        (, uint256 buffer,, uint256 lastUpdate) = _streamState(address(batchMinter), address(token));
        assertEq(buffer, 600, "buffer reduced by settled");
        assertEq(lastUpdate, block.timestamp, "lastUpdate advanced");
    }

    function test_pullPendingStream_doesNotRecomputeRate() public {
        _register(DURATION);
        _donate(1000);
        (,, uint256 rateBefore,) = _streamState(address(batchMinter), address(token));

        vm.warp(block.timestamp + 500);
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        (,, uint256 rateAfter,) = _streamState(address(batchMinter), address(token));
        assertEq(rateAfter, rateBefore, "flush must NOT reset the streaming window");

        // Because the window was not reset, the remaining 500 drains over the
        // remaining 500 seconds — i.e. depletion completes at the original t0+DURATION.
        vm.warp(block.timestamp + 500);
        assertEq(
            streamer.pendingStream(address(batchMinter), address(token)), 500, "remainder drains on original schedule"
        );
    }

    // =====================================================================
    // Reentrancy guard
    // =====================================================================

    function test_pullPendingStream_reentrancyGuarded() public {
        MockReentrantStreamTokenV2 evil = new MockReentrantStreamTokenV2();
        MockWhitelistBatchMinterV2 bm = new MockWhitelistBatchMinterV2();
        bm.setNudge(address(evil), true);

        vm.prank(owner);
        streamer.registerStream(address(bm), address(evil), DURATION);

        // Seed the buffer directly (donor path), then arm the reentry.
        evil.mint(address(this), 1000);
        evil.approve(address(streamer), 1000);
        // Deposit via collectNudge as this contract (a "donor").
        streamer.collectNudge(address(bm), address(evil), 1000);

        vm.warp(block.timestamp + 500); // 500 accrued -> settle will transfer
        evil.arm(streamer);

        // bm flushes; the settle transfer reenters pullPendingStream and trips the guard.
        vm.prank(address(bm));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        streamer.pullPendingStream(address(evil));
    }

    // =====================================================================
    // 6-decimal (USDC-like) scaling — native units, no decimal normalization
    // =====================================================================

    function test_sixDecimalToken_subUnitPerSecondRatePreserved() public {
        MockERC20DecimalsV2 usdc = new MockERC20DecimalsV2("USD Coin", "USDC", 6);
        MockWhitelistBatchMinterV2 bm = new MockWhitelistBatchMinterV2();
        bm.setNudge(address(usdc), true);

        assertEq(usdc.decimals(), 6, "6-dp token");

        // 100 USDC = 100e6 native units, streamed over 2e8 seconds.
        // rate = 1e8 * 1e18 / 2e8 = 5e17 scaled = 0.5 native-unit/sec (SUB-UNIT).
        // Without the 1e18 scaling, buffer/duration = 1e8/2e8 = 0 and NOTHING
        // would ever accrue.
        uint256 amount = 100e6;
        uint256 duration = 2e8;

        vm.prank(owner);
        streamer.registerStream(address(bm), address(usdc), duration);

        usdc.mint(address(this), amount);
        usdc.approve(address(streamer), amount);
        streamer.collectNudge(address(bm), address(usdc), amount);

        (,, uint256 rate,) = _streamState(address(bm), address(usdc));
        assertEq(rate, 5e17, "sub-unit-per-second rate retained via 1e18 scaling");

        uint256 t0 = block.timestamp;

        // 1 second -> 0.5 unit -> floors to 0 (dust withheld).
        vm.warp(t0 + 1);
        assertEq(streamer.pendingStream(address(bm), address(usdc)), 0, "0.5 native unit floors to 0");

        // 2 seconds -> exactly 1 native unit (no decimal normalization).
        vm.warp(t0 + 2);
        assertEq(streamer.pendingStream(address(bm), address(usdc)), 1, "exactly 1 native unit after 2s");

        // Full window -> entire 100 USDC in native units, capped by buffer.
        vm.warp(t0 + duration);
        assertEq(streamer.pendingStream(address(bm), address(usdc)), amount, "full 100e6 native units");

        // And it actually transfers 100e6 native units to the batchMinter.
        uint256 bmBefore = usdc.balanceOf(address(bm));
        vm.prank(address(bm));
        streamer.pullPendingStream(address(usdc));
        assertEq(usdc.balanceOf(address(bm)) - bmBefore, amount, "streamed native units, no normalization");
    }

    // =====================================================================
    // M-01 — the buffer is credited with what was RECEIVED, not what was sent
    //
    // NOTE ON `MockFeeOnTransferERC20` REUSE. That mock was introduced as the
    // `docs/multi-token-nudge.md` §4.4 witness for a DIFFERENT contract and a
    // DIFFERENT property: reward DELIVERY out of `BatchNFTMinter*`, where
    // `minRewards[i]` is a floor on the pre-transfer balance and under-delivery
    // to `recipient` is documented-not-defended. The tests below are about
    // custody CREDIT into `NudgeStreamerV2`, which IS defended. The streamer
    // holds a single pooled balance per token across every
    // `(batchMinter, token)` pair while `_accrued`'s cap is per stream, so an
    // over-credit on one pair silently consumes a sibling pair's backing. The
    // measurement mirrors the house pattern at
    // `BatchNFTMinterMultiToken.sol:584-611`. Reusing the same adversary at a
    // second site is not a contradiction of §4.4.
    // =====================================================================

    uint256 internal constant TAXED_BPS = 500; // 5%
    uint256 internal constant BIG_DONATION = 100_000e18;

    /// @dev Deploy a taxed token, whitelist it on a fresh batchMinter, and
    ///      register a `DURATION` stream for the pair.
    function _registerTaxed(uint256 feeBps)
        internal
        returns (MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm)
    {
        taxed = new MockFeeOnTransferERC20("Taxed", "TAX", feeBps);
        bm = new MockWhitelistBatchMinterV2();
        bm.setNudge(address(taxed), true);
        vm.prank(owner);
        streamer.registerStream(address(bm), address(taxed), DURATION);
    }

    /// @dev Fund the donor (mint is untaxed) and donate through `collectNudge`.
    function _donateTaxed(MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm, uint256 amount) internal {
        taxed.mint(address(donor), amount);
        donor.donate(address(streamer), address(bm), address(taxed), amount);
    }

    /// @notice M-01, case A. A 5%-taxed donation of 100_000e18 delivers only
    ///         95_000e18 into custody. The buffer must credit the receipt, not
    ///         the request: against the pre-fix code this asserted
    ///         `buffer == 100_000e18` while custody was 95_000e18, which is the
    ///         over-credit the finding names.
    function test_collectNudge_taxedTokenCreditsMeasuredReceipt() public {
        (MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm) = _registerTaxed(TAXED_BPS);
        _donateTaxed(taxed, bm, BIG_DONATION);

        uint256 expectedCustody = BIG_DONATION - (BIG_DONATION * TAXED_BPS) / 10_000;

        (, uint256 buffer, uint256 rate,) = _streamState(address(bm), address(taxed));
        assertEq(taxed.balanceOf(address(streamer)), expectedCustody, "custody is the post-tax receipt");
        assertEq(buffer, expectedCustody, "buffer credits the amount RECEIVED, not the amount sent");
        assertEq(rate, (expectedCustody * PRECISION) / DURATION, "rate follows the corrected credit");
    }

    /// @notice The snapshot must be taken AFTER `_settle`, not at function
    ///         entry. `_settle`'s outbound transfer moves the streamer's
    ///         balance mid-call, so an entry snapshot measures the settle and
    ///         the pull together and mis-credits the buffer.
    function test_collectNudge_snapshotIsTakenAfterSettleNotAtEntry() public {
        (MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm) = _registerTaxed(TAXED_BPS);
        _donateTaxed(taxed, bm, BIG_DONATION);

        uint256 firstReceipt = BIG_DONATION - (BIG_DONATION * TAXED_BPS) / 10_000; // 95_000e18

        // Half the window elapses, so the second donation settles half the
        // first receipt outbound before it pulls anything in.
        vm.warp(block.timestamp + DURATION / 2);
        uint256 settled = firstReceipt / 2;
        assertEq(streamer.pendingStream(address(bm), address(taxed)), settled, "half the first receipt accrued");

        _donateTaxed(taxed, bm, BIG_DONATION);

        // Correct: remainder + the second receipt, measured across the pull only.
        // A function-entry snapshot would instead net the outbound settle
        // against the inbound pull and credit `firstReceipt - settled` here.
        (, uint256 buffer,,) = _streamState(address(bm), address(taxed));
        assertEq(buffer, (firstReceipt - settled) + firstReceipt, "credit measures the pull, not the settle");
        assertEq(taxed.balanceOf(address(streamer)), buffer, "buffer still exactly backed by custody");
    }

    /// @notice A fee-free token is credited byte-identically to the pre-fix
    ///         behaviour: measuring must not regress honest tokens.
    function test_collectNudge_feeFreeTokenCreditUnchanged() public {
        (MockFeeOnTransferERC20 clean, MockWhitelistBatchMinterV2 bm) = _registerTaxed(0);
        _donateTaxed(clean, bm, BIG_DONATION);

        (, uint256 buffer, uint256 rate,) = _streamState(address(bm), address(clean));
        assertEq(buffer, BIG_DONATION, "no fee -> credit is the full amount");
        assertEq(rate, (BIG_DONATION * PRECISION) / DURATION, "rate identical to the pre-fix derivation");
        assertEq(clean.balanceOf(address(streamer)), BIG_DONATION, "custody matches the buffer exactly");
    }

    /// @notice A token that pushes a third party's balance INTO the streamer
    ///         during the pull must not inflate the credit. The credit is
    ///         `min(received, amount)`; the surplus stays uncredited idle
    ///         balance, which is protocol-favourable.
    function test_collectNudge_donationDuringPullCannotInflateCredit() public {
        MockDonatingOnPullERC20 pushy = new MockDonatingOnPullERC20("Pushy", "PSH");
        MockWhitelistBatchMinterV2 bm = new MockWhitelistBatchMinterV2();
        bm.setNudge(address(pushy), true);
        vm.prank(owner);
        streamer.registerStream(address(bm), address(pushy), DURATION);

        address thirdParty = makeAddr("thirdParty");
        uint256 surplus = 7_000e18;
        pushy.mint(thirdParty, surplus);
        pushy.setDonation(thirdParty, surplus);

        pushy.mint(address(donor), BIG_DONATION);
        donor.donate(address(streamer), address(bm), address(pushy), BIG_DONATION);

        (, uint256 buffer, uint256 rate,) = _streamState(address(bm), address(pushy));
        assertEq(buffer, BIG_DONATION, "credit capped at the amount sent");
        assertEq(rate, (BIG_DONATION * PRECISION) / DURATION, "rate derived from the capped credit");
        assertEq(
            pushy.balanceOf(address(streamer)), BIG_DONATION + surplus, "surplus is held but deliberately uncredited"
        );
    }

    /// @notice A 100%-fee token delivers nothing from a non-zero `amount`.
    ///         That is a distinct operator mistake from passing `amount == 0`,
    ///         so it gets its own error.
    function test_collectNudge_revertsWhenNothingIsReceived() public {
        (MockFeeOnTransferERC20 confiscatory, MockWhitelistBatchMinterV2 bm) = _registerTaxed(10_000);
        confiscatory.mint(address(donor), BIG_DONATION);

        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__ZeroReceived.selector);
        donor.donate(address(streamer), address(bm), address(confiscatory), BIG_DONATION);
    }

    /// @notice `NudgeCollected.amount` carries the CREDITED receipt, which is
    ///         the value `rewardPerSecond` is derived from. No fifth field is
    ///         added — that would be an event-ABI break for downstream indexers.
    function test_collectNudge_emitsReceivedAmountAndConsistentRate() public {
        (MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm) = _registerTaxed(TAXED_BPS);
        taxed.mint(address(donor), BIG_DONATION);

        uint256 received = BIG_DONATION - (BIG_DONATION * TAXED_BPS) / 10_000;

        vm.expectEmit(true, true, true, true, address(streamer));
        emit NudgeCollected(address(bm), address(taxed), address(donor), received, (received * PRECISION) / DURATION);

        donor.donate(address(streamer), address(bm), address(taxed), BIG_DONATION);

        (,, uint256 rate,) = _streamState(address(bm), address(taxed));
        assertEq(rate, (received * PRECISION) / DURATION, "emitted rate matches stored rate");
    }

    /// @notice Across N donations of a taxed token the buffer tracks pooled
    ///         custody rather than drifting further above it with each top-up.
    function test_collectNudge_taxedMultiDonationBufferTracksCustody() public {
        (MockFeeOnTransferERC20 taxed, MockWhitelistBatchMinterV2 bm) = _registerTaxed(TAXED_BPS);

        for (uint256 i = 0; i < 4; i++) {
            _donateTaxed(taxed, bm, BIG_DONATION);
            (, uint256 buffer,,) = _streamState(address(bm), address(taxed));
            assertEq(buffer, taxed.balanceOf(address(streamer)), "buffer never exceeds pooled custody");
        }
    }

    // =====================================================================
    // totalStreamed — cumulative settle counter (story 038, audit run 29 H-01)
    // =====================================================================

    function _total(address bm, address tok) internal view returns (uint256) {
        return streamer.totalStreamed(bm, tok);
    }

    function test_totalStreamed_zeroInitially() public {
        _register(DURATION);
        assertEq(_total(address(batchMinter), address(token)), 0);
    }

    function test_totalStreamed_incrementsOnPullPendingStream() public {
        _register(DURATION);
        _donate(1000);
        vm.warp(block.timestamp + 400);

        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        assertEq(_total(address(batchMinter), address(token)), 400, "counts the flushed settle");
        assertEq(token.balanceOf(address(batchMinter)), 400, "counter equals what was transferred");
    }

    /// A donor (not the batchMinter) calling `collectNudge` settles accrued stream TO the
    /// batchMinter before depositing. That settle must be counted too.
    function test_totalStreamed_incrementsOnThirdPartyCollectNudgeSettle() public {
        _register(DURATION);
        _donate(1000);
        vm.warp(block.timestamp + 250);

        address thirdParty = makeAddr("thirdParty");
        token.mint(thirdParty, 1);
        vm.startPrank(thirdParty);
        token.approve(address(streamer), 1);
        streamer.collectNudge(address(batchMinter), address(token), 1);
        vm.stopPrank();

        assertEq(_total(address(batchMinter), address(token)), 250, "third-party settle counted");
        assertEq(token.balanceOf(address(batchMinter)), 250);
    }

    function test_totalStreamed_incrementsOnRegisterStreamReRegisterSettle() public {
        _register(DURATION);
        _donate(1000);
        vm.warp(block.timestamp + 300);

        _register(DURATION * 2); // settles 300 at the OLD rate first

        assertEq(_total(address(batchMinter), address(token)), 300, "owner re-register settle counted");
        assertEq(token.balanceOf(address(batchMinter)), 300);
    }

    function test_totalStreamed_unchangedWhenNothingAccrued() public {
        _register(DURATION);
        _donate(1000);

        // Same block: nothing has accrued.
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));
        assertEq(_total(address(batchMinter), address(token)), 0, "no accrual, no count");

        // Unregistered pair is a no-op as well.
        MockERC20 other = new MockERC20("Other", "OTH");
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(other));
        assertEq(_total(address(batchMinter), address(other)), 0);
    }

    function test_totalStreamed_isPerMinterAndPerToken() public {
        MockWhitelistBatchMinterV2 bm2 = new MockWhitelistBatchMinterV2();
        MockERC20 token2 = new MockERC20("Reward2", "RW2");
        bm2.setNudge(address(token), true);
        batchMinter.setNudge(address(token2), true);

        vm.startPrank(owner);
        streamer.registerStream(address(batchMinter), address(token), DURATION);
        streamer.registerStream(address(bm2), address(token), DURATION);
        streamer.registerStream(address(batchMinter), address(token2), DURATION);
        vm.stopPrank();

        token.mint(address(donor), 3000);
        donor.donate(address(streamer), address(batchMinter), address(token), 1000);
        donor.donate(address(streamer), address(bm2), address(token), 2000);
        token2.mint(address(donor), 4000);
        donor.donate(address(streamer), address(batchMinter), address(token2), 4000);

        vm.warp(block.timestamp + 500);
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));

        assertEq(_total(address(batchMinter), address(token)), 500);
        assertEq(_total(address(bm2), address(token)), 0, "sibling minter on same token untouched");
        assertEq(_total(address(batchMinter), address(token2)), 0, "same minter, other token untouched");

        vm.prank(address(bm2));
        streamer.pullPendingStream(address(token));
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token2));
        assertEq(_total(address(bm2), address(token)), 1000);
        assertEq(_total(address(batchMinter), address(token2)), 2000);
    }

    function test_totalStreamed_neverDecreasesAcrossFullDrain() public {
        _register(DURATION);
        _donate(1000);
        uint256 last;
        for (uint256 i = 0; i < 6; i++) {
            vm.warp(block.timestamp + 300);
            vm.prank(address(batchMinter));
            streamer.pullPendingStream(address(token));
            uint256 t = _total(address(batchMinter), address(token));
            assertGe(t, last, "monotone");
            last = t;
        }
        assertEq(last, 1000, "whole buffer counted once drained");
        assertEq(token.balanceOf(address(batchMinter)), 1000);
    }

    /// Fuzz: over an arbitrary mix of donations, third-party settles, flushes and re-registers
    /// across two minters on one token, the sum of `totalStreamed` equals the total amount the
    /// streamer transferred out, and each minter's counter equals its own receipts.
    function testFuzz_totalStreamed_sumEqualsTransferredOut(uint256 seed) public {
        MockWhitelistBatchMinterV2 bm2 = new MockWhitelistBatchMinterV2();
        bm2.setNudge(address(token), true);
        vm.startPrank(owner);
        streamer.registerStream(address(batchMinter), address(token), DURATION);
        streamer.registerStream(address(bm2), address(token), DURATION);
        vm.stopPrank();

        address[2] memory bms = [address(batchMinter), address(bm2)];
        uint256 minted;
        for (uint256 i = 0; i < 24; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            address bm = bms[r & 1];
            uint256 action = (r >> 1) % 4;
            vm.warp(block.timestamp + ((r >> 8) % 400));
            if (action == 0) {
                uint256 amt = 1 + ((r >> 32) % 1e9);
                token.mint(address(donor), amt);
                minted += amt;
                donor.donate(address(streamer), bm, address(token), amt);
            } else if (action == 1) {
                vm.prank(bm);
                streamer.pullPendingStream(address(token));
            } else if (action == 2) {
                vm.prank(owner);
                streamer.registerStream(bm, address(token), 1 + ((r >> 64) % (2 * DURATION)));
            } else {
                // third-party 1-wei collectNudge settle
                token.mint(address(this), 1);
                minted += 1;
                token.approve(address(streamer), 1);
                streamer.collectNudge(bm, address(token), 1);
            }
        }

        uint256 outA = token.balanceOf(address(batchMinter));
        uint256 outB = token.balanceOf(address(bm2));
        assertEq(_total(address(batchMinter), address(token)), outA, "minter A counter == receipts");
        assertEq(_total(address(bm2), address(token)), outB, "minter B counter == receipts");
        assertEq(outA + outB + token.balanceOf(address(streamer)), minted, "conservation");
    }

    // =====================================================================
    // Story 040 (audit run 30 M-01 pns30m1, guards b/d; also pns30l1):
    // restart minimum, hasStream registry flag, owner rescues.
    // =====================================================================

    event MinRestartSet(address indexed token, uint256 minRestart);
    event StreamRescued(address indexed batchMinter, address indexed token, address indexed to, uint256 amount);
    event ERC20Rescued(address indexed token, address indexed to, uint256 amount);

    uint256 internal constant MIN_RESTART = 1e6; // 1 USDC in native units
    address internal rescueTo = makeAddr("rescueTo");

    function _setMinRestart(address tok, uint256 amount) internal {
        vm.prank(owner);
        streamer.setMinRestart(tok, amount);
    }

    function _rate() internal view returns (uint256 rate) {
        (,, rate,) = _streamState(address(batchMinter), address(token));
    }

    function _buffer() internal view returns (uint256 buffer) {
        (, buffer,,) = _streamState(address(batchMinter), address(token));
    }

    // ---- guard (b): restart minimum ----

    function test_minRestart_defaultsToZero() public view {
        assertEq(streamer.minRestart(address(token)), 0);
    }

    function test_setMinRestart_ownerOnlyAndEmits() public {
        vm.prank(notOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, notOwner));
        streamer.setMinRestart(address(token), MIN_RESTART);

        vm.expectEmit(true, false, false, true, address(streamer));
        emit MinRestartSet(address(token), MIN_RESTART);
        _setMinRestart(address(token), MIN_RESTART);
        assertEq(streamer.minRestart(address(token)), MIN_RESTART);
    }

    function test_collectNudge_subMinimumDepositCreditsBufferWithoutRestart() public {
        _register(DURATION);
        _setMinRestart(address(token), MIN_RESTART);
        _donate(10e6); // >= min: starts the stream, rate = 1e4/s
        uint256 rateBefore = _rate();
        assertEq(rateBefore, (10e6 * PRECISION) / DURATION);

        vm.warp(block.timestamp + 100); // 1e6 accrued
        uint256 heldBefore = token.balanceOf(address(streamer));
        _donate(MIN_RESTART - 1);

        assertEq(_rate(), rateBefore, "sub-minimum deposit does not restart the window");
        assertEq(_buffer(), 10e6 - 1e6 + (MIN_RESTART - 1), "sub-minimum deposit credited in full");
        assertEq(token.balanceOf(address(batchMinter)), 1e6, "accrued still settled at the old rate");
        assertEq(token.balanceOf(address(streamer)), heldBefore - 1e6 + (MIN_RESTART - 1), "deposit pulled in full");
    }

    function test_collectNudge_atMinimumDepositRestarts() public {
        _register(DURATION);
        _setMinRestart(address(token), MIN_RESTART);
        _donate(10e6);
        vm.warp(block.timestamp + 100);
        _donate(MIN_RESTART);

        assertEq(_buffer(), 10e6, "9e6 remainder + 1e6 deposit");
        assertEq(_rate(), (10e6 * PRECISION) / DURATION, "rate recomputed over a fresh window");
    }

    function test_collectNudge_subMinimumDepositStartsIdleStream() public {
        _register(DURATION);
        _setMinRestart(address(token), MIN_RESTART);
        assertEq(_rate(), 0);

        _donate(5e5);

        assertEq(_buffer(), 5e5);
        assertEq(_rate(), (5e5 * PRECISION) / DURATION, "rewardPerSecond == 0 escape starts the stream");
    }

    function test_collectNudge_subMinimumDepositRestartsDrainedStream() public {
        _register(DURATION);
        _setMinRestart(address(token), MIN_RESTART);
        _donate(10e6);
        vm.warp(block.timestamp + DURATION + 1);
        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));
        assertEq(_buffer(), 0, "fully drained");
        assertEq(_rate(), (10e6 * PRECISION) / DURATION, "stale non-zero rate survives the drain");

        _donate(5e5);

        assertEq(_buffer(), 5e5);
        assertEq(_rate(), (5e5 * PRECISION) / DURATION, "empty-buffer escape restarts over a fresh window");

        // Releases over the full window, not at the stale rate.
        vm.warp(block.timestamp + DURATION / 2);
        assertEq(streamer.pendingStream(address(batchMinter), address(token)), 25e4);
    }

    function test_collectNudge_drainedButUnsettledStreamRestartsOnSubMinimumDeposit() public {
        // The drain happens inside collectNudge's own _settle; bufferBeforeDeposit is measured after it.
        _register(DURATION);
        _setMinRestart(address(token), MIN_RESTART);
        _donate(10e6);
        vm.warp(block.timestamp + DURATION + 1);

        _donate(5e5);

        assertEq(token.balanceOf(address(batchMinter)), 10e6, "old buffer settled first");
        assertEq(_buffer(), 5e5);
        assertEq(_rate(), (5e5 * PRECISION) / DURATION);
    }

    function test_minRestart_isPerToken() public {
        MockERC20 token2 = new MockERC20("Reward2", "RW2");
        batchMinter.setNudge(address(token2), true);
        vm.startPrank(owner);
        streamer.registerStream(address(batchMinter), address(token), DURATION);
        streamer.registerStream(address(batchMinter), address(token2), DURATION);
        streamer.setMinRestart(address(token), MIN_RESTART);
        vm.stopPrank();

        token2.mint(address(donor), 10e6 + 1);
        donor.donate(address(streamer), address(batchMinter), address(token2), 10e6);
        vm.warp(block.timestamp + 100);
        donor.donate(address(streamer), address(batchMinter), address(token2), 1);

        assertEq(streamer.minRestart(address(token2)), 0);
        (, uint256 buffer2, uint256 rate2,) = _streamState(address(batchMinter), address(token2));
        assertEq(buffer2, 9e6 + 1);
        assertEq(rate2, ((9e6 + 1) * PRECISION) / DURATION, "token2 still restarts on every deposit");
    }

    /// pns30l1: repeated 1-wei collectNudge calls no longer stretch the release once a
    /// restart minimum is set; the control (minRestart == 0) shows the stretch.
    function test_restartGrief_hourlyDustNoLongerStretchesRelease() public {
        uint256 window = 10 days;
        uint256 funded = 1000e6;

        uint256 leftWithMin = _runHourlyGrief(window, funded, MIN_RESTART);
        uint256 leftControl = _runHourlyGrief(window, funded, 0);

        // With the minimum: the buffer empties on the original schedule. The only residue is the
        // griefer's own 1-wei deposits plus floor dust, far below 0.01% of the funded amount.
        assertLt(leftWithMin, funded / 10_000, "stream ends on its original schedule");
        // Control: every hourly restart re-spreads the remainder over a full window, so roughly
        // (1 - 1/240)^240 ~ 1/e of the buffer is still undistributed when the window ends.
        assertGt(leftControl, (funded * 30) / 100, "control: restarts stretch the release");
    }

    function _runHourlyGrief(uint256 window, uint256 funded, uint256 minRestart_) internal returns (uint256) {
        NudgeStreamerV2 s = new NudgeStreamerV2(owner);
        MockWhitelistBatchMinterV2 bm = new MockWhitelistBatchMinterV2();
        bm.setNudge(address(token), true);
        vm.startPrank(owner);
        s.registerStream(address(bm), address(token), window);
        s.setMinRestart(address(token), minRestart_);
        vm.stopPrank();

        token.mint(address(donor), funded);
        donor.donate(address(s), address(bm), address(token), funded);

        uint256 start = block.timestamp;
        uint256 hours_ = window / 1 hours;
        for (uint256 i = 1; i <= hours_; i++) {
            vm.warp(start + i * 1 hours);
            token.mint(address(this), 1);
            token.approve(address(s), 1);
            s.collectNudge(address(bm), address(token), 1);
        }
        vm.warp(start + window + 1);
        bm.pull(s, address(token));
        (, uint256 left,,) = s.streams(address(bm), address(token));
        vm.warp(start); // keep the next run on the same clock
        return left;
    }

    // ---- registry flag ----

    function test_hasStream_setByRegisterStream() public {
        assertFalse(streamer.hasStream(address(token)), "false before registration");
        _register(DURATION);
        assertTrue(streamer.hasStream(address(token)), "true after registration");
    }

    // ---- guard (d): rescueFromStream ----

    function test_rescueFromStream_settlesAccruedFirstAndKeepsRate() public {
        _register(DURATION);
        _donate(10e6);
        uint256 rateBefore = _rate();
        vm.warp(block.timestamp + 100); // 1e6 accrued

        vm.expectEmit(true, true, true, true, address(streamer));
        emit StreamRescued(address(batchMinter), address(token), rescueTo, 2e6);
        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), rescueTo, 2e6);

        assertEq(token.balanceOf(address(batchMinter)), 1e6, "minter paid what had accrued");
        assertEq(_total(address(batchMinter), address(token)), 1e6, "totalStreamed advanced by the settle only");
        assertEq(token.balanceOf(rescueTo), 2e6, "rescued amount delivered");
        assertEq(_buffer(), 10e6 - 1e6 - 2e6, "buffer reduced by the rescue");
        assertEq(_rate(), rateBefore, "no rate recompute: the stream just ends sooner");
        assertEq(token.balanceOf(address(streamer)), _buffer(), "custody matches the buffer");
    }

    function test_rescueFromStream_revertsAboveBuffer() public {
        _register(DURATION);
        _donate(10e6);
        vm.warp(block.timestamp + 100); // after settle the buffer is 9e6
        vm.expectRevert(abi.encodeWithSelector(NudgeStreamerV2.NudgeStreamer__ExceedsBuffer.selector, 9e6 + 1, 9e6));
        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), rescueTo, 9e6 + 1);
    }

    function test_rescueFromStream_revertsOnZeroRecipient() public {
        _register(DURATION);
        _donate(10e6);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__ZeroRecipient.selector);
        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), address(0), 1);
    }

    function test_rescueFromStream_revertsForNonOwner() public {
        _register(DURATION);
        _donate(10e6);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, notOwner));
        vm.prank(notOwner);
        streamer.rescueFromStream(address(batchMinter), address(token), rescueTo, 1);
    }

    function test_rescueFromStream_refusesOwnerAsRecipient() public {
        _register(DURATION);
        _donate(10e6);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__RecipientIsOwner.selector);
        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), owner, 1);
    }

    function test_rescueFromStream_cannotTouchSiblingStream() public {
        MockWhitelistBatchMinterV2 bm2 = new MockWhitelistBatchMinterV2();
        bm2.setNudge(address(token), true);
        vm.startPrank(owner);
        streamer.registerStream(address(batchMinter), address(token), DURATION);
        streamer.registerStream(address(bm2), address(token), DURATION);
        vm.stopPrank();
        token.mint(address(donor), 20e6);
        donor.donate(address(streamer), address(batchMinter), address(token), 10e6);
        donor.donate(address(streamer), address(bm2), address(token), 10e6);

        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), rescueTo, 10e6);

        // A rescue above the named buffer is refused, so the sibling's backing is unreachable.
        vm.expectRevert(abi.encodeWithSelector(NudgeStreamerV2.NudgeStreamer__ExceedsBuffer.selector, 1, 0));
        vm.prank(owner);
        streamer.rescueFromStream(address(batchMinter), address(token), rescueTo, 1);

        vm.warp(block.timestamp + DURATION);
        vm.prank(address(bm2));
        streamer.pullPendingStream(address(token));
        assertEq(token.balanceOf(address(bm2)), 10e6, "sibling stream pays out in full");

        vm.prank(address(batchMinter));
        streamer.pullPendingStream(address(token));
        assertEq(token.balanceOf(address(batchMinter)), 0, "rescued stream has nothing left");
    }

    // ---- guard (d): rescueERC20 ----

    function test_rescueERC20_revertsForStreamedToken() public {
        _register(DURATION);
        token.mint(address(streamer), 1e6);
        vm.expectRevert(abi.encodeWithSelector(NudgeStreamerV2.NudgeStreamer__StreamedToken.selector, address(token)));
        vm.prank(owner);
        streamer.rescueERC20(IERC20(address(token)), rescueTo, 1e6);
    }

    function test_rescueERC20_succeedsForUnstreamedToken() public {
        MockERC20 stray = new MockERC20("Stray", "STR");
        stray.mint(address(streamer), 5e6);

        vm.expectEmit(true, true, false, true, address(streamer));
        emit ERC20Rescued(address(stray), rescueTo, 5e6);
        vm.prank(owner);
        streamer.rescueERC20(IERC20(address(stray)), rescueTo, 5e6);

        assertEq(stray.balanceOf(rescueTo), 5e6);
        assertEq(stray.balanceOf(address(streamer)), 0);
    }

    function test_rescueERC20_refusesOwnerAsRecipient() public {
        MockERC20 stray = new MockERC20("Stray", "STR");
        stray.mint(address(streamer), 5e6);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__RecipientIsOwner.selector);
        vm.prank(owner);
        streamer.rescueERC20(IERC20(address(stray)), owner, 5e6);
    }

    function test_rescueERC20_revertsOnZeroRecipient() public {
        MockERC20 stray = new MockERC20("Stray", "STR");
        stray.mint(address(streamer), 5e6);
        vm.expectRevert(NudgeStreamerV2.NudgeStreamer__ZeroRecipient.selector);
        vm.prank(owner);
        streamer.rescueERC20(IERC20(address(stray)), address(0), 5e6);
    }

    function test_rescueERC20_revertsForNonOwner() public {
        MockERC20 stray = new MockERC20("Stray", "STR");
        stray.mint(address(streamer), 5e6);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, notOwner));
        vm.prank(notOwner);
        streamer.rescueERC20(IERC20(address(stray)), rescueTo, 5e6);
    }
}
